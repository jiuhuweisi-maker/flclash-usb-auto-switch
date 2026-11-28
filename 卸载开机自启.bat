@echo off
title Uninstall USB Proxy Autostart Task
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Unregister-ScheduledTask -TaskName 'USBPhoneProxyWatcher' -Confirm:$false -ErrorAction SilentlyContinue; Write-Host '[Autostart] Removed USBPhoneProxyWatcher.'"
pause
