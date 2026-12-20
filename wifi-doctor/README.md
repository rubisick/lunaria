# Wi-Fi Doctor (Windows)

Finds out why Wi-Fi says **"connected"** but nothing loads (no Google, no websites).

It tests the connection one step at a time and tells you, in plain English, which
step is broken and what to do:

1. Wi-Fi adapter and signal
2. IP address from the router
3. The router itself
4. The internet, reached by number (no names needed)
5. Name lookup (DNS), which turns `google.com` into an address
6. Websites: a Wi-Fi sign-in page, Google over https
7. Other things that block the internet: a proxy, a VPN, the hosts file, a wrong
   clock, security software

At the end it can try a safe fix that matches the problem, but **only if you
answer `y`**. Running the tests changes nothing on the computer.

Works on Windows 10 and 11. Nothing needs to be installed.

## 1. Get the files onto the computer

Download **wifi-doctor.zip**, which has everything in one file:
https://raw.githubusercontent.com/rubisick/lunaria/claude/modest-albattani-0rbwr8/wifi-doctor/wifi-doctor.zip

The computer has no internet, so download it one of these ways:

- **Phone hotspot**: turn on your phone's hotspot (or USB tethering), connect the
  computer to it, and download the zip on the computer.
- **USB**: download the zip on another device and copy it over with a USB stick
  or the phone's USB cable.

If your browser warns that the file "can harm your computer", choose **Keep**.
Then right-click the zip file, choose **Extract All**, and open the folder that
appears. (The two files `wifi-doctor.bat` and `wifi-doctor.ps1` can also be
downloaded one by one; just keep them in the same folder.)

**Then connect the computer back to the Wi-Fi that doesn't work.** The tool tests
whatever network the computer is on right now.

## 2. Run it

Double-click **`wifi-doctor.bat`**.

- If Windows says "Windows protected your PC", click **More info**, then
  **Run anyway**. If it asks "Do you want to run this file?", click **Run**.
- Or right-click `wifi-doctor.ps1` and choose **Run with PowerShell**. On
  Windows 11 that option may be under **Show more options**.

The tests take up to a minute. Then you get a **RESULT** that says what's wrong,
and a list of what to do.

## 3. Fixes

If there is a fix it can try, it asks first, for example:

```
Switch this computer's Wi-Fi to Cloudflare (1.1.1.1) and Google (8.8.8.8) DNS? [y/N]
```

Type `y` and press Enter to try it, or just press Enter to skip it. Some fixes need
administrator rights, so Windows asks "Do you want to allow this app to make
changes?": click **Yes**. After a fix it tests again and tells you if it worked.
For changes you may want to undo later, it also tells you how to undo them.

| Problem found | Fix it offers |
| --- | --- |
| Wi-Fi adapter turned off | Turn it back on |
| No address, router or internet not answering | Clear the DNS cache and get a new address from the router |
| Windows remembers a failed name lookup | Clear the DNS cache |
| Broken or blocking DNS server | Use Cloudflare (1.1.1.1) and Google (8.8.8.8) DNS |
| Wi-Fi sign-in page (hotel, cafe, school) | Open the sign-in page |
| Clock is wrong | Set the clock right |
| Broken IPv6 | Turn off IPv6 on the Wi-Fi adapter |
| Broken proxy setting | Turn the proxy off |
| Hosts file redirects Google | Open the hosts file in Notepad |

## The report

The results are saved on the Desktop as **`wifi-doctor-report.txt`**. If you ask
someone for help (your internet provider, a friend, a technician), send them that
file: it has the technical details.

## Privacy

Besides your router and your DNS server, the tests only connect to well-known
public services: Cloudflare (1.1.1.1, cloudflare.com), Google (8.8.8.8,
google.com, gstatic.com), Microsoft's connection test page (msftconnecttest.com),
and neverssl.com if you open the sign-in page. These are plain test connections,
like a browser opening a page: no information about you or your computer is sent,
and the report stays on your computer.

## Options (for people comfortable with PowerShell)

```
powershell -ExecutionPolicy Bypass -File .\wifi-doctor.ps1 -NoFix -NoPause
```

- `-NoFix`: only diagnose, don't offer fixes.
- `-NoPause`: don't wait for Enter at the end.
