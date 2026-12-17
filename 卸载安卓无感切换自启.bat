@echo off
chcp 65001 >nul
net session >nul 2>&1
if %errorlevel% neq 0 (
    echo 正在请求管理员权限以卸载开机自启任务并恢复网卡 Metric...
    powershell -NoProfile -Command "Start-Process -FilePath 'powershell.exe' -ArgumentList '-NoProfile -ExecutionPolicy Bypass -Command \"Stop-ScheduledTask -TaskName AndroidTetherSeamless -ErrorAction SilentlyContinue; Unregister-ScheduledTask -TaskName AndroidTetherSeamless -Confirm:\$false -ErrorAction SilentlyContinue; & ''%~dp0android-tether-seamless.ps1'' -Mode Restore\"' -Verb RunAs -Wait"
) else (
    powershell -NoProfile -ExecutionPolicy Bypass -Command "Stop-ScheduledTask -TaskName AndroidTetherSeamless -ErrorAction SilentlyContinue; Unregister-ScheduledTask -TaskName AndroidTetherSeamless -Confirm:$false -ErrorAction SilentlyContinue; & '%~dp0android-tether-seamless.ps1' -Mode Restore"
)
echo 已卸载 AndroidTetherSeamless 并恢复自动 Metric。
pause
