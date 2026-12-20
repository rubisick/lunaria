<#
.SYNOPSIS
    Wi-Fi Doctor: finds out why Wi-Fi says "connected" but the internet doesn't work.

.DESCRIPTION
    Tests the connection one step at a time - Wi-Fi adapter, IP address, router,
    internet, name lookup (DNS) and websites - then explains in plain English what
    is wrong and what to do about it. At the end it can try a few safe fixes.

    The tests only look. Nothing on the computer is changed unless you answer "y"
    to a fix. A copy of the results is saved on the Desktop as wifi-doctor-report.txt.

    To run it, double-click wifi-doctor.bat (keep it in the same folder as this
    file), or right-click this file and choose "Run with PowerShell".
    Made for Windows 10 and 11; the built-in Windows PowerShell 5.1 is enough.

.PARAMETER NoFix
    Only diagnose; don't offer any fixes.

.PARAMETER NoPause
    Don't wait for Enter at the end.
#>
[CmdletBinding()]
param(
    [switch]$NoFix,
    [switch]$NoPause
)

# ----------------------------------------------------------------------------
# What the tests talk to
# ----------------------------------------------------------------------------

# Cloudflare (1.1.1.1) and Google (8.8.8.8) answer on port 443, to ping and to
# DNS, so they show whether the internet is there without needing any names.
$script:Targets = @{
    PublicIps   = @('1.1.1.1', '8.8.8.8')
    PublicIpv6  = @('2606:4700:4700::1111', '2001:4860:4860::8888')
    PublicDns   = @('1.1.1.1', '8.8.8.8')
    TcpPort     = 443
    DnsPort     = 53
    LookupName  = 'www.google.com'
    # Plain-http pages with a known answer. A Wi-Fi sign-in page or a block page
    # shows up in their place, which is how those are detected.
    HttpChecks  = @(
        @{ Url = 'http://www.msftconnecttest.com/connecttest.txt'; Status = 200; Body = 'Microsoft Connect Test' },
        @{ Url = 'http://connectivitycheck.gstatic.com/generate_204'; Status = 204; Body = '' }
    )
    HttpsGoogle = 'https://www.google.com/generate_204'
    HttpsOther  = 'https://www.cloudflare.com/cdn-cgi/trace'
    LoginPage   = 'http://neverssl.com'
    HostsFile   = "$env:SystemRoot\System32\drivers\etc\hosts"
}

$script:VpnPattern = 'VPN|TAP-|Tunnel|WireGuard|Wintun|OpenVPN|AnyConnect|Cisco|Fortinet|PANGP|GlobalProtect|Juniper|Pulse|NordLynx|Proton|Mullvad|Surfshark|ZeroTier|Tailscale|WAN Miniport|IKEv2|SSTP|L2TP'
$script:ReportDir = $null     # $null = the Desktop
$script:Report = New-Object System.Collections.Generic.List[string]
$script:CanFix = $false
$script:R = @{}

# Windows PowerShell 5.1 can default to old TLS versions that Google refuses.
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
} catch { }

function New-Results {
    # Everything the tests find out. The diagnosis is made from this alone.
    return @{
        AdapterFound = $false; AdapterName = ''; AdapterDesc = ''; AdapterGuid = ''; IfIndex = 0
        Disabled = $false; Connected = $false; Ssid = ''; Signal = $null; Ncsi = ''
        Ip = ''; Apipa = $false; Dhcp = $true; Gateway = ''; GatewayReach = $false
        NetByIp = $false; Ipv6 = 'none'
        DnsServers = @(); ManualDns = ''; DnsSystemOk = $false; DnsSystemIp = ''; DnsSuspicious = $false
        DnsOwnState = ''; DnsPublicOk = $false
        Http = 'skipped'; HttpKind = ''; HttpStatus = 0; HttpLocation = ''
        HttpsGoogle = 'skipped'; HttpsOther = 'skipped'
        Proxy = ''; ProxyBroken = $false
        OtherRoute = $false; RouteAlias = ''; RouteIsVpn = $false
        HostsLines = @(); ClockSkew = $null; ThirdPartyAv = @()
    }
}

# ----------------------------------------------------------------------------
# Output (everything shown on screen also goes into the report file)
# ----------------------------------------------------------------------------

function Write-Line {
    param([string]$Text = '', [string]$Color = '')
    if ($Color) { Write-Host $Text -ForegroundColor $Color } else { Write-Host $Text }
    $script:Report.Add($Text)
}

function Write-Section {
    param([string]$Title)
    Write-Line ''
    Write-Line $Title 'Cyan'
}

function Write-Result {
    # One test result: [ OK ], [FAIL], [WARN] or [ -- ] (just information).
    param([ValidateSet('OK', 'FAIL', 'WARN', 'INFO')][string]$Kind, [string]$Text)
    $tags = @{ OK = '[ OK ]'; FAIL = '[FAIL]'; WARN = '[WARN]'; INFO = '[ -- ]' }
    $colors = @{ OK = 'Green'; FAIL = 'Red'; WARN = 'Yellow'; INFO = 'DarkCyan' }
    Write-Host '  ' -NoNewline
    Write-Host $tags[$Kind] -ForegroundColor $colors[$Kind] -NoNewline
    Write-Host " $Text"
    $script:Report.Add("  $($tags[$Kind]) $Text")
}

function Add-ReportDetail {
    # Technical details that only go into the report file, not on screen.
    param([string]$Text)
    if ($Text) { $script:Report.Add("         details: $Text") }
}

function Write-Wrapped {
    # Prints a paragraph word-wrapped to the window. $Prefix starts the first line
    # (for example "  2. "); the following lines are indented to match it.
    param([string]$Text, [string]$Prefix = '  ', [string]$Color = '')
    $width = 80
    try {
        $w = $Host.UI.RawUI.WindowSize.Width
        if ($w -ge 40) { $width = [Math]::Min($w - 1, 100) }
    } catch { }
    $indent = ' ' * $Prefix.Length
    $line = $Prefix
    $empty = $true
    foreach ($word in ($Text -split '\s+')) {
        if (-not $word) { continue }
        if (-not $empty -and ($line.Length + 1 + $word.Length) -gt $width) {
            Write-Line $line $Color
            $line = $indent
            $empty = $true
        }
        if ($empty) { $line += $word; $empty = $false } else { $line += ' ' + $word }
    }
    if (-not $empty) { Write-Line $line $Color }
}

function Format-Ms {
    param([int]$Ms)
    if ($Ms -lt 1) { return 'under 1 ms' }
    return "$Ms ms"
}

function Format-Duration {
    param([double]$Seconds)
    $s = [Math]::Abs($Seconds)
    foreach ($unit in @(@(86400, 'day'), @(3600, 'hour'), @(60, 'minute'))) {
        if ($s -ge $unit[0]) {
            $n = [Math]::Round($s / $unit[0], 1)
            if ($n -eq 1) { return "1 $($unit[1])" }
            return "$n $($unit[1])s"
        }
    }
    return "$([Math]::Round($s)) seconds"
}

function Get-UrlHost {
    param([string]$Url)
    try {
        $u = New-Object System.Uri($Url)
        if ($u.Host) { return $u.Host }
    } catch { }
    return $Url
}

function Test-InputRedirected {
    try { return [Console]::IsInputRedirected } catch { return $false }
}

function Read-YesNo {
    param([string]$Question)
    $answer = Read-Host "  $Question [y/N]"
    $script:Report.Add("  $Question [y/N] $answer")
    return ($answer -match '^\s*(y|yes|o|oui)\s*$')
}

# ----------------------------------------------------------------------------
# Network test helpers (plain .NET, so they behave the same on every Windows)
# ----------------------------------------------------------------------------

function Test-Ping {
    # Average reply time in ms, or -1 if nothing answered.
    param([string]$Target, [int]$Count = 2, [int]$TimeoutMs = 1500)
    $pinger = New-Object System.Net.NetworkInformation.Ping
    $times = New-Object System.Collections.Generic.List[long]
    try {
        for ($i = 0; $i -lt $Count; $i++) {
            try {
                $reply = $pinger.Send($Target, $TimeoutMs)
                if ($reply.Status -eq [System.Net.NetworkInformation.IPStatus]::Success) { $times.Add($reply.RoundtripTime) }
            } catch { }
        }
    } finally {
        $pinger.Dispose()
    }
    if ($times.Count -eq 0) { return -1 }
    return [int][Math]::Round(($times | Measure-Object -Average).Average)
}

function Test-Tcp {
    # Opens a TCP connection to an IP address. Returns 'open', 'refused' (something
    # answered "no", so the device is there) or 'none' (no answer at all).
    param([string]$Target, [int]$Port, [int]$TimeoutMs = 3000)
    $client = $null
    try {
        $address = [System.Net.IPAddress]::Parse($Target)
        $client = New-Object System.Net.Sockets.TcpClient($address.AddressFamily)
        $task = $client.ConnectAsync($address, $Port)
        if ($task.Wait($TimeoutMs) -and $client.Connected) { return 'open' }
        return 'none'
    } catch {
        $e = $_.Exception
        while ($e.InnerException) { $e = $e.InnerException }
        if ($e -is [System.Net.Sockets.SocketException] -and $e.SocketErrorCode -eq [System.Net.Sockets.SocketError]::ConnectionRefused) { return 'refused' }
        return 'none'
    } finally {
        if ($client) { $client.Close() }
    }
}

function Test-DnsServer {
    # Asks one DNS server directly with a raw query, so Windows' DNS cache can't
    # hide the real answer. Returns 'ok', 'nxdomain' (says the name doesn't exist),
    # 'servfail', 'refused', 'empty', 'error' or 'none' (no answer at all).
    param([string]$Server, [string]$Name, [int]$TimeoutMs = 2500)
    $udp = $null
    try {
        $address = [System.Net.IPAddress]::Parse($Server)
        $udp = New-Object System.Net.Sockets.UdpClient($address.AddressFamily)
        $udp.Client.ReceiveTimeout = $TimeoutMs
        $id = Get-Random -Minimum 1 -Maximum 65535
        $query = New-Object System.Collections.Generic.List[byte]
        # Header: id, "recursion desired", 1 question, 0 answers
        $query.AddRange([byte[]]@(($id -shr 8), ($id -band 0xFF), 1, 0, 0, 1, 0, 0, 0, 0, 0, 0))
        foreach ($label in $Name.Split('.')) {
            $bytes = [System.Text.Encoding]::ASCII.GetBytes($label)
            $query.Add([byte]$bytes.Length)
            $query.AddRange($bytes)
        }
        $query.AddRange([byte[]]@(0, 0, 1, 0, 1))   # end of name, type A, class IN
        $packet = $query.ToArray()
        $endpoint = New-Object System.Net.IPEndPoint($address, [int]$script:Targets.DnsPort)
        [void]$udp.Send($packet, $packet.Length, $endpoint)
        $from = New-Object System.Net.IPEndPoint($address, 0)
        $reply = $udp.Receive([ref]$from)
        if ($reply.Length -lt 12 -or (($reply[0] * 256) + $reply[1]) -ne $id) { return 'none' }
        $rcode = $reply[3] -band 0x0F
        $answers = ($reply[6] * 256) + $reply[7]
        if ($rcode -eq 0 -and $answers -gt 0) { return 'ok' }
        switch ($rcode) {
            0 { return 'empty' }
            2 { return 'servfail' }
            3 { return 'nxdomain' }
            5 { return 'refused' }
        }
        return 'error'
    } catch {
        return 'none'
    } finally {
        if ($udp) { $udp.Close() }
    }
}

function Resolve-ViaSystem {
    # Looks a name up the way programs do (DNS cache, hosts file, DNS servers).
    param([string]$Name, [int]$TimeoutMs = 6000)
    try {
        $task = [System.Net.Dns]::GetHostAddressesAsync($Name)
        if (-not $task.Wait($TimeoutMs)) { return @{ Ok = $false; Ip = ''; Why = 'no answer (timed out)' } }
        $all = @($task.Result)
        $v4 = @($all | Where-Object { $_.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork })
        if ($v4.Count -gt 0) { return @{ Ok = $true; Ip = $v4[0].IPAddressToString; Why = '' } }
        if ($all.Count -gt 0) { return @{ Ok = $true; Ip = $all[0].IPAddressToString; Why = '' } }
        return @{ Ok = $false; Ip = ''; Why = 'no address came back' }
    } catch {
        $e = $_.Exception
        while ($e.InnerException) { $e = $e.InnerException }
        return @{ Ok = $false; Ip = ''; Why = ([string]$e.Message).Trim().TrimEnd('.') }
    }
}

function Test-LocalIp {
    # True for addresses that can't be the real Google: private, loopback,
    # link-local, carrier-grade NAT and 198.18/15 (used by some proxy apps).
    param([string]$Ip)
    if ($Ip -match ':') { return ($Ip -eq '::1' -or $Ip -match '^(fe80|fc|fd)') }
    return ($Ip -match '^(0|10|127)\.|^169\.254\.|^192\.168\.|^172\.(1[6-9]|2\d|3[01])\.|^100\.(6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.|^198\.1[89]\.')
}

function ConvertTo-FailureKind {
    # Why a web request failed: dns, connect, timeout, cert, tls, reset, proxy or other.
    param($Exception)
    # Windows PowerShell 5.1 (.NET Framework) says so directly in WebException.Status.
    if ($Exception -is [System.Net.WebException]) {
        switch ([string]$Exception.Status) {
            'NameResolutionFailure'      { return 'dns' }
            'ProxyNameResolutionFailure' { return 'proxy' }
            'RequestProhibitedByProxy'   { return 'proxy' }
            'ConnectFailure'             { return 'connect' }
            'Timeout'                    { return 'timeout' }
            'TrustFailure'               { return 'cert' }
            'SecureChannelFailure'       { return 'tls' }
            'ConnectionClosed'           { return 'reset' }
            'ReceiveFailure'             { return 'reset' }
            'SendFailure'                { return 'reset' }
            'KeepAliveFailure'           { return 'reset' }
        }
    }
    # Newer .NET (PowerShell 7) mostly says 'UnknownError', so look at the inner errors.
    $e = $Exception
    while ($e) {
        if ($e -is [System.Net.Sockets.SocketException]) {
            switch ([string]$e.SocketErrorCode) {
                'HostNotFound' { return 'dns' }
                'NoData'       { return 'dns' }
                'TryAgain'     { return 'dns' }
                'TimedOut'     { return 'timeout' }
                'ConnectionReset' { return 'reset' }
            }
            return 'connect'
        }
        if ($e -is [System.Security.Authentication.AuthenticationException]) {
            if ($e.Message -match 'certif') { return 'cert' }
            return 'tls'
        }
        if ($e -is [System.TimeoutException] -or $e -is [System.Threading.Tasks.TaskCanceledException]) { return 'timeout' }
        if ($e -is [System.IO.IOException]) { return 'reset' }
        $e = $e.InnerException
    }
    return 'other'
}

function Get-KindText {
    param([string]$Kind)
    switch ($Kind) {
        'dns'     { return 'the name could not be looked up' }
        'connect' { return 'the connection was refused or could not be made' }
        'timeout' { return 'no answer (timed out)' }
        'cert'    { return 'its security certificate was rejected' }
        'tls'     { return 'the secure connection failed' }
        'reset'   { return 'the connection was cut off' }
        'proxy'   { return 'the proxy server failed' }
    }
    return 'it failed'
}

function Invoke-Probe {
    # Fetches a web address once: no redirects followed, no proxy unless asked.
    # Status 0 means there was no answer; Kind then says why.
    param([string]$Url, [int]$TimeoutMs = 6000, [switch]$UseSystemProxy)
    $res = @{ Status = 0; Kind = ''; Error = ''; Location = ''; Body = ''; Date = '' }
    $resp = $null
    try {
        $req = [System.Net.WebRequest]::Create($Url)
        $req.Method = 'GET'
        $req.AllowAutoRedirect = $false
        $req.Timeout = $TimeoutMs
        $req.ReadWriteTimeout = $TimeoutMs
        $req.KeepAlive = $false
        $req.UserAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) WiFiDoctor/1.0'
        if ($UseSystemProxy) { $req.Proxy = [System.Net.WebRequest]::GetSystemWebProxy() }
        else { $req.Proxy = New-Object System.Net.WebProxy }
        $resp = $req.GetResponse()
    } catch {
        $e = $_.Exception
        while ($e -and -not ($e -is [System.Net.WebException]) -and $e.InnerException) { $e = $e.InnerException }
        if ($e -is [System.Net.WebException] -and $e.Response) {
            $resp = $e.Response
        } else {
            $res.Kind = ConvertTo-FailureKind $e
            $inner = $e
            while ($inner.InnerException) { $inner = $inner.InnerException }
            $res.Error = "$($e.Message) $(if ($inner -ne $e) { $inner.Message })".Trim()
            return $res
        }
    }
    try {
        $res.Status = [int]$resp.StatusCode
        $res.Location = [string]$resp.Headers['Location']
        $res.Date = [string]$resp.Headers['Date']
        $reader = New-Object System.IO.StreamReader($resp.GetResponseStream())
        $buffer = New-Object char[] 2048
        $count = $reader.Read($buffer, 0, $buffer.Length)
        if ($count -gt 0) { $res.Body = New-Object string($buffer, 0, $count) }
        $reader.Close()
    } catch {
    } finally {
        $resp.Close()
    }
    return $res
}

function Get-ProbeVerdict {
    # 'ok' = the expected answer, 'portal' = some other answer (a sign-in or block
    # page took its place), 'fail' = no answer.
    param($Probe, [int]$ExpectStatus, [string]$ExpectBody)
    if ($Probe.Status -eq 0) { return 'fail' }
    if ($Probe.Status -eq $ExpectStatus -and (-not $ExpectBody -or $Probe.Body -like "*$ExpectBody*")) { return 'ok' }
    return 'portal'
}

function Get-ClockSkew {
    # Server time minus this computer's time, in seconds, from an HTTP Date header.
    param([string]$DateHeader)
    if (-not $DateHeader) { return $null }
    try {
        $styles = [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal
        $server = [DateTime]::ParseExact($DateHeader.Trim(), 'r', [System.Globalization.CultureInfo]::InvariantCulture, $styles)
        return [int]($server - [DateTime]::UtcNow).TotalSeconds
    } catch {
        return $null
    }
}

function Update-ClockSkew {
    param($Probe)
    if ($null -eq $R.ClockSkew -and $Probe.Date) { $R.ClockSkew = Get-ClockSkew $Probe.Date }
}

# ----------------------------------------------------------------------------
# Windows settings readers (kept small so they are easy to check)
# ----------------------------------------------------------------------------

function Get-WifiAdapter {
    # The connected Wi-Fi adapter, otherwise the first Wi-Fi adapter found.
    $wifi = @(Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object {
            ($_.NdisPhysicalMedium -eq 9 -or [string]$_.PhysicalMediaType -eq 'Native 802.11' -or
                [string]$_.InterfaceDescription -match 'Wi-?Fi|Wireless|WLAN|802\.11') -and
            [string]$_.InterfaceDescription -notmatch 'Virtual|Wi-Fi Direct|Bluetooth'
        })
    $up = @($wifi | Where-Object { [string]$_.Status -eq 'Up' })
    if ($up.Count -gt 0) { return $up[0] }
    if ($wifi.Count -gt 0) { return $wifi[0] }
    return $null
}

function Get-WlanInfo {
    # Network name and signal from "netsh wlan show interfaces". Its labels are
    # translated on non-English Windows, so this only relies on the "SSID" label
    # and the "%" after the signal strength, which are the same in every language.
    param([string]$AdapterName)
    $ErrorActionPreference = 'Continue'
    $info = @{ Ssid = ''; Signal = $null; NeedsLocation = $false }
    $text = (@(netsh wlan show interfaces 2>$null) | ForEach-Object { [string]$_ }) -join "`n"
    if ($text -match 'ms-settings:privacy-location') { $info.NeedsLocation = $true }
    $blocks = @(($text -split '\n[ \t]*\n') | Where-Object { $_ -match '(?m)^[ \t]*SSID[ \t]*:' })
    if ($blocks.Count -gt 1 -and $AdapterName) {
        $mine = @($blocks | Where-Object { $_ -match ('(?m):[ \t]*' + [regex]::Escape($AdapterName) + '[ \t]*$') })
        if ($mine.Count -gt 0) { $blocks = $mine }
    }
    if ($blocks.Count -eq 0) { return $info }
    if ($blocks[0] -match '(?m)^[ \t]*SSID[ \t]*:[ \t]*(.*?)[ \t]*$') { $info.Ssid = $Matches[1] }
    if ($blocks[0] -match ':[ \t]*(\d{1,3})[ \t\u00A0]*%') { $info.Signal = [int]$Matches[1] }
    return $info
}

function Get-ManualDns {
    # DNS servers typed in by hand for this adapter ('' if they come from the router).
    param([string]$AdapterGuid)
    if (-not $AdapterGuid) { return '' }
    $key = "HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces\$AdapterGuid"
    $value = (Get-ItemProperty -Path $key -Name NameServer -ErrorAction SilentlyContinue).NameServer
    return ([string]$value).Trim()
}

function Get-ProxySetting {
    # The proxy that browsers use (Settings > Network & internet > Proxy).
    $s = Get-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -ErrorAction SilentlyContinue
    $result = @{ Server = ''; Pac = '' }
    if ($s) {
        if ($s.ProxyEnable -eq 1 -and $s.ProxyServer) { $result.Server = [string]$s.ProxyServer }
        if ($s.AutoConfigURL) { $result.Pac = [string]$s.AutoConfigURL }
    }
    return $result
}

function Get-WindowsVersionText {
    try {
        $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction SilentlyContinue
        if ($os) { return "$($os.Caption) (build $($os.BuildNumber))" }
    } catch { }
    return [string][Environment]::OSVersion.VersionString
}

function Test-IsAdmin {
    try {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        return (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch {
        return $false
    }
}

# ----------------------------------------------------------------------------
# The tests, from the bottom layer up
# ----------------------------------------------------------------------------

function Test-WifiAdapter {
    Write-Section '1. Wi-Fi adapter and connection'
    $adapter = Get-WifiAdapter
    if (-not $adapter) {
        Write-Result FAIL 'No Wi-Fi adapter was found on this computer.'
        return
    }
    $R.AdapterFound = $true
    $R.AdapterName = [string]$adapter.Name
    $R.AdapterDesc = [string]$adapter.InterfaceDescription
    $R.AdapterGuid = [string]$adapter.InterfaceGuid
    $R.IfIndex = [int]$adapter.ifIndex
    Write-Result INFO "Adapter: $($R.AdapterDesc) ('$($R.AdapterName)')"
    $status = [string]$adapter.Status
    if ($status -eq 'Disabled') {
        $R.Disabled = $true
        Write-Result FAIL 'The Wi-Fi adapter is turned off (disabled) in Windows.'
        return
    }
    if ($status -ne 'Up') {
        Write-Result FAIL "Wi-Fi is not connected to any network (adapter status: $status)."
        return
    }
    $R.Connected = $true
    $wlan = Get-WlanInfo $R.AdapterName
    $netProfile = Get-NetConnectionProfile -InterfaceIndex $R.IfIndex -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($netProfile) { $R.Ncsi = [string]$netProfile.IPv4Connectivity }
    $R.Ssid = $wlan.Ssid
    if (-not $R.Ssid -and $netProfile) { $R.Ssid = [string]$netProfile.Name }
    $R.Signal = $wlan.Signal
    $name = if ($R.Ssid) { "'$($R.Ssid)'" } else { 'a network' }
    if ($null -eq $R.Signal) {
        Write-Result OK "Connected to $name"
    } elseif ($R.Signal -ge 70) {
        Write-Result OK "Connected to $name - signal $($R.Signal)% (strong)"
    } elseif ($R.Signal -ge 40) {
        Write-Result OK "Connected to $name - signal $($R.Signal)% (OK)"
    } else {
        Write-Result WARN "Connected to $name - signal $($R.Signal)% (weak)"
    }
}

function Test-IpAddress {
    Write-Section '2. IP address (handed out by your router)'
    if (-not $R.Connected) { Write-Result INFO 'Skipped - Wi-Fi is not connected.'; return }
    $addresses = @(Get-NetIPAddress -InterfaceIndex $R.IfIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue)
    $ipInterface = Get-NetIPInterface -InterfaceIndex $R.IfIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($ipInterface) { $R.Dhcp = ([string]$ipInterface.Dhcp -eq 'Enabled') }
    $real = @($addresses | Where-Object { [string]$_.IPAddress -notlike '169.254.*' })
    $madeUp = @($addresses | Where-Object { [string]$_.IPAddress -like '169.254.*' })
    if ($real.Count -gt 0) {
        $R.Ip = [string]$real[0].IPAddress
        $how = if ($R.Dhcp) { 'automatic' } else { 'typed in manually' }
        Write-Result OK "This computer's address: $($R.Ip) ($how)"
    } elseif ($madeUp.Count -gt 0) {
        $R.Ip = [string]$madeUp[0].IPAddress
        $R.Apipa = $true
        Write-Result FAIL "No address from the router. Windows made one up ($($R.Ip)), and that one can't reach anything."
    } else {
        Write-Result FAIL 'This computer has no IP address on Wi-Fi.'
    }
    if (-not $R.Dhcp) { Write-Result WARN 'The IP settings are typed in manually. Normally they should be automatic (DHCP).' }
}

function Test-Router {
    Write-Section '3. Router'
    if (-not $R.Connected) { Write-Result INFO 'Skipped - Wi-Fi is not connected.'; return }
    $routes = @(Get-NetRoute -InterfaceIndex $R.IfIndex -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
            Where-Object { $_.NextHop -and [string]$_.NextHop -ne '0.0.0.0' } | Sort-Object -Property RouteMetric)
    if ($routes.Count -eq 0) {
        Write-Result FAIL 'No router (gateway) address is set.'
        return
    }
    $R.Gateway = [string]$routes[0].NextHop
    $ms = Test-Ping $R.Gateway 2 1000
    if ($ms -ge 0) {
        $R.GatewayReach = $true
        Write-Result OK "The router ($($R.Gateway)) answers - $(Format-Ms $ms)"
        return
    }
    # Some routers ignore ping. Knocking on a port or seeing it at the network level counts too.
    $how = ''
    foreach ($port in @(80, 443, 53)) {
        if ((Test-Tcp $R.Gateway $port 1500) -ne 'none') { $how = "port $port"; break }
    }
    if (-not $how) {
        $neighbor = Get-NetNeighbor -IPAddress $R.Gateway -InterfaceIndex $R.IfIndex -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($neighbor -and @('Reachable', 'Permanent') -contains [string]$neighbor.State) { $how = 'the network level (ARP)' }
    }
    if ($how) {
        $R.GatewayReach = $true
        Write-Result OK "The router ($($R.Gateway)) is there (it ignores ping, but answered on $how)."
    } else {
        Write-Result FAIL "The router ($($R.Gateway)) doesn't answer."
    }
}

function Test-Internet {
    Write-Section '4. Internet (tested by number, so name lookups do not matter here)'
    $reached = @()
    foreach ($ip in $script:Targets.PublicIps) {
        if ((Test-Tcp $ip $script:Targets.TcpPort 3000) -eq 'open') { $reached += $ip }
    }
    $pingTarget = $script:Targets.PublicIps[-1]
    $ms = Test-Ping $pingTarget 2 1500
    if ($reached.Count -gt 0 -or $ms -ge 0) {
        $R.NetByIp = $true
        $who = if ($reached.Count -gt 0) { $reached -join ' and ' } else { $pingTarget }
        $speed = if ($ms -ge 0) { " - $(Format-Ms $ms)" } else { '' }
        Write-Result OK "The internet answers ($who)$speed"
    } else {
        Write-Result FAIL "Nothing on the internet answers (tried Cloudflare $($script:Targets.PublicIps[0]) and Google $pingTarget)."
    }

    # IPv6 only matters when this network hands out a public IPv6 address.
    if (-not $R.Connected) { return }
    $global6 = @(Get-NetIPAddress -InterfaceIndex $R.IfIndex -AddressFamily IPv6 -ErrorAction SilentlyContinue |
            Where-Object { [string]$_.IPAddress -match '^[23]' })
    $route6 = @(Get-NetRoute -InterfaceIndex $R.IfIndex -DestinationPrefix '::/0' -ErrorAction SilentlyContinue)
    if ($global6.Count -eq 0 -or $route6.Count -eq 0) { return }
    $R.Ipv6 = 'broken'
    foreach ($ip in $script:Targets.PublicIpv6) {
        if ((Test-Tcp $ip $script:Targets.TcpPort 3000) -eq 'open') { $R.Ipv6 = 'ok'; break }
    }
    if ($R.Ipv6 -eq 'ok') {
        Write-Result OK 'IPv6 works too.'
    } elseif ($R.NetByIp) {
        Write-Result WARN 'This network hands out IPv6, but IPv6 does not work. Some programs may hang.'
    }
}

function Test-Dns {
    Write-Section '5. Name lookup (DNS) - turns names like google.com into addresses'
    $name = $script:Targets.LookupName
    if ($R.IfIndex) {
        $R.DnsServers = @((Get-DnsClientServerAddress -InterfaceIndex $R.IfIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue).ServerAddresses |
                Where-Object { $_ })
        $R.ManualDns = Get-ManualDns $R.AdapterGuid
    }
    if ($R.DnsServers.Count -gt 0) {
        $source = if ($R.ManualDns) { 'typed in manually' } else { 'automatic' }
        Write-Result INFO "DNS server(s) in use: $($R.DnsServers -join ', ') ($source)"
    } elseif ($R.Connected) {
        Write-Result WARN 'No DNS server is set for Wi-Fi.'
    }

    $sys = Resolve-ViaSystem $name 6000
    if ($sys.Ok) {
        $R.DnsSystemOk = $true
        $R.DnsSystemIp = $sys.Ip
        if (Test-LocalIp $sys.Ip) {
            $R.DnsSuspicious = $true
            Write-Result WARN "$name leads to $($sys.Ip), a local address - not the real Google."
        } else {
            Write-Result OK "$name was found ($($sys.Ip))."
        }
    } else {
        Write-Result FAIL "Couldn't look up $name - $($sys.Why)."
    }

    # Ask the DNS servers directly, without Windows' cache in between.
    $own = @($R.DnsServers | Where-Object { [string]$_ -notmatch '^(127\.|0\.0\.0\.0$)' } | Select-Object -First 2)
    $states = @()
    foreach ($server in $own) {
        $state = Test-DnsServer $server $name
        $states += $state
        switch ($state) {
            'ok'       { Write-Result OK "Your DNS server $server answers." }
            'none'     { Write-Result FAIL "Your DNS server $server doesn't answer." }
            'servfail' { Write-Result FAIL "Your DNS server $server answers, but can't look anything up (server failure)." }
            'nxdomain' { Write-Result WARN "Your DNS server $server says $name doesn't exist (it is blocked or filtered)." }
            'refused'  { Write-Result FAIL "Your DNS server $server refuses to answer." }
            default    { Write-Result FAIL "Your DNS server $server gave an empty or broken answer." }
        }
    }
    if ($states -contains 'ok') { $R.DnsOwnState = 'ok' } elseif ($states.Count -gt 0) { $R.DnsOwnState = $states[0] }

    $public = @()
    foreach ($server in $script:Targets.PublicDns) { $public += Test-DnsServer $server $name }
    $R.DnsPublicOk = ($public -contains 'ok')
    $list = $script:Targets.PublicDns -join ', '
    if ($R.DnsPublicOk) {
        Write-Result OK "Public DNS servers answer ($list)."
    } elseif ($R.DnsSystemOk) {
        Write-Result INFO "Public DNS servers can't be reached from this network ($list). That's fine while your own DNS works."
    } else {
        Write-Result FAIL "Public DNS servers don't answer either ($list)."
    }
}

function Test-Websites {
    Write-Section '6. Websites'
    if (-not $R.DnsSystemOk) {
        Write-Result INFO "Skipped - websites can't load while name lookup (DNS) is broken."
        return
    }

    # A plain-http test page. Wi-Fi sign-in pages and block pages replace it.
    $R.Http = 'fail'
    $checked = ''
    foreach ($check in $script:Targets.HttpChecks) {
        $checked = Get-UrlHost $check.Url
        $probe = Invoke-Probe $check.Url 6000
        Update-ClockSkew $probe
        $verdict = Get-ProbeVerdict $probe $check.Status $check.Body
        if ($verdict -eq 'fail') {
            $R.HttpKind = $probe.Kind
            Add-ReportDetail "$($check.Url): $($probe.Error)"
            continue
        }
        $R.Http = $verdict
        $R.HttpStatus = $probe.Status
        $R.HttpLocation = $probe.Location
        if ($verdict -eq 'portal') { Add-ReportDetail "$($check.Url): HTTP $($probe.Status) $($probe.Location)" }
        break
    }
    switch ($R.Http) {
        'ok' { Write-Result OK "A test page loads normally ($checked)." }
        'portal' {
            $where = if ($R.HttpLocation) { " and sends you to $(Get-UrlHost $R.HttpLocation)" } else { '' }
            Write-Result FAIL "A test page was replaced by something else (code $($R.HttpStatus)$where) - usually a sign-in or block page."
        }
        default { Write-Result FAIL "A test page doesn't load - $(Get-KindText $R.HttpKind)." }
    }

    # Secure (https) websites
    $google = Invoke-Probe $script:Targets.HttpsGoogle 6000
    Update-ClockSkew $google
    if ($google.Status -gt 0) {
        $R.HttpsGoogle = 'ok'
        Write-Result OK 'Google loads over a secure connection (https).'
        return
    }
    $R.HttpsGoogle = $google.Kind
    Write-Result FAIL "Google doesn't load - $(Get-KindText $google.Kind)."
    Add-ReportDetail "$($script:Targets.HttpsGoogle): $($google.Error)"
    $otherHost = Get-UrlHost $script:Targets.HttpsOther
    $other = Invoke-Probe $script:Targets.HttpsOther 6000
    Update-ClockSkew $other
    if ($other.Status -gt 0) {
        $R.HttpsOther = 'ok'
        Write-Result OK "Another secure site ($otherHost) loads fine."
    } else {
        $R.HttpsOther = $other.Kind
        Write-Result FAIL "Another secure site ($otherHost) doesn't load either - $(Get-KindText $other.Kind)."
        Add-ReportDetail "$($script:Targets.HttpsOther): $($other.Error)"
    }
}

function Test-OtherThings {
    Write-Section '7. Other things that can block the internet'

    # Proxy: browsers send everything through it, so a broken proxy breaks browsing.
    $proxy = Get-ProxySetting
    $parts = @()
    if ($proxy.Server) { $parts += "proxy server ($($proxy.Server))" }
    if ($proxy.Pac) { $parts += "proxy setup script ($($proxy.Pac))" }
    $R.Proxy = $parts -join ' and a '
    if (-not $R.Proxy) {
        Write-Result OK 'No proxy is set.'
    } elseif ($R.HttpsGoogle -eq 'ok') {
        $viaProxy = Invoke-Probe $script:Targets.HttpsGoogle 8000 -UseSystemProxy
        if ($viaProxy.Status -gt 0) {
            Write-Result WARN "Windows uses a $($R.Proxy). It works right now."
        } else {
            $R.ProxyBroken = $true
            Write-Result FAIL "Windows uses a $($R.Proxy), and it does NOT work - $(Get-KindText $viaProxy.Kind)."
            Add-ReportDetail "via proxy: $($viaProxy.Error)"
        }
    } else {
        Write-Result WARN "Windows uses a $($R.Proxy)."
    }

    # VPN or another connection taking over the internet traffic
    if ($R.Connected) {
        $best = @(Find-NetRoute -RemoteIPAddress $script:Targets.PublicIps[0] -ErrorAction SilentlyContinue |
                Where-Object { $_.InterfaceIndex }) | Select-Object -First 1
        if ($best -and [int]$best.InterfaceIndex -ne $R.IfIndex) {
            $R.OtherRoute = $true
            $R.RouteAlias = [string]$best.InterfaceAlias
            $other = Get-NetAdapter -InterfaceIndex $best.InterfaceIndex -IncludeHidden -ErrorAction SilentlyContinue | Select-Object -First 1
            $description = if ($other) { [string]$other.InterfaceDescription } else { '' }
            $R.RouteIsVpn = ("$($R.RouteAlias) $description" -match $script:VpnPattern)
            $what = if ($R.RouteIsVpn) { 'a VPN' } else { 'another connection' }
            $label = "'$($R.RouteAlias)'"
            if ($description -and $description -ne $R.RouteAlias) { $label += " - $description" }
            Write-Result WARN "Internet traffic goes through $what ($label), not through Wi-Fi."
        } elseif ($best) {
            Write-Result OK 'Internet traffic goes through Wi-Fi (no VPN in the way).'
        }
    }

    # The hosts file can send google.com to the wrong place.
    $lines = @(Get-Content -LiteralPath $script:Targets.HostsFile -ErrorAction SilentlyContinue)
    $active = @($lines | Where-Object { $_ -match '\S' -and $_ -notmatch '^\s*#' })
    $R.HostsLines = @($active | Where-Object { $_ -match 'google|gstatic|youtube|googleapis|msftconnecttest|msftncsi|cloudflare' } |
            ForEach-Object { ([string]$_).Trim() })
    if ($R.HostsLines.Count -gt 0) {
        Write-Result WARN "The hosts file ($($script:Targets.HostsFile)) redirects Google or a test site:"
        foreach ($line in ($R.HostsLines | Select-Object -First 5)) { Write-Line "           $line" 'Yellow' }
    } elseif ($active.Count -gt 0) {
        Write-Result INFO "The hosts file has $($active.Count) custom line(s), none about Google."
    } else {
        Write-Result OK 'The hosts file is clean.'
    }

    # A wrong clock makes every secure (https) website fail.
    if ($null -eq $R.ClockSkew) {
        Write-Result INFO "Couldn't check the clock (that needs a website to answer)."
    } elseif ([Math]::Abs($R.ClockSkew) -ge 300) {
        Write-Result WARN "This computer's clock is off by $(Format-Duration $R.ClockSkew)."
    } else {
        Write-Result OK 'The clock is correct.'
    }

    # Security software (some of it filters web traffic)
    $av = @(Get-CimInstance -Namespace 'root/SecurityCenter2' -ClassName AntiVirusProduct -ErrorAction SilentlyContinue |
            ForEach-Object { [string]$_.displayName } | Where-Object { $_ } | Select-Object -Unique)
    $R.ThirdPartyAv = @($av | Where-Object { $_ -notmatch 'Defender' })
    if ($av.Count -gt 0) { Write-Result INFO "Security software: $($av -join ', ')" }

    # What Windows' own internet check says (the "No internet" label)
    if ($R.Ncsi) {
        $said = switch ($R.Ncsi) {
            'Internet' { 'connected to the internet' }
            'NoTraffic' { 'no internet (no traffic)' }
            default { 'no internet (local network only)' }
        }
        Write-Result INFO "Windows itself says: $said."
    }
}

# ----------------------------------------------------------------------------
# Diagnosis
# ----------------------------------------------------------------------------

function Get-Diagnosis {
    # Picks the lowest layer that is broken: there's no point blaming DNS when
    # the router doesn't answer.
    param([hashtable]$Result)
    $x = $Result
    $online = $x.NetByIp -or $x.Http -eq 'ok' -or $x.HttpsGoogle -eq 'ok' -or $x.HttpsOther -eq 'ok'
    if (-not $x.AdapterFound) { return 'NO_ADAPTER' }
    if ($x.Disabled) { return 'WIFI_DISABLED' }
    if (-not $x.Connected) { return 'NOT_CONNECTED' }
    if (-not $x.Ip -or $x.Apipa) { return 'NO_IP' }
    if (-not $x.Gateway) { return 'NO_GATEWAY' }
    if ($x.OtherRoute -and -not $online) { return 'OTHER_ROUTE' }
    if (-not $x.GatewayReach -and -not $online) { return 'ROUTER_UNREACHABLE' }
    if ($x.Http -eq 'portal') { return 'CAPTIVE_PORTAL' }
    if (-not $online) { return 'NO_INTERNET' }
    if (-not $x.DnsSystemOk) {
        if ($x.DnsOwnState -eq 'ok') { return 'DNS_CACHE' }
        if ($x.DnsOwnState -eq 'nxdomain' -and $x.DnsPublicOk) { return 'DNS_FILTERED' }
        if ($x.DnsPublicOk) { return 'DNS_BROKEN' }
        return 'DNS_BLOCKED'
    }
    if ($x.DnsSuspicious) {
        if ($x.HostsLines.Count -gt 0) { return 'HOSTS_FILE' }
        return 'DNS_HIJACK'
    }
    if ($x.HttpsGoogle -ne 'ok') {
        if ($x.HostsLines.Count -gt 0) { return 'HOSTS_FILE' }
        $badCert = @('cert', 'tls') -contains $x.HttpsGoogle
        if ($badCert -and $null -ne $x.ClockSkew -and [Math]::Abs($x.ClockSkew) -ge 3600) { return 'CLOCK' }
        if ($x.HttpsOther -eq 'ok') { return 'GOOGLE_BLOCKED' }
        if (@('timeout', 'connect', 'reset') -contains $x.HttpsGoogle -and $x.Ipv6 -eq 'broken') { return 'IPV6_BROKEN' }
        if ($badCert) { return 'HTTPS_INTERCEPTED' }
        return 'WEB_BLOCKED'
    }
    if ($x.ProxyBroken) { return 'PROXY' }
    return 'ALL_OK'
}

function Show-Diagnosis {
    param([string]$Code)
    $net = if ($R.Ssid) { "'$($R.Ssid)'" } else { 'your Wi-Fi network' }
    $dns = if ($R.DnsServers.Count -gt 0) { $R.DnsServers -join ', ' } else { 'none' }
    $offer = if ($script:CanFix) { ' This tool can do it for you: answer y below.' } else { '' }
    $restartRouter = 'Restart your router: unplug it for 30 seconds, plug it back in, and give it 2-3 minutes to start up.'
    $manualIp = 'Set the IP settings back to automatic: Settings > Network & internet > Wi-Fi > (your network) properties > IP assignment > Edit > Automatic (DHCP).'
    $forget = "Forget the network and connect again: Settings > Network & internet > Wi-Fi > Manage known networks > $net > Forget. Then connect to it again with the password."
    $loginPage = "Open http://neverssl.com in your browser. If this Wi-Fi needs a sign-in, its sign-in page appears there: sign in or accept the terms.$offer"
    $security = if ($R.ThirdPartyAv.Count -gt 0) { " (On this computer: $($R.ThirdPartyAv -join ', ').)" } else { '' }
    $scan = 'Run a full scan with Windows Security (Start > Windows Security > Virus & threat protection > Scan options > Full scan), in case unwanted software changed your settings.'

    $title = ''
    $explain = @()
    $steps = @()
    switch ($Code) {
        'NO_ADAPTER' {
            $title = 'No Wi-Fi adapter was found'
            $explain = @("Windows doesn't see a working Wi-Fi adapter, so it can't use Wi-Fi at all. Usually its driver crashed or is missing, or the adapter is switched off.")
            $steps = @(
                'Restart the computer (Start > Power > Restart).',
                'Make sure Airplane mode is off, and check for a Wi-Fi switch or key on the laptop (a key with an antenna icon, sometimes used together with Fn).',
                'Right-click Start > Device Manager > Network adapters. If the Wi-Fi adapter is missing or has a yellow warning sign, right-click it > Uninstall device, then restart. Windows installs it again by itself.',
                "If that doesn't help, download the Wi-Fi driver from the computer maker's website (on another device) and install it."
            )
        }
        'WIFI_DISABLED' {
            $title = 'The Wi-Fi adapter is turned off in Windows'
            $explain = @("The Wi-Fi adapter '$($R.AdapterName)' is disabled, so it can't connect to anything.")
            $steps = @(
                "Turn it back on.$offer Or press Windows+R, type ncpa.cpl, press Enter, then right-click '$($R.AdapterName)' > Enable.",
                'Then connect to your Wi-Fi network again.'
            )
        }
        'NOT_CONNECTED' {
            $title = 'Wi-Fi is not connected to a network'
            $explain = @("The Wi-Fi adapter works, but it isn't connected to any network right now.")
            $steps = @(
                'Click the network icon at the bottom right of the screen, make sure Wi-Fi is on and Airplane mode is off, then pick your network and connect.',
                "If it won't connect, check the password. $forget",
                $restartRouter
            )
        }
        'NO_IP' {
            $title = "Connected to Wi-Fi, but the router didn't give this computer an address"
            $explain = @("This computer joined $net, but never got an IP address from the router. Without one, nothing can work.")
            if ($R.Apipa) { $explain += "(It has $($R.Ip), an address Windows makes up when the router doesn't answer.)" }
            if (-not $R.Dhcp) { $explain += "The IP settings on this computer are typed in manually, which is often the cause." }
            $steps = @("Ask the router for a new address.$offer")
            if (-not $R.Dhcp) { $steps += $manualIp }
            $steps += @(
                $forget,
                $restartRouter,
                "If other devices can't connect either, the router is the problem: restart it, and if that doesn't help, contact your internet provider."
            )
        }
        'NO_GATEWAY' {
            $title = 'No router address is set'
            $explain = @("This computer has an address ($($R.Ip)) but doesn't know where the router is, so it can't send anything to the internet. This usually comes from network settings that were typed in by hand.")
            $steps = @()
            if (-not $R.Dhcp) { $steps += $manualIp }
            $steps += @("Refresh the connection.$offer", $restartRouter)
        }
        'ROUTER_UNREACHABLE' {
            $title = "Your router isn't answering"
            $explain = @("This computer is connected to $net, but the router ($($R.Gateway)) doesn't respond. Usually that's a weak or noisy Wi-Fi signal, or a router that has frozen.")
            if ($null -ne $R.Signal -and $R.Signal -lt 40) { $explain += "Your signal is weak ($($R.Signal)%)." }
            $steps = @(
                $restartRouter,
                'Move closer to the router, away from microwaves, thick walls and metal.',
                "Refresh the connection.$offer If that doesn't help: $forget"
            )
            if (-not $R.Dhcp) { $steps += $manualIp }
            $steps += 'On a hotel, cafe, school or other public network, open http://neverssl.com in your browser - a sign-in page may appear.'
        }
        'OTHER_ROUTE' {
            $what = if ($R.RouteIsVpn) { 'a VPN' } else { 'another connection' }
            $title = "Internet traffic is going through $what, not Wi-Fi"
            $explain = @("Windows sends internet traffic through '$($R.RouteAlias)' instead of Wi-Fi, and that path isn't working.")
            $steps = @(
                'If you use a VPN app, disconnect it or quit it completely, then run this tool again.',
                'If another network is connected (an Ethernet cable, or a phone plugged in by USB), unplug it or turn it off, then try again.',
                "If you don't recognize '$($R.RouteAlias)', it may be left over from an old VPN app: uninstall that app."
            )
        }
        'CAPTIVE_PORTAL' {
            $title = 'This Wi-Fi wants you to sign in first'
            $explain = @('This network shows a sign-in, terms or block page instead of the internet. Hotels, cafes, airports, schools and "guest" networks do this. Nothing else loads until you get past that page.')
            if ($R.HttpLocation) { $explain += "(It sends you to: $(Get-UrlHost $R.HttpLocation))" }
            $steps = @(
                $loginPage,
                "If the page doesn't appear, turn Wi-Fi off and on, then try again.",
                "On your home network: check that your internet bill is paid (some providers show a payment page), and that this device isn't blocked or 'paused' in your router or provider's app."
            )
        }
        'NO_INTERNET' {
            $title = 'Your router works, but it has no internet'
            $explain = @("Everything between this computer and your router works. The problem is past the router: the router or modem has lost its connection to your internet provider, or it's blocking this device.")
            $steps = @(
                'Restart the modem and the router: unplug both for 30 seconds. Plug the modem back in first and wait until its lights are steady (2-3 minutes), then plug in the router. If you have just one box, unplug that one.',
                "Look at the lights: a red or orange 'Internet', 'WAN', 'DSL' or globe light means the box gets no signal from your provider.",
                "Check your provider's outage page or app (on mobile data), or call them. Also make sure the bill is paid.",
                "If other devices on this same Wi-Fi DO work, the router may be blocking this computer: look for parental controls, a 'paused' device or a blocked-devices list in your router or provider's app. Also try turning off any VPN or security app on this computer.$security"
            )
            if ($script:CanFix) { $steps += 'Refreshing this computer''s connection is worth a try too (answer y below), but the problem is most likely the router or the provider.' }
        }
        'DNS_CACHE' {
            $title = "Windows is holding on to old 'not found' answers"
            $explain = @("Your DNS server ($dns) works right now, but Windows still remembers an earlier failed lookup, so websites keep failing. Clearing the DNS cache fixes this.")
            $steps = @(
                "Clear the DNS cache.$offer Or open Command Prompt and type: ipconfig /flushdns",
                'Then close and reopen your browser.'
            )
        }
        'DNS_BROKEN' {
            $title = 'Name lookup (DNS) is broken'
            $many = $R.DnsServers.Count -gt 1
            $broken = if ($many) { "its DNS servers ($dns) aren't working" } else { "its DNS server ($dns) isn't working" }
            $explain = @("This computer reaches the internet, but it can't turn names like google.com into addresses, because $broken. Public DNS servers do work, so switching to them should fix it right away.")
            switch ($R.DnsOwnState) {
                'none' { $explain += $(if ($many) { "(They don't answer at all.)" } else { "(It doesn't answer at all.)" }) }
                'servfail' {
                    $why = if ($R.ManualDns) { '' } else { " Usually the router can't reach your provider's DNS." }
                    $explain += $(if ($many) { "(They answer, but can't look anything up.$why)" } else { "(It answers, but can't look anything up.$why)" })
                }
                'refused' { $explain += $(if ($many) { '(They refuse to answer this computer.)' } else { '(It refuses to answer this computer.)' }) }
            }
            if ($R.ManualDns) { $explain += "These DNS servers were typed in by hand on this computer ($($R.ManualDns -replace '[,\s]+', ', '))." }
            $steps = @(
                "Switch this computer to Cloudflare (1.1.1.1) and Google (8.8.8.8) DNS.$offer Or yourself: Settings > Network & internet > Wi-Fi > (your network) properties > DNS server assignment > Edit > Manual > IPv4 on > Preferred DNS 1.1.1.1, Alternate DNS 8.8.8.8 > Save."
            )
            if ($R.ManualDns) {
                $steps += 'Or set DNS back to automatic: same place, DNS server assignment > Edit > Automatic (DHCP) > Save.'
            } else {
                $steps += "Restarting your router often fixes the router's DNS too."
            }
        }
        'DNS_FILTERED' {
            $title = 'Your DNS server is blocking Google'
            $explain = @("Your DNS server ($dns) says www.google.com doesn't exist, while public DNS servers find it normally. Something is filtering names: parental controls, a router or provider 'security' filter, or an ad-blocking DNS.")
            $steps = @(
                "Check your router or provider's app for parental controls, content filters or blocked sites, and turn them off for this device.",
                "Or switch this computer to public DNS (1.1.1.1 and 8.8.8.8).$offer"
            )
        }
        'DNS_BLOCKED' {
            $title = 'Name lookups (DNS) are being blocked'
            $explain = @("This computer reaches the internet by number, but every DNS server fails - yours ($dns) and public ones. Something is blocking DNS: a firewall or security app, a VPN, or the network itself.")
            $steps = @(
                "Turn off any VPN, firewall or antivirus web protection for a minute, then run this tool again.$security",
                "On a public, school or work network: $loginPage",
                $restartRouter
            )
        }
        'DNS_HIJACK' {
            $title = "Google's address is being redirected"
            $explain = @("When this computer looks up www.google.com it gets $($R.DnsSystemIp), a local address - not Google. That usually means a Wi-Fi sign-in page, a parental-control filter, or unwanted software changing your DNS.")
            $steps = @(
                $loginPage,
                'Check your router for parental controls or content filters.',
                "Switch this computer to public DNS (1.1.1.1 and 8.8.8.8).$offer",
                $scan
            )
        }
        'HOSTS_FILE' {
            $title = 'The hosts file is redirecting Google'
            $explain = @("Windows' hosts file contains lines that send Google (or a test site) to the wrong place. Ad blockers, 'focus' apps and malware sometimes add them. The lines are listed in section 7 above.")
            $steps = @(
                "Delete those lines from $($script:Targets.HostsFile) - open it in Notepad as administrator, delete them (or put # at the start), and save.$offer",
                $scan
            )
        }
        'CLOCK' {
            $title = "This computer's clock is wrong"
            $explain = @("The clock is off by $(Format-Duration $R.ClockSkew). Secure websites (https) check the date, so with a wrong date every secure site fails - including Google.")
            $steps = @(
                "Correct the clock.$offer Or: Settings > Time & language > Date & time > turn on 'Set time automatically' and click 'Sync now'.",
                'If the clock is wrong again after the computer was completely off, the small clock battery inside it may be worn out.'
            )
        }
        'HTTPS_INTERCEPTED' {
            $title = 'Secure connections are being blocked or tampered with'
            $explain = @("Secure (https) connections fail their safety check. Common causes: a Wi-Fi sign-in page, antivirus 'web/HTTPS scanning', a school or work filter, or malware.")
            $steps = @(
                $loginPage,
                "If you have antivirus software besides Windows Security, turn off its web or HTTPS protection for a minute and test again.$security",
                'Check that the date and time are correct.',
                $scan
            )
        }
        'GOOGLE_BLOCKED' {
            $title = 'Only Google is blocked - other websites work'
            $explain = @("Other secure websites load, but Google doesn't ($(Get-KindText $R.HttpsGoogle)). Something is blocking Google specifically: parental controls or a filter in the router, a school or work network rule, or a security app.")
            $steps = @(
                "Check your router or provider's app for parental controls, blocked sites or internet schedules.",
                "Turn off any VPN or security app for a minute and test again.$security"
            )
        }
        'IPV6_BROKEN' {
            $title = 'IPv6 is broken on this network'
            $explain = @('This network gives your computer an IPv6 connection that does not actually work. The normal (IPv4) internet works, but programs that try IPv6 first hang or fail.')
            $steps = @(
                $restartRouter,
                "Turn off IPv6 on the Wi-Fi adapter. That's safe: everything keeps working over IPv4.$offer"
            )
        }
        'WEB_BLOCKED' {
            $title = 'Web traffic is being blocked'
            $explain = @("This computer reaches the internet and can look up names, but connections to websites fail ($(Get-KindText $R.HttpsGoogle)). Something blocks web traffic: a firewall or security app, a VPN, or a filter in the router.")
            $steps = @(
                "Turn off any VPN, firewall or antivirus web protection for a minute and test again.$security",
                'Check your router for parental controls, internet schedules or blocked devices.',
                "$restartRouter Then restart this computer."
            )
        }
        'PROXY' {
            $title = 'A proxy setting is breaking web browsing'
            $explain = @("The internet works when this computer connects directly, but Windows is set to send web traffic through a $($R.Proxy), and that doesn't work. Browsers follow this setting. If you didn't set it up on purpose (for example for work), unwanted software probably did.")
            $steps = @(
                "Turn the proxy off.$offer Or: Settings > Network & internet > Proxy > turn off 'Use a proxy server' and 'Use setup script'.",
                'Close and reopen your browser.',
                $scan
            )
        }
        'ALL_OK' {
            $title = 'The internet works from this computer right now'
            $explain = @('Every test passed: Wi-Fi, router, internet, name lookup and secure websites.')
            if ($R.Ncsi -and $R.Ncsi -ne 'Internet') { $explain += "Windows' own check still says 'No internet'. That label can be wrong - what counts is that websites load." }
            $steps = @(
                "If your browser still can't open Google, try a private (InPrivate/Incognito) window, or another browser.",
                "Turn off browser extensions (ad blockers, VPN extensions) and check the browser's own proxy and 'secure DNS' settings.",
                'Restart the computer.',
                'If the problem comes and goes, run this tool again right when it happens - the report will show what failed.'
            )
        }
        default {
            $title = "Couldn't pin down the problem"
            $explain = @('The tests did not point to one clear cause.')
            $steps = @($restartRouter, 'Restart this computer.', $forget)
        }
    }

    $color = if ($Code -eq 'ALL_OK') { 'Green' } else { 'Red' }
    Write-Line ''
    Write-Line ('  ' + ('=' * 66)) $color
    Write-Wrapped "RESULT: $title" '   ' $color
    Write-Line ('  ' + ('=' * 66)) $color
    foreach ($paragraph in $explain) { Write-Wrapped $paragraph '  ' }
    Write-Line ''
    Write-Line '  What to do:' 'Cyan'
    $n = 1
    foreach ($step in $steps) {
        Write-Wrapped $step ("  $n. ")
        $n++
    }
    $notes = @(Get-ExtraNote $Code)
    if ($notes.Count -gt 0) {
        Write-Line ''
        Write-Line '  Also noticed:' 'Yellow'
        foreach ($note in $notes) { Write-Wrapped $note '  - ' }
    }
}

function Get-ExtraNote {
    # Smaller findings worth mentioning next to the main result.
    param([string]$Code)
    $notes = @()
    if ($null -ne $R.Signal -and $R.Signal -lt 40 -and $Code -ne 'ROUTER_UNREACHABLE') {
        $notes += "Your Wi-Fi signal is weak ($($R.Signal)%). A weak signal can stall or drop the connection even when it says 'connected'. Move closer to the router."
    }
    if ($R.Proxy -and $Code -ne 'PROXY') {
        $notes += "Windows is set to use a $($R.Proxy). If you didn't set that up on purpose, turn it off in Settings > Network & internet > Proxy."
    }
    if ($R.OtherRoute -and $Code -ne 'OTHER_ROUTE') {
        $notes += "Internet traffic goes through '$($R.RouteAlias)' instead of Wi-Fi$(if ($R.RouteIsVpn) { ' (it looks like a VPN)' })."
    }
    if ($R.HostsLines.Count -gt 0 -and $Code -ne 'HOSTS_FILE') {
        $notes += 'The hosts file has lines about Google or test sites (see section 7). Remove them if you did not add them.'
    }
    if ($null -ne $R.ClockSkew -and [Math]::Abs($R.ClockSkew) -ge 300 -and $Code -ne 'CLOCK') {
        $notes += "This computer's clock is off by $(Format-Duration $R.ClockSkew). Turn on 'Set time automatically' in Settings > Time & language > Date & time."
    }
    if ($R.Ipv6 -eq 'broken' -and $R.NetByIp -and $Code -ne 'IPV6_BROKEN') {
        $notes += 'This network hands out IPv6, but IPv6 does not work. Restarting the router usually fixes that.'
    }
    return $notes
}

# ----------------------------------------------------------------------------
# Fixes (only run when you answer y)
# ----------------------------------------------------------------------------

function ConvertTo-NoProxyBlob {
    # Windows keeps the proxy switches a second time in the DefaultConnectionSettings
    # value, which is the copy that browsers and .NET read: bytes 4-7 count the
    # changes, byte 8 holds the switches (1 = direct, 2 = proxy server, 4 = setup
    # script, 8 = automatically detect). Returns a copy with only "direct" and
    # "automatically detect" kept, or $null if the value doesn't look right.
    param([byte[]]$Blob)
    if ($null -eq $Blob -or $Blob.Length -lt 12) { return $null }
    $new = [byte[]]$Blob.Clone()
    $new[8] = [byte](($new[8] -band 0x08) -bor 0x01)
    $count = [uint32](([long][BitConverter]::ToUInt32($new, 4) + 1) % 4294967296)
    [Array]::Copy([BitConverter]::GetBytes($count), 0, $new, 4, 4)
    return , $new
}

function Disable-SystemProxy {
    # Turns off "Use a proxy server" and "Use setup script" for this user, like
    # Settings > Network & internet > Proxy does. "Automatically detect settings" stays.
    $key = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
    Set-ItemProperty -Path $key -Name ProxyEnable -Value 0
    Remove-ItemProperty -Path $key -Name AutoConfigURL -ErrorAction SilentlyContinue
    $connections = "$key\Connections"
    $blob = (Get-ItemProperty -Path $connections -Name DefaultConnectionSettings -ErrorAction SilentlyContinue).DefaultConnectionSettings
    $new = ConvertTo-NoProxyBlob $blob
    if ($null -ne $new) { Set-ItemProperty -Path $connections -Name DefaultConnectionSettings -Value $new }
    # Tell programs that are already running that the settings changed.
    try {
        $wininet = 'WifiDoctor.WinInet' -as [type]
        if (-not $wininet) {
            Add-Type -Namespace WifiDoctor -Name WinInet -MemberDefinition '[DllImport("wininet.dll")] public static extern bool InternetSetOption(IntPtr hInternet, int dwOption, IntPtr lpBuffer, int dwBufferLength);'
            $wininet = 'WifiDoctor.WinInet' -as [type]
        }
        [void]$wininet::InternetSetOption([IntPtr]::Zero, 39, [IntPtr]::Zero, 0)   # settings changed
        [void]$wininet::InternetSetOption([IntPtr]::Zero, 37, [IntPtr]::Zero, 0)   # refresh
    } catch { }
}

function Get-FixList {
    param([string]$Code)
    $alias = ([string]$R.AdapterName) -replace "'", "''"
    $refresh = @{
        Question = 'Refresh the Wi-Fi connection now (clear the DNS cache and ask the router for a new address)?'
        Admin    = $true
        Commands = @(
            "Write-Host 'Clearing the DNS cache...' -ForegroundColor Cyan",
            'ipconfig /flushdns | Out-Null',
            "Write-Host 'Asking the router for a new address (this can take up to a minute)...' -ForegroundColor Cyan",
            "ipconfig /release '$alias' | Out-Null",
            "ipconfig /renew '$alias' | Out-Null"
        )
    }
    $flush = @{
        Question = 'Clear the DNS cache now?'
        Admin    = $true
        Commands = @("Write-Host 'Clearing the DNS cache...' -ForegroundColor Cyan", 'ipconfig /flushdns | Out-Null')
    }
    $publicDns = @{
        Question = 'Switch this computer''s Wi-Fi to Cloudflare (1.1.1.1) and Google (8.8.8.8) DNS?'
        Admin    = $true
        Note     = 'To undo this later: Settings > Network & internet > Wi-Fi > (your network) properties > DNS server assignment > Edit > Automatic (DHCP).'
        Commands = @(
            "Write-Host 'Setting DNS servers 1.1.1.1 and 8.8.8.8...' -ForegroundColor Cyan",
            "Set-DnsClientServerAddress -InterfaceIndex $([int]$R.IfIndex) -ServerAddresses @('1.1.1.1', '8.8.8.8')",
            'ipconfig /flushdns | Out-Null'
        )
    }
    $login = @{
        Question    = 'Open the Wi-Fi sign-in page in your browser now?'
        Admin       = $false
        WaitForUser = $true
        Note        = 'Sign in or accept the terms on the page that opens, then come back to this window.'
        Commands    = @("Start-Process '$($script:Targets.LoginPage)'")
    }
    $enable = @{
        Question = "Turn the Wi-Fi adapter '$($R.AdapterName)' back on?"
        Admin    = $true
        Commands = @("Write-Host 'Turning Wi-Fi on...' -ForegroundColor Cyan", "Enable-NetAdapter -Name '$alias' -Confirm:`$false")
    }
    $clock = @{
        Question = "Correct the clock now (it's off by $(Format-Duration $R.ClockSkew))?"
        Admin    = $true
        Commands = @(
            "Write-Host 'Correcting the clock...' -ForegroundColor Cyan",
            "Set-Date -Adjust ([TimeSpan]::FromSeconds($([int]$R.ClockSkew))) | Out-Null"
        )
    }
    $ipv6 = @{
        Question = "Turn off IPv6 on the Wi-Fi adapter '$($R.AdapterName)'?"
        Admin    = $true
        Note     = "To undo this later: Control Panel > Network and Sharing Center > Change adapter settings > right-click '$($R.AdapterName)' > Properties > tick 'Internet Protocol Version 6 (TCP/IPv6)'."
        Commands = @("Write-Host 'Turning off IPv6 on Wi-Fi...' -ForegroundColor Cyan", "Disable-NetAdapterBinding -Name '$alias' -ComponentID ms_tcpip6 -Confirm:`$false")
    }
    $hosts = @{
        Question    = 'Open the hosts file in Notepad (as administrator) so you can delete those lines?'
        Admin       = $false
        WaitForUser = $true
        Note        = 'In Notepad, delete the lines listed in section 7 (or put # at the start of each), press Ctrl+S to save, close Notepad and come back here.'
        Commands    = @("Start-Process -FilePath notepad.exe -Verb RunAs -ArgumentList '$(([string]$script:Targets.HostsFile) -replace "'", "''")'")
    }
    $proxyOff = @{
        Question = 'Turn off the proxy setting now?'
        Admin    = $false
        Note     = "The old setting, in case you need it back: $($R.Proxy)."
        Commands = @(
            'Disable-SystemProxy',
            "Write-Host '  Proxy turned off. Close and reopen your browser.' -ForegroundColor Green"
        )
    }
    switch ($Code) {
        'WIFI_DISABLED'      { return @($enable) }
        'NO_IP'              { return @($refresh) }
        'NO_GATEWAY'         { return @($refresh) }
        'ROUTER_UNREACHABLE' { return @($refresh) }
        'NO_INTERNET'        { return @($refresh) }
        'DNS_BLOCKED'        { return @($refresh) }
        'WEB_BLOCKED'        { return @($refresh) }
        'DNS_CACHE'          { return @($flush) }
        'DNS_BROKEN'         { return @($publicDns) }
        'DNS_FILTERED'       { return @($publicDns) }
        'DNS_HIJACK'         { return @($login, $publicDns) }
        'CAPTIVE_PORTAL'     { return @($login) }
        'HTTPS_INTERCEPTED'  { return @($login) }
        'HOSTS_FILE'         { return @($hosts) }
        'CLOCK'              { return @($clock) }
        'IPV6_BROKEN'        { return @($ipv6) }
        'PROXY'              { return @($proxyOff) }
    }
    return @()
}

function Invoke-AdminCommand {
    # Runs fix commands as administrator. Windows shows its usual "Do you want to
    # allow this app to make changes?" prompt first, unless this already runs as admin.
    param([string[]]$Commands)
    $code = (@("`$ErrorActionPreference = 'Continue'") + $Commands) -join "`r`n"
    if (Test-IsAdmin) {
        try {
            & ([scriptblock]::Create($code))
            return $true
        } catch {
            Write-Result FAIL "A fix failed: $($_.Exception.Message)"
            return $false
        }
    }
    $code += "`r`nWrite-Host ''`r`nWrite-Host 'Done. This window closes by itself.' -ForegroundColor Green`r`nStart-Sleep -Seconds 3"
    $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($code))
    $exe = (Get-Process -Id $PID).Path
    Write-Line '  Windows will ask for administrator permission - click Yes.' 'Yellow'
    try {
        Start-Process -FilePath $exe -Verb RunAs -Wait -ArgumentList "-NoProfile -ExecutionPolicy Bypass -EncodedCommand $encoded" -ErrorAction Stop
        return $true
    } catch {
        Write-Result FAIL "The fix didn't run (the administrator permission was not given)."
        return $false
    }
}

function Test-AfterFix {
    Write-Line ''
    Write-Line '  Testing again (this can take half a minute)...' 'Cyan'
    for ($i = 1; $i -le 5; $i++) {
        Start-Sleep -Seconds 3
        # Same route a browser takes, including any proxy setting.
        $probe = Invoke-Probe $script:Targets.HttpsGoogle 4000 -UseSystemProxy
        if ($probe.Status -gt 0) {
            Write-Result OK 'Google answers now - it looks fixed! Try your browser.'
            return $true
        }
    }
    Write-Result FAIL "Still not working. Go through the 'What to do' steps above."
    return $false
}

function Invoke-FixMenu {
    # Offers the fixes that fit the diagnosis. Returns $true if anything was offered.
    param([string]$Code)
    $fixes = @(Get-FixList $Code)
    if ($fixes.Count -eq 0) { return $false }
    Write-Section 'Fixes this tool can try'
    $chosen = @()
    foreach ($fix in $fixes) {
        if (Read-YesNo $fix.Question) { $chosen += $fix }
    }
    if ($chosen.Count -eq 0) {
        Write-Line '  OK - nothing was changed.'
        return $true
    }
    $adminCommands = @()
    foreach ($fix in $chosen) {
        if ($fix.Note) { Write-Wrapped $fix.Note '  ' 'Yellow' }
        if ($fix.Admin) {
            $adminCommands += $fix.Commands
        } else {
            try { & ([scriptblock]::Create(($fix.Commands -join "`n"))) }
            catch { Write-Result FAIL "That fix failed: $($_.Exception.Message)" }
        }
    }
    if ($adminCommands.Count -gt 0) { [void](Invoke-AdminCommand $adminCommands) }
    if (@($chosen | Where-Object { $_.WaitForUser }).Count -gt 0) {
        [void](Read-Host '  Press Enter here when you are done')
    }
    [void](Test-AfterFix)
    return $true
}

# ----------------------------------------------------------------------------
# Main
# ----------------------------------------------------------------------------

function Save-Report {
    $dir = $script:ReportDir
    if (-not $dir) { $dir = [Environment]::GetFolderPath('Desktop') }
    if (-not $dir -or -not (Test-Path -LiteralPath $dir)) { $dir = $env:USERPROFILE }
    if (-not $dir -or -not (Test-Path -LiteralPath $dir)) { $dir = [System.IO.Path]::GetTempPath() }
    $path = Join-Path $dir 'wifi-doctor-report.txt'
    try {
        [System.IO.File]::WriteAllLines($path, $script:Report.ToArray(), (New-Object System.Text.UTF8Encoding($true)))
        return $path
    } catch {
        return $null
    }
}

function Invoke-Step {
    # Runs one test section; if something unexpected breaks, say so and carry on.
    param([string]$Name)
    try {
        & $Name
    } catch {
        Write-Result WARN "Part of this step couldn't run: $($_.Exception.Message)"
    }
}

function Start-WifiDoctor {
    $ErrorActionPreference = 'Stop'
    $script:Report.Clear()
    $script:R = New-Results
    $script:CanFix = -not $NoFix -and -not (Test-InputRedirected)
    try {
        Write-Line ''
        Write-Line ('  ' + ('=' * 66)) 'Cyan'
        Write-Line '   Wi-Fi Doctor - why does Wi-Fi say "connected" but nothing loads?' 'Cyan'
        Write-Line ('  ' + ('=' * 66)) 'Cyan'
        Write-Line "  $((Get-Date).ToString('yyyy-MM-dd HH:mm'))  |  $(Get-WindowsVersionText)  |  PowerShell $($PSVersionTable.PSVersion)"
        Write-Line '  Testing the connection step by step. This takes up to a minute.'
        Write-Line '  Nothing on this computer is changed unless you say yes to a fix at the end.'

        foreach ($step in @('Test-WifiAdapter', 'Test-IpAddress', 'Test-Router', 'Test-Internet', 'Test-Dns', 'Test-Websites', 'Test-OtherThings')) {
            Invoke-Step $step
        }

        $code = Get-Diagnosis $script:R
        $script:Report.Add('')
        $script:Report.Add("  Diagnosis code: $code")
        Show-Diagnosis $code
        $path = Save-Report
        if ($path) {
            Write-Line ''
            Write-Line "  These results were also saved to: $path"
        }
        if ($script:CanFix) {
            if (Invoke-FixMenu $code) { [void](Save-Report) }
        }
    } catch {
        Write-Line ''
        Write-Line "  Something went wrong: $($_.Exception.Message)" 'Red'
        [void](Save-Report)
    } finally {
        if (-not $NoPause -and -not (Test-InputRedirected)) {
            Write-Host ''
            [void](Read-Host '  Press Enter to close')
        }
    }
}

# Run, unless this file was dot-sourced (". .\wifi-doctor.ps1") to use its functions.
if ($MyInvocation.InvocationName -ne '.') { Start-WifiDoctor }
