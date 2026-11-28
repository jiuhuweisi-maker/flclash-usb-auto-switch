@echo off
title USB Phone Proxy Auto-Watcher (127.0.0.1:17890 -^> Phone:7890)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0usb-proxy-auto.ps1" -Mode Watch
pause
