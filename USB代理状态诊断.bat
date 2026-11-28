@echo off
title USB Proxy Status Check
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0usb-proxy-auto.ps1" -Mode Status
pause
