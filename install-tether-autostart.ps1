$ErrorActionPreference = "Stop"
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$LogPath = Join-Path $env:LOCALAPPDATA "android-tether-install.log"
function Write-InstallLog([string]$Msg) {
    $line = "[" + (Get-Date -Format "yyyy-MM-dd HH:mm:ss") + "] " + $Msg
    Write-Host $line
    Add-Content -LiteralPath $LogPath -Value $line -Encoding UTF8
}

"" | Set-Content -LiteralPath $LogPath -Encoding UTF8

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Write-InstallLog "ERROR: 需要管理员权限运行 install-tether-autostart.ps1"
    exit 1
}

$TaskName = "AndroidTetherSeamless"
$VbsLauncher = Join-Path $PSScriptRoot "launch-tether-silent.vbs"
$MainScript = Join-Path $PSScriptRoot "android-tether-seamless.ps1"

if (-not (Test-Path -LiteralPath $VbsLauncher)) { throw "未找到 $VbsLauncher" }
if (-not (Test-Path -LiteralPath $MainScript)) { throw "未找到 $MainScript" }

# 1. 确保旧的 USBPhoneProxyWatcher 保持禁用，避免冲突
$oldTask = Get-ScheduledTask -TaskName "USBPhoneProxyWatcher" -ErrorAction SilentlyContinue
if ($oldTask -and $oldTask.State -ne "Disabled") {
    Stop-ScheduledTask -TaskName "USBPhoneProxyWatcher" -ErrorAction SilentlyContinue
    Disable-ScheduledTask -TaskName "USBPhoneProxyWatcher" -ErrorAction SilentlyContinue | Out-Null
    Write-InstallLog "已停止并禁用旧任务 USBPhoneProxyWatcher"
}

# 2. 停止旧的 android-tether-seamless.ps1 Watch 进程
Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -like '*android-tether-seamless.ps1*' } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }

# 3. 注册 Highest 权限登录自启任务
$action = New-ScheduledTaskAction -Execute "wscript.exe" -Argument "`"$VbsLauncher`""
$trigger = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
$principal = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType Interactive -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -ExecutionTimeLimit ([TimeSpan]::Zero) `
    -RestartCount 3 `
    -RestartInterval (New-TimeSpan -Minutes 1) `
    -MultipleInstances IgnoreNew

Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Description "安卓 USB 网络共享开机自启与有线/无线热点无感切换" -Force | Out-Null
Write-InstallLog "已注册最高权限开机自启计划任务: $TaskName"

# 4. 立即执行一次 Once 确保当前网卡 Metric 生效，并拉起后台守护
& $MainScript -Mode Once
Start-ScheduledTask -TaskName $TaskName
Start-Sleep -Seconds 2
$t = Get-ScheduledTask -TaskName $TaskName
Write-InstallLog ("任务状态: {0}={1}" -f $TaskName, $t.State)
Write-InstallLog "INSTALL_OK"
