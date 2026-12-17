@echo off
chcp 65001 >nul
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0android-tether-seamless.ps1" -Mode Status
pause
