param(
    [ValidateSet("Watch", "Once", "Status", "Restore")]
    [string]$Mode = "Watch",
    [string]$HotspotSsid = "",
    [int]$UsbMetric = 15,
    [int]$WlanMetric = 30,
    [int]$PollSeconds = 2,
    [switch]$NoAutoUsb
)

$ErrorActionPreference = "Stop"
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$LocalConfigPath = Join-Path $PSScriptRoot "tether-config.local.json"
if ([string]::IsNullOrWhiteSpace($HotspotSsid) -and (Test-Path -LiteralPath $LocalConfigPath)) {
    try {
        $cfg = Get-Content -LiteralPath $LocalConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($cfg -and $cfg.HotspotSsid) {
            $HotspotSsid = [string]$cfg.HotspotSsid
        }
    } catch {}
}

$WatchLogPath = Join-Path $env:LOCALAPPDATA "android-tether-seamless.log"
$TaskName = "AndroidTetherSeamless"
$script:LastUsbTriggerAt = [datetime]::MinValue
$script:LastWlanTriggerAt = [datetime]::MinValue
$script:WarnedNoAdmin = $false

function Write-Log([string]$Message) {
    $line = "[" + (Get-Date -Format "yyyy-MM-dd HH:mm:ss") + "] " + $Message
    Write-Host $line
    if ($Mode -eq "Watch") {
        try {
            if ((Test-Path -LiteralPath $WatchLogPath) -and ((Get-Item -LiteralPath $WatchLogPath).Length -gt 262144)) {
                $tail = Get-Content -LiteralPath $WatchLogPath -Tail 200 -Encoding UTF8 -ErrorAction SilentlyContinue
                $tail | Set-Content -LiteralPath $WatchLogPath -Encoding UTF8
            }
            Add-Content -LiteralPath $WatchLogPath -Value $line -Encoding UTF8
        } catch {}
    }
}

function Test-IsAdmin {
    try {
        return ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch {
        return $false
    }
}

function Resolve-AdbPath {
    $cmd = Get-Command adb -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }

    $candidates = @(
        (Join-Path $env:LOCALAPPDATA "Microsoft\WinGet\Links\adb.exe"),
        (Join-Path $env:LOCALAPPDATA "Android\Sdk\platform-tools\adb.exe")
    )
    $pkgDirs = Get-ChildItem -Path (Join-Path $env:LOCALAPPDATA "Microsoft\WinGet\Packages") -Filter "Google.PlatformTools*" -Directory -ErrorAction SilentlyContinue
    foreach ($d in $pkgDirs) {
        $candidates += (Join-Path $d.FullName "platform-tools\adb.exe")
    }
    foreach ($p in $candidates) {
        if (Test-Path -LiteralPath $p) { return $p }
    }
    return $null
}

function Invoke-Adb([string]$Adb, [string[]]$Arguments, [int]$TimeoutMs = 5000) {
    if (-not $Adb) { return @() }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Adb
    $escaped = foreach ($a in $Arguments) {
        if ($a -match '[\s"]') { '"' + ($a -replace '"', '\"') + '"' } else { $a }
    }
    $psi.Arguments = ($escaped -join " ")
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true

    try {
        $p = [System.Diagnostics.Process]::Start($psi)
        if (-not $p) { return @() }
        try {
            $outTask = $p.StandardOutput.ReadToEndAsync()
            $errTask = $p.StandardError.ReadToEndAsync()
            if (-not $p.WaitForExit($TimeoutMs)) {
                try { $p.Kill() } catch {}
                return @()
            }
            $stdout = $outTask.GetAwaiter().GetResult()
            [void]$errTask.GetAwaiter().GetResult()
            if ([string]::IsNullOrEmpty($stdout)) { return @() }
            return ($stdout -split "`r?`n")
        } finally {
            $p.Dispose()
        }
    } catch {
        return @()
    }
}

function Get-AuthorizedAdbSerial([string]$Adb) {
    if (-not $Adb) { return $null }
    $lines = Invoke-Adb -Adb $Adb -Arguments @("devices")
    foreach ($line in $lines) {
        if ($line -match '^(\S+)\s+device\b') {
            return $matches[1]
        }
    }
    return $null
}

function Find-AndroidRndisAdapter {
    $adapters = Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object {
        $_.Status -eq "Up" -and $_.InterfaceDescription -match 'Remote NDIS|RNDIS|Android|HONOR|USB.*Ethernet|NCM'
    }
    foreach ($a in $adapters) {
        $ip = Get-NetIPAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object { $_.IPAddress -and $_.IPAddress -notlike "169.254.*" } |
            Select-Object -First 1
        if ($ip) {
            return [pscustomobject]@{
                Name         = $a.Name
                IfIndex      = $a.ifIndex
                Description  = $a.InterfaceDescription
                LinkSpeed    = $a.LinkSpeed
                IPAddress    = $ip.IPAddress
                PrefixLength = $ip.PrefixLength
            }
        }
    }
    return $null
}

function Get-WlanState {
    $out = & netsh wlan show interfaces 2>$null
    $state = $null
    $ssid = $null
    foreach ($line in $out) {
        if ($line -match '^\s*State\s*:\s*(.+)$') { $state = $matches[1].Trim() }
        if ($line -match '^\s*SSID\s*:\s*(.+)$') { $ssid = $matches[1].Trim() }
    }
    $adapter = Get-NetAdapter -Name "WLAN" -ErrorAction SilentlyContinue
    $ip = $null
    if ($adapter) {
        $ip = Get-NetIPAddress -InterfaceIndex $adapter.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object { $_.IPAddress -and $_.IPAddress -notlike "169.254.*" } |
            Select-Object -First 1
    }
    return [pscustomobject]@{
        Connected = ($state -eq "connected")
        State     = $state
        SSID      = $ssid
        IfIndex   = if ($adapter) { $adapter.ifIndex } else { $null }
        IPAddress = if ($ip) { $ip.IPAddress } else { $null }
    }
}

function Ensure-InterfaceMetric([int]$IfIndex, [string]$Alias, [int]$TargetMetric) {
    $ipIf = Get-NetIPInterface -InterfaceIndex $IfIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue
    if (-not $ipIf) { return }
    if ($ipIf.AutomaticMetric -eq "Disabled" -and $ipIf.InterfaceMetric -eq $TargetMetric) {
        return
    }
    if (-not (Test-IsAdmin)) {
        if (-not $script:WarnedNoAdmin) {
            Write-Log "[Warn] 当前无管理员权限，跳过调整 $Alias Metric=$TargetMetric（建议通过开机自启计划任务运行）。"
            $script:WarnedNoAdmin = $true
        }
        return
    }
    Set-NetIPInterface -InterfaceIndex $IfIndex -AddressFamily IPv4 -AutomaticMetric Disabled -InterfaceMetric $TargetMetric -ErrorAction SilentlyContinue
    Write-Log "[Metric] 已设置 $Alias (ifIndex=$IfIndex) IPv4 Metric=$TargetMetric"
}

function Step-Once([string]$Adb, [ref]$WasRndisUp) {
    $rndis = Find-AndroidRndisAdapter
    $wlan = Get-WlanState

    # 1. 若无有效 RNDIS 网卡且检测到已授权 ADB 设备，自动拉起 rndis,adb 复合模式（不改手机 offload 设置）
    if (-not $rndis -and -not $NoAutoUsb -and $Adb) {
        $now = Get-Date
        if (($now - $script:LastUsbTriggerAt).TotalSeconds -ge 15) {
            $serial = Get-AuthorizedAdbSerial -Adb $Adb
            if ($serial) {
                $script:LastUsbTriggerAt = $now
                Write-Log "[USB] 检测到手机 $serial，正在开启 USB 网络共享 (rndis,adb)..."
                Invoke-Adb -Adb $Adb -Arguments @("-s", $serial, "shell", "svc", "usb", "setFunctions", "rndis,adb") -TimeoutMs 6000 | Out-Null
                Start-Sleep -Seconds 3
                $rndis = Find-AndroidRndisAdapter
                if ($rndis) {
                    Write-Log "[USB] 有线共享就绪: $($rndis.Name) ($($rndis.IPAddress), $($rndis.LinkSpeed))"
                }
            }
        }
    }

    # 2. 有线优先 Metric 管理（不动 FlClash、不动系统代理）
    if ($rndis) {
        Ensure-InterfaceMetric -IfIndex $rndis.IfIndex -Alias $rndis.Name -TargetMetric $UsbMetric
        $WasRndisUp.Value = $true
    } else {
        # 若刚拔线且 WLAN 未连接，主动尝试拉起热点回落
        if ($WasRndisUp.Value -and -not $wlan.Connected -and $HotspotSsid) {
            $now = Get-Date
            if (($now - $script:LastWlanTriggerAt).TotalSeconds -ge 10) {
                $script:LastWlanTriggerAt = $now
                Write-Log "[WLAN] 检测到 USB 断开且 WLAN 未连接，尝试连接热点: $HotspotSsid"
                & netsh wlan connect name="$HotspotSsid" 2>$null | Out-Null
            }
        }
        $WasRndisUp.Value = $false
    }

    if ($wlan.Connected -and $wlan.IfIndex) {
        Ensure-InterfaceMetric -IfIndex $wlan.IfIndex -Alias "WLAN" -TargetMetric $WlanMetric
    }
}

function Show-Status([string]$Adb) {
    $isAdmin = Test-IsAdmin
    $rndis = Find-AndroidRndisAdapter
    $wlan = Get-WlanState
    $routes = Get-NetRoute -DestinationPrefix "0.0.0.0/0" -ErrorAction SilentlyContinue | Sort-Object { $_.RouteMetric + $_.InterfaceMetric }
    $primary = $routes | Select-Object -First 1

    Write-Host "================ 安卓无感切换与网络诊断 ================"
    Write-Host ("管理员权限 : {0}" -f $(if ($isAdmin) { "是" } else { "否 (仅只读查看)" }))
    if ($primary) {
        $modeTag = if ($rndis -and $primary.InterfaceAlias -eq $rndis.Name) { "USB 有线共享优先" } elseif ($primary.InterfaceAlias -eq "WLAN") { "Wi-Fi 无线" } else { $primary.InterfaceAlias }
        Write-Host ("当前主出口 : {0} -> 网关 {1} (总跃点 {2})" -f $modeTag, $primary.NextHop, ($primary.RouteMetric + $primary.InterfaceMetric))
    } else {
        Write-Host "当前主出口 : 无默认路由"
    }

    if ($rndis) {
        $rIf = Get-NetIPInterface -InterfaceIndex $rndis.IfIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue
        Write-Host ("USB RNDIS  : Up | {0} | IP {1} | 速率 {2} | Metric={3}" -f $rndis.Name, $rndis.IPAddress, $rndis.LinkSpeed, $rIf.InterfaceMetric)
    } else {
        Write-Host "USB RNDIS  : 未连接"
    }

    if ($wlan.Connected) {
        $wIf = Get-NetIPInterface -InterfaceIndex $wlan.IfIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue
        Write-Host ("WLAN 热点  : 已连接 [{0}] | IP {1} | Metric={2}" -f $wlan.SSID, $wlan.IPAddress, $wIf.InterfaceMetric)
    } else {
        Write-Host ("WLAN 热点  : 未连接 ({0})" -f $wlan.State)
    }

    $serial = if ($Adb) { Get-AuthorizedAdbSerial -Adb $Adb } else { $null }
    Write-Host ("ADB 设备   : {0}" -f $(if ($serial) { "在线 ($serial)" } elseif ($Adb) { "未检测到已授权设备" } else { "未找到 adb.exe" }))

    $flProc = Get-Process -Name "FlClash" -ErrorAction SilentlyContinue | Select-Object -First 1
    $flCore = Get-Process -Name "FlClashCore" -ErrorAction SilentlyContinue | Select-Object -First 1
    $flTun = Get-NetAdapter -Name "FlClash*" -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq "Up" } | Select-Object -First 1
    $flMtu = (netsh interface ipv4 show subinterfaces | Select-String "FlClash" | ForEach-Object { $_.Line.Trim() }) -join "; "
    Write-Host ("FlClash    : UI={0} Core={1} TUN={2} ({3})" -f $(if ($flProc) { $flProc.Id } else { "未运行" }), $(if ($flCore) { $flCore.Id } else { "未运行" }), $(if ($flTun) { "Up" } else { "Down" }), $flMtu)

    $taskNew = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    $taskOld = Get-ScheduledTask -TaskName "USBPhoneProxyWatcher" -ErrorAction SilentlyContinue
    Write-Host ("开机自启   : {0}={1} | 旧任务 USBPhoneProxyWatcher={2}" -f $TaskName, $(if ($taskNew) { $taskNew.State } else { "未安装" }), $(if ($taskOld) { $taskOld.State } else { "无" }))

    Write-Host "--- 连通性快速测试 (走现有 FlClash) ---"
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    $ipOut = & curl.exe --noproxy "*" -sS -m 8 -w " (http=%{http_code}, ttfb=%{time_starttransfer}s)" "https://api.ipify.org" 2>$null
    $ipRc = $LASTEXITCODE
    Write-Host ("出口 IP    : {0}" -f $(if ($ipRc -eq 0 -and $ipOut) { ($ipOut -join " ").Trim() } else { "请求超时或不可达 (exit=$ipRc)" }))
    $gOut = & curl.exe --noproxy "*" -sS -o NUL -m 8 -w "http=%{http_code}, tls=%{time_appconnect}s, ttfb=%{time_starttransfer}s" "https://www.gstatic.com/generate_204" 2>$null
    $gRc = $LASTEXITCODE
    $ErrorActionPreference = $prevEap
    Write-Host ("Google 204 : {0}" -f $(if ($gRc -eq 0 -and $gOut) { ($gOut -join " ").Trim() } else { "请求超时或不可达 (exit=$gRc)" }))
    Write-Host "========================================================"
}

function Restore-Metrics {
    if (-not (Test-IsAdmin)) {
        throw "Restore 模式需要管理员权限以恢复网卡自动 Metric。"
    }
    $wlan = Get-NetAdapter -Name "WLAN" -ErrorAction SilentlyContinue
    if ($wlan) {
        Set-NetIPInterface -InterfaceIndex $wlan.ifIndex -AddressFamily IPv4 -AutomaticMetric Enabled -ErrorAction SilentlyContinue
        Write-Host "[Restore] 已恢复 WLAN 自动 Metric"
    }
    $rndis = Find-AndroidRndisAdapter
    if ($rndis) {
        Set-NetIPInterface -InterfaceIndex $rndis.IfIndex -AddressFamily IPv4 -AutomaticMetric Enabled -ErrorAction SilentlyContinue
        Write-Host "[Restore] 已恢复 $($rndis.Name) 自动 Metric"
    }
}

$adbExe = Resolve-AdbPath
$wasRndis = $false

switch ($Mode) {
    "Status" {
        Show-Status -Adb $adbExe
    }
    "Restore" {
        Restore-Metrics
    }
    "Once" {
        Step-Once -Adb $adbExe -WasRndisUp ([ref]$wasRndis)
    }
    "Watch" {
        Write-Log "[Watch] 安卓 USB/热点无感切换守护已启动 (Hotspot=$HotspotSsid, UsbMetric=$UsbMetric, WlanMetric=$WlanMetric, Admin=$(Test-IsAdmin))"
        while ($true) {
            try {
                Step-Once -Adb $adbExe -WasRndisUp ([ref]$wasRndis)
            } catch {
                Write-Log "[Watch] 异常: $($_.Exception.Message)"
            }
            Start-Sleep -Seconds $PollSeconds
        }
    }
}
