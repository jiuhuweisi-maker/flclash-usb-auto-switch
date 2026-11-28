@echo off
title Refresh Edge Copilot Region Cache
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0refresh-edge-copilot.ps1"
pause
