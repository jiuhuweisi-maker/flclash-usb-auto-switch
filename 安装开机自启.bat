@echo off
title Install USB Proxy Autostart Task
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0install-autostart.ps1"
pause
