@echo off
chcp 65001 >nul
net session >nul 2>&1
if %errorlevel% neq 0 (
    echo 正在请求管理员权限以注册开机自启计划任务...
    powershell -NoProfile -Command "Start-Process -FilePath 'powershell.exe' -ArgumentList '-NoProfile -ExecutionPolicy Bypass -File \"%~dp0install-tether-autostart.ps1\"' -Verb RunAs -Wait"
) else (
    powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0install-tether-autostart.ps1"
)
echo.
type "%LOCALAPPDATA%\android-tether-install.log" 2>nul
pause
