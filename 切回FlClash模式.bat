@echo off
title Switch Back to FlClash Mode
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0usb-proxy-auto.ps1" -Mode SwitchToFlClash
pause
