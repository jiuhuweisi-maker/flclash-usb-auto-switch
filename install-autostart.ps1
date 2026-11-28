$ErrorActionPreference = "Stop"
$TaskName = "USBPhoneProxyWatcher"
$WatchScript = Join-Path $PSScriptRoot "usb-proxy-auto.ps1"
$VbsLauncher = Join-Path $PSScriptRoot "launch-watch-silent.vbs"

$action = New-ScheduledTaskAction -Execute "wscript.exe" -Argument "`"$VbsLauncher`""
$trigger = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) -MultipleInstances IgnoreNew

Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings -Description "Seamless auto switch between Android Phone USB proxy and FlClash WLAN fallback" -Force | Out-Null
Write-Host "[Autostart] Registered scheduled task '$TaskName' -> $WatchScript"
