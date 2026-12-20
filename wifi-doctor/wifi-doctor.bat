@echo off
title Wi-Fi Doctor
rem Double-click this file to run Wi-Fi Doctor.
rem Keep it in the same folder as wifi-doctor.ps1.

if not exist "%~dp0wifi-doctor.ps1" (
    echo.
    echo  wifi-doctor.ps1 was not found next to this file.
    echo  If the files are still inside a .zip file, extract them first:
    echo  right-click the .zip file, choose Extract All, then open the
    echo  extracted folder and double-click wifi-doctor.bat there.
    echo.
    pause
    exit /b 1
)

"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%~dp0wifi-doctor.ps1" %*
if errorlevel 1 pause
