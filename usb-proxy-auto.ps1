param(
    [ValidateSet("Watch", "Once", "Restore", "SwitchToFlClash", "Status")]
    [string]$Mode = "Watch",
    [int]$LocalPort = 17890,
    [int]$PhonePort = 7890,
    [int]$PollSeconds = 2,
    [switch]$SkipEnvVars,
    [switch]$KeepFlClash,
    [switch]$NoRelaunchFlClash,
    [switch]$DisableTun
)

$ErrorActionPreference = "Stop"
$RegPath = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings"
$BackupPath = Join-Path $env:LOCALAPPDATA "usb-proxy-backup.json"
$WatchLogPath = Join-Path $env:LOCALAPPDATA "usb-proxy-watch.log"
$FlClashSharedPrefs = Join-Path $env:APPDATA "com.follow\clash\shared_preferences.json"
$UsbTunProfileId = "390000000000000001"
$WatcherTaskName = "USBPhoneProxyWatcher"
$script:SuspendedFlClash = $false
$script:UsingUsbTun = $false
$script:FlClashExePath = $null

function Write-Log([string]$Message) {
    Write-Host $Message
    if ($Mode -eq "Watch") {
        try {
            if ((Test-Path -LiteralPath $WatchLogPath) -and ((Get-Item -LiteralPath $WatchLogPath).Length -gt 262144)) {
                $tail = Get-Content -LiteralPath $WatchLogPath -Tail 200 -Encoding UTF8 -ErrorAction SilentlyContinue
                $tail | Set-Content -LiteralPath $WatchLogPath -Encoding UTF8
            }
            Add-Content -LiteralPath $WatchLogPath -Value ("[" + (Get-Date -Format "yyyy-MM-dd HH:mm:ss") + "] " + $Message) -Encoding UTF8
        } catch {}
    }
}

Add-Type -TypeDefinition @"
using System;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text.RegularExpressions;
using Microsoft.Win32;

public static class WinInetHelper {
    public delegate bool CtrlHandler(int ctrlType);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetConsoleCtrlHandler(CtrlHandler handler, bool add);

    [DllImport("wininet.dll", SetLastError = true)]
    public static extern bool InternetSetOption(IntPtr hInternet, int dwOption, IntPtr lpBuffer, int dwBufferLength);

    [DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Auto)]
    public static extern IntPtr SendMessageTimeout(
        IntPtr hWnd, uint Msg, UIntPtr wParam, string lParam,
        uint fuFlags, uint uTimeout, out UIntPtr lpdwResult);

    private static CtrlHandler _handler;
    private static string _backupPath;
    private static string _adbPath;
    private static int _localPort;
    private static bool _skipEnvVars;

    public static void RefreshProxy() {
        const int INTERNET_OPTION_SETTINGS_CHANGED = 39;
        const int INTERNET_OPTION_REFRESH = 37;
        InternetSetOption(IntPtr.Zero, INTERNET_OPTION_SETTINGS_CHANGED, IntPtr.Zero, 0);
        InternetSetOption(IntPtr.Zero, INTERNET_OPTION_REFRESH, IntPtr.Zero, 0);
    }

    public static void BroadcastEnvChange() {
        UIntPtr result;
        SendMessageTimeout(new IntPtr(0xffff), 0x001A, UIntPtr.Zero, "Environment", 0x0002, 1000, out result);
    }

    private static string MatchJsonString(string json, string key) {
        var m = Regex.Match(json, "\"" + Regex.Escape(key) + "\"\\s*:\\s*(null|\"((?:\\\\.|[^\"\\\\])*)\")");
        if (!m.Success || m.Groups[1].Value == "null") return null;
        return Regex.Unescape(m.Groups[2].Value);
    }

    private static int MatchJsonInt(string json, string key, int defVal) {
        var m = Regex.Match(json, "\"" + Regex.Escape(key) + "\"\\s*:\\s*(\\d+)");
        int v;
        return (m.Success && int.TryParse(m.Groups[1].Value, out v)) ? v : defVal;
    }

    public static void RestoreFromBackupNative() {
        try {
            if (!string.IsNullOrEmpty(_adbPath) && File.Exists(_adbPath)) {
                var psi = new ProcessStartInfo(_adbPath, "forward --remove tcp:" + _localPort) {
                    CreateNoWindow = true,
                    UseShellExecute = false
                };
                using (var p = Process.Start(psi)) {
                    if (p != null) p.WaitForExit(1500);
                }
            }
        } catch {}

        try {
            if (string.IsNullOrEmpty(_backupPath) || !File.Exists(_backupPath)) return;
            string json = File.ReadAllText(_backupPath);
            int proxyEnable = MatchJsonInt(json, "ProxyEnable", 0);
            string proxyServer = MatchJsonString(json, "ProxyServer");
            string autoConfig = MatchJsonString(json, "AutoConfigURL");

            using (var key = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Internet Settings", true)) {
                if (key != null) {
                    key.SetValue("ProxyEnable", proxyEnable, RegistryValueKind.DWord);
                    if (!string.IsNullOrEmpty(proxyServer)) key.SetValue("ProxyServer", proxyServer, RegistryValueKind.String);
                    else key.DeleteValue("ProxyServer", false);
                    if (!string.IsNullOrEmpty(autoConfig)) key.SetValue("AutoConfigURL", autoConfig, RegistryValueKind.String);
                }
            }
            RefreshProxy();

            if (!_skipEnvVars) {
                Environment.SetEnvironmentVariable("HTTP_PROXY", MatchJsonString(json, "HTTP_PROXY"), EnvironmentVariableTarget.User);
                Environment.SetEnvironmentVariable("HTTPS_PROXY", MatchJsonString(json, "HTTPS_PROXY"), EnvironmentVariableTarget.User);
                Environment.SetEnvironmentVariable("ALL_PROXY", MatchJsonString(json, "ALL_PROXY"), EnvironmentVariableTarget.User);
                BroadcastEnvChange();
            }
            File.Delete(_backupPath);
        } catch {}
    }

    public static void InstallCloseHandler(string backupPath, string adbPath, int localPort, bool skipEnvVars) {
        _backupPath = backupPath;
        _adbPath = adbPath;
        _localPort = localPort;
        _skipEnvVars = skipEnvVars;
        _handler = delegate(int ctrlType) {
            RestoreFromBackupNative();
            return false;
        };
        SetConsoleCtrlHandler(_handler, true);
    }
}
"@ -ErrorAction SilentlyContinue | Out-Null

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
    throw "adb.exe not found. Please install Google.PlatformTools (winget install Google.PlatformTools)."
}

function Resolve-FlClashExe {
    if ($script:FlClashExePath -and (Test-Path -LiteralPath $script:FlClashExePath)) {
        return $script:FlClashExePath
    }
    $running = Get-Process -Name "FlClash" -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($running -and $running.Path -and (Test-Path -LiteralPath $running.Path)) {
        $script:FlClashExePath = $running.Path
        return $running.Path
    }
    $candidates = @(
        (Join-Path $env:ProgramFiles "FlClash\FlClash.exe"),
        (Join-Path $env:LOCALAPPDATA "Programs\FlClash\FlClash.exe"),
        "D:\Program Files\FlClash\FlClash.exe",
        "C:\Program Files\FlClash\FlClash.exe"
    )
    foreach ($reg in @("HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*", "HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*")) {
        $items = Get-ItemProperty $reg -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -match "FlClash" }
        foreach ($item in $items) {
            if ($item.InstallLocation) {
                $candidates += (Join-Path $item.InstallLocation "FlClash.exe")
            }
        }
    }
    foreach ($p in $candidates) {
        if ($p -and (Test-Path -LiteralPath $p)) {
            $script:FlClashExePath = $p
            return $p
        }
    }
    return $null
}

function Invoke-Adb([string]$Adb, [string[]]$Arguments, [int]$TimeoutMs = 5000) {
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

function Get-AdbDeviceState([string]$Adb) {
    $lines = Invoke-Adb -Adb $Adb -Arguments @("devices")
    $fallback = $null
    foreach ($line in $lines) {
        if ($line -match '^(\S+)\s+device\b') {
            return @{ Serial = $matches[1]; State = "device" }
        }
        if (-not $fallback -and $line -match '^(\S+)\s+(unauthorized|offline|authorizing)\b') {
            $fallback = @{ Serial = $matches[1]; State = $matches[2] }
        }
    }
    if ($fallback) { return $fallback }
    return @{ Serial = $null; State = "none" }
}

function Get-AuthorizedDevice([string]$Adb) {
    $dev = Get-AdbDeviceState -Adb $Adb
    if ($dev.State -eq "device") { return $dev.Serial }
    return $null
}

function Test-PhonePortListening([string]$Adb, [string]$Serial, [int]$Port) {
    $hexPort = ("{0:X4}" -f $Port)
    $out = Invoke-Adb -Adb $Adb -Arguments @("-s", $Serial, "shell", "grep -E ':${hexPort} .* 0A ' /proc/net/tcp /proc/net/tcp6 2>/dev/null")
    return [bool]($out -and ($out | Out-String).Trim().Length -gt 0)
}

function Ensure-AdbForward([string]$Adb, [string]$Serial, [int]$Local, [int]$Remote, [switch]$ForceRebuild) {
    $forwards = Invoke-Adb -Adb $Adb -Arguments @("forward", "--list")
    $exactPattern = "^" + [regex]::Escape($Serial) + "\s+tcp:" + $Local + "\s+tcp:" + $Remote + "\b"
    $hasExact = $false
    $hasLocalCollision = $false

    foreach ($line in $forwards) {
        if ($line -match $exactPattern) {
            $hasExact = $true
        } elseif ($line -match "\btcp:$Local\b") {
            $hasLocalCollision = $true
        }
    }

    if ($hasExact -and -not $ForceRebuild -and -not $hasLocalCollision) {
        return
    }
    if ($hasExact -or $hasLocalCollision -or $ForceRebuild) {
        Invoke-Adb -Adb $Adb -Arguments @("forward", "--remove", "tcp:$Local") | Out-Null
    }
    Invoke-Adb -Adb $Adb -Arguments @("-s", $Serial, "forward", "tcp:$Local", "tcp:$Remote") | Out-Null
}

function Remove-AdbForward([string]$Adb, [int]$Local) {
    $forwards = Invoke-Adb -Adb $Adb -Arguments @("forward", "--list")
    if ($forwards -and ($forwards -match "tcp:$Local\b")) {
        Invoke-Adb -Adb $Adb -Arguments @("forward", "--remove", "tcp:$Local") | Out-Null
    }
}

function Test-LocalProxyResponsive([int]$Port) {
    $client = $null
    try {
        $client = New-Object System.Net.Sockets.TcpClient
        $ar = $client.BeginConnect("127.0.0.1", $Port, $null, $null)
        if (-not $ar.AsyncWaitHandle.WaitOne(1000, $false)) {
            return $false
        }
        $client.EndConnect($ar)
        $stream = $client.GetStream()
        $stream.ReadTimeout = 1500
        $stream.WriteTimeout = 1500

        $greeting = [byte[]](0x05, 0x01, 0x00)
        $stream.Write($greeting, 0, $greeting.Length)
        $buf = New-Object byte[] 2
        $read = $stream.Read($buf, 0, 2)
        return ($read -eq 2 -and $buf[0] -eq 0x05)
    } catch {
        return $false
    } finally {
        if ($client) {
            try { $client.Close() } catch {}
        }
    }
}

function Get-FlClashProfileId {
    if (-not (Test-Path -LiteralPath $FlClashSharedPrefs)) { return $null }
    try {
        $sp = Get-Content -LiteralPath $FlClashSharedPrefs -Raw -Encoding UTF8 | ConvertFrom-Json
        $fc = $sp."flutter.config" | ConvertFrom-Json
        return [string]$fc.currentProfileId
    } catch {
        return $null
    }
}

function Get-FlClashState {
    $procs = @(Get-Process -Name "FlClash", "FlClashCore" -ErrorAction SilentlyContinue)
    $exePath = Resolve-FlClashExe
    $tun = Get-NetAdapter -Name "FlClash*" -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq "Up" }
    $port7890 = Get-NetTCPConnection -LocalAddress "127.0.0.1" -LocalPort 7890 -State Listen -ErrorAction SilentlyContinue
    $inet = Get-ItemProperty -LiteralPath $RegPath -ErrorAction SilentlyContinue
    $sys7890 = ($inet.ProxyEnable -eq 1 -and $inet.ProxyServer -eq "127.0.0.1:7890")
    $profId = Get-FlClashProfileId

    return [pscustomobject]@{
        Running   = ($procs.Count -gt 0)
        Active    = [bool]($tun -or $port7890 -or $sys7890)
        HasTun    = [bool]$tun
        Port7890  = [bool]$port7890
        Sys7890   = [bool]$sys7890
        ExePath   = $exePath
        ProfileId = $profId
    }
}

function Stop-FlClashCleanly {
    $ui = Get-Process -Name "FlClash" -ErrorAction SilentlyContinue
    foreach ($p in $ui) {
        try {
            if ($p.MainWindowHandle -ne [IntPtr]::Zero) {
                $p.CloseMainWindow() | Out-Null
            }
        } catch {}
    }

    $deadline = (Get-Date).AddSeconds(3)
    while ((Get-Date) -lt $deadline) {
        $s = Get-FlClashState
        if (-not $s.Running -or -not $s.Active) { break }
        Start-Sleep -Milliseconds 300
    }

    foreach ($name in @("FlClash", "FlClashCore")) {
        $rem = Get-Process -Name $name -ErrorAction SilentlyContinue
        if ($rem) {
            $rem | Stop-Process -Force -ErrorAction SilentlyContinue
        }
    }

    $deadline2 = (Get-Date).AddSeconds(4)
    while ((Get-Date) -lt $deadline2) {
        $s = Get-FlClashState
        if (-not $s.Running -and -not $s.Active) { break }
        Start-Sleep -Milliseconds 250
    }
    Start-Sleep -Milliseconds 300
}

function Suspend-FlClashForUsb {
    if ($KeepFlClash) { return }
    $state = Get-FlClashState
    if (-not $state.Running -and -not $state.Active) {
        return
    }
    if ($state.ExePath) { $script:FlClashExePath = $state.ExePath }
    if ($state.Active) { $script:SuspendedFlClash = $true }
    Write-Log "[$(Get-Date -Format 'HH:mm:ss')] Stopping FlClash (TUN=$($state.HasTun), Port7890=$($state.Port7890), Profile=$($state.ProfileId))..."
    Stop-FlClashCleanly
}

function Resolve-ConfigFixScript {
    $candidates = @(
        (Join-Path $PSScriptRoot "修复FlClash配置.ps1"),
        (Join-Path $PSScriptRoot "网络\修复FlClash配置.ps1")
    )
    foreach ($p in $candidates) {
        if (Test-Path -LiteralPath $p) { return $p }
    }
    return $null
}

function Invoke-FlClashConfigFix([string]$TargetProfile = "Keep") {
    $fixScript = Resolve-ConfigFixScript
    if ($fixScript) {
        try {
            & $fixScript -TargetProfile $TargetProfile -UsbPort $LocalPort -Quiet | Out-Null
        } catch {
            Write-Log "[$(Get-Date -Format 'HH:mm:ss')] Warning: FlClash config patch failed: $($_.Exception.Message)"
        }
    }
}

function Enable-UsbTunViaFlClash([int]$Port) {
    if ($DisableTun) { return $false }
    $exe = Resolve-FlClashExe
    if (-not $exe) { return $false }

    $state = Get-FlClashState
    if ($state.Running -and $state.HasTun -and $state.ProfileId -eq $UsbTunProfileId) {
        $script:UsingUsbTun = $true
        return $true
    }

    if ($state.Active) {
        $script:SuspendedFlClash = $true
    }
    if ($state.Running -or $state.Active) {
        Stop-FlClashCleanly
    }

    Invoke-FlClashConfigFix -TargetProfile "UsbTun"
    Clear-ResidualUsbProxy -Port $Port | Out-Null
    Start-Process -FilePath $exe -WorkingDirectory (Split-Path -Parent $exe) | Out-Null

    $deadline = (Get-Date).AddSeconds(12)
    while ((Get-Date) -lt $deadline) {
        $s = Get-FlClashState
        if ($s.HasTun -and $s.Port7890) {
            $script:UsingUsbTun = $true
            return $true
        }
        Start-Sleep -Milliseconds 400
    }

    Write-Log "[$(Get-Date -Format 'HH:mm:ss')] FlClash USB-TUN did not become ready within 12s; falling back to WinInet :$Port."
    Stop-FlClashCleanly
    $script:UsingUsbTun = $false
    return $false
}

function Resume-FlClashIfNeeded([bool]$ForceLaunch = $false, [bool]$BackupWanted = $false) {
    if ($NoRelaunchFlClash -and -not $ForceLaunch) { return }
    if (-not ($ForceLaunch -or $BackupWanted -or $script:SuspendedFlClash -or $script:UsingUsbTun)) { return }
    $exe = Resolve-FlClashExe
    if (-not $exe) { return }

    $state = Get-FlClashState
    if ($state.Running -and $state.ProfileId -eq $UsbTunProfileId) {
        Stop-FlClashCleanly
        $state = Get-FlClashState
    }

    if (-not $state.Running) {
        Invoke-FlClashConfigFix -TargetProfile "Base"
        Start-Process -FilePath $exe -WorkingDirectory (Split-Path -Parent $exe) | Out-Null
        Write-Log "[$(Get-Date -Format 'HH:mm:ss')] Relaunched FlClash (base profile) for WLAN/normal mode."
    }
    $script:SuspendedFlClash = $false
    $script:UsingUsbTun = $false
}

function Mark-BackupFlClashActive {
    if (-not (Test-Path -LiteralPath $BackupPath)) { return }
    try {
        $backup = Get-Content -LiteralPath $BackupPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $backup.FlClashWasActive = $true
        $backup.FlClashExePath = $script:FlClashExePath
        $backup | ConvertTo-Json | Set-Content -LiteralPath $BackupPath -Encoding UTF8
    } catch {}
}

function Save-BackupIfNeeded([int]$Port) {
    if (Test-Path -LiteralPath $BackupPath) { return }
    $inet = Get-ItemProperty -LiteralPath $RegPath
    $curServer = if ($null -ne $inet.ProxyServer) { [string]$inet.ProxyServer } else { $null }
    $curEnable = if ($null -ne $inet.ProxyEnable) { [int]$inet.ProxyEnable } else { 0 }
    $httpProxy = [Environment]::GetEnvironmentVariable("HTTP_PROXY", "User")
    $httpsProxy = [Environment]::GetEnvironmentVariable("HTTPS_PROXY", "User")
    $allProxy = [Environment]::GetEnvironmentVariable("ALL_PROXY", "User")

    if ($curServer -eq "127.0.0.1:$Port") {
        $curEnable = 0
        $curServer = $null
    }
    if ($httpProxy -eq "http://127.0.0.1:$Port") { $httpProxy = $null }
    if ($httpsProxy -eq "http://127.0.0.1:$Port") { $httpsProxy = $null }
    if ($allProxy -eq "socks5h://127.0.0.1:$Port") { $allProxy = $null }

    $backup = [ordered]@{
        ProxyEnable      = $curEnable
        ProxyServer      = $curServer
        AutoConfigURL    = if ($null -ne $inet.AutoConfigURL) { [string]$inet.AutoConfigURL } else { $null }
        HTTP_PROXY       = $httpProxy
        HTTPS_PROXY      = $httpsProxy
        ALL_PROXY        = $allProxy
        FlClashWasActive = [bool]$script:SuspendedFlClash
        FlClashExePath   = $script:FlClashExePath
    }
    $backup | ConvertTo-Json | Set-Content -LiteralPath $BackupPath -Encoding UTF8
}

function Set-UserEnvProxy([string]$HttpVal, [string]$AllVal) {
    if ($SkipEnvVars) { return }
    [Environment]::SetEnvironmentVariable("HTTP_PROXY", $HttpVal, "User")
    [Environment]::SetEnvironmentVariable("HTTPS_PROXY", $HttpVal, "User")
    [Environment]::SetEnvironmentVariable("ALL_PROXY", $AllVal, "User")
    [WinInetHelper]::BroadcastEnvChange()
}

function Enable-UsbProxy([int]$Port) {
    Suspend-FlClashForUsb
    Save-BackupIfNeeded -Port $Port
    Set-ItemProperty -LiteralPath $RegPath -Name "ProxyEnable" -Value 1 -Type DWord
    Set-ItemProperty -LiteralPath $RegPath -Name "ProxyServer" -Value "127.0.0.1:$Port" -Type String
    if ((Get-ItemProperty -LiteralPath $RegPath).AutoConfigURL) {
        Remove-ItemProperty -LiteralPath $RegPath -Name "AutoConfigURL" -ErrorAction SilentlyContinue
    }
    [WinInetHelper]::RefreshProxy()
    Set-UserEnvProxy -HttpVal "http://127.0.0.1:$Port" -AllVal "socks5h://127.0.0.1:$Port"
}

function Clear-ResidualUsbProxy([int]$Port) {
    $changed = $false
    $inet = Get-ItemProperty -LiteralPath $RegPath
    if ($inet.ProxyServer -eq "127.0.0.1:$Port") {
        Set-ItemProperty -LiteralPath $RegPath -Name "ProxyEnable" -Value 0 -Type DWord
        Remove-ItemProperty -LiteralPath $RegPath -Name "ProxyServer" -ErrorAction SilentlyContinue
        [WinInetHelper]::RefreshProxy()
        $changed = $true
    }
    if (-not $SkipEnvVars) {
        foreach ($name in @("HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY")) {
            $val = [Environment]::GetEnvironmentVariable($name, "User")
            if ($val -and ($val -match [regex]::Escape("127.0.0.1:$Port"))) {
                [Environment]::SetEnvironmentVariable($name, $null, "User")
                $changed = $true
            }
        }
        if ($changed) { [WinInetHelper]::BroadcastEnvChange() }
    }
    return $changed
}

function Restore-OriginalProxy([switch]$NoRelaunch) {
    $flClashWanted = $false
    if (Test-Path -LiteralPath $BackupPath) {
        $backup = Get-Content -LiteralPath $BackupPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($backup.PSObject.Properties["FlClashExePath"] -and $backup.FlClashExePath) {
            $script:FlClashExePath = [string]$backup.FlClashExePath
        }
        if ($backup.PSObject.Properties["FlClashWasActive"]) {
            $flClashWanted = [bool]$backup.FlClashWasActive
        }

        $restoredServer = $backup.ProxyServer
        $restoredEnable = [int]$backup.ProxyEnable
        if ($restoredServer -eq "127.0.0.1:$LocalPort") {
            $restoredServer = $null
            $restoredEnable = 0
        }

        Set-ItemProperty -LiteralPath $RegPath -Name "ProxyEnable" -Value $restoredEnable -Type DWord
        if ($null -ne $restoredServer -and $restoredServer -ne "") {
            Set-ItemProperty -LiteralPath $RegPath -Name "ProxyServer" -Value ([string]$restoredServer) -Type String
        } else {
            Remove-ItemProperty -LiteralPath $RegPath -Name "ProxyServer" -ErrorAction SilentlyContinue
        }
        if ($null -ne $backup.AutoConfigURL -and $backup.AutoConfigURL -ne "") {
            Set-ItemProperty -LiteralPath $RegPath -Name "AutoConfigURL" -Value ([string]$backup.AutoConfigURL) -Type String
        }
        [WinInetHelper]::RefreshProxy()

        if (-not $SkipEnvVars) {
            $h = if ($backup.HTTP_PROXY -eq "http://127.0.0.1:$LocalPort") { $null } else { $backup.HTTP_PROXY }
            $hs = if ($backup.HTTPS_PROXY -eq "http://127.0.0.1:$LocalPort") { $null } else { $backup.HTTPS_PROXY }
            $a = if ($backup.ALL_PROXY -eq "socks5h://127.0.0.1:$LocalPort") { $null } else { $backup.ALL_PROXY }
            [Environment]::SetEnvironmentVariable("HTTP_PROXY", $h, "User")
            [Environment]::SetEnvironmentVariable("HTTPS_PROXY", $hs, "User")
            [Environment]::SetEnvironmentVariable("ALL_PROXY", $a, "User")
            [WinInetHelper]::BroadcastEnvChange()
        }

        Remove-Item -LiteralPath $BackupPath -Force -ErrorAction SilentlyContinue
        if (-not $NoRelaunch) {
            Resume-FlClashIfNeeded -BackupWanted $flClashWanted
        }
        return $true
    }
    return (Clear-ResidualUsbProxy -Port $LocalPort)
}

function Show-ProxyStatus([string]$Adb) {
    $dev = Get-AdbDeviceState -Adb $Adb
    $serial = if ($dev.State -eq "device") { $dev.Serial } else { $null }
    $deviceLabel = switch ($dev.State) {
        "device" { "$($dev.Serial) (authorized)" }
        "unauthorized" { "$($dev.Serial) (UNAUTHORIZED - check 'Allow USB debugging' on phone)" }
        "none" { "none" }
        default { "$($dev.Serial) ($($dev.State))" }
    }
    $phoneListening = if ($serial) { Test-PhonePortListening -Adb $Adb -Serial $serial -Port $PhonePort } else { $false }
    $forwards = ((Invoke-Adb -Adb $Adb -Arguments @("forward", "--list")) | Where-Object { $_ -ne "" }) -join "; "
    $probeOk = Test-LocalProxyResponsive -Port $LocalPort
    $inet = Get-ItemProperty -LiteralPath $RegPath
    $fc = Get-FlClashState
    $usbAdapter = Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object {
        $_.InterfaceDescription -match "RNDIS|Android|NCM" -or $_.Name -eq "以太网 2"
    } | Select-Object -First 1
    $usbNic = if ($usbAdapter) {
        Get-NetIPInterface -InterfaceIndex $usbAdapter.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue
    } else { $null }

    Write-Host "=== USB Proxy Status ==="
    Write-Host "ADB Path       : $Adb"
    Write-Host "Android Device : $deviceLabel"
    Write-Host "Phone Port ${PhonePort}: $(if ($phoneListening) { 'LISTENING' } else { 'not_listening' })"
    Write-Host "ADB Forward    : $(if ($forwards) { $forwards } else { 'none' })"
    Write-Host "Local :${LocalPort}  : $(if ($probeOk) { 'SOCKS5_OK' } else { 'not_ready' })"
    Write-Host "WinInet Proxy  : Enable=$($inet.ProxyEnable), Server=$($inet.ProxyServer)"
    Write-Host "User Env Proxy : HTTP=$([Environment]::GetEnvironmentVariable('HTTP_PROXY','User')), HTTPS=$([Environment]::GetEnvironmentVariable('HTTPS_PROXY','User')), ALL=$([Environment]::GetEnvironmentVariable('ALL_PROXY','User'))"
    Write-Host "FlClash State  : Running=$($fc.Running), Active=$($fc.Active), TUN=$($fc.HasTun), Port7890=$($fc.Port7890), Profile=$($fc.ProfileId)"
    if ($usbNic) {
        Write-Host "USB NIC ($($usbNic.InterfaceAlias)): State=$($usbNic.ConnectionState), Metric=$($usbNic.InterfaceMetric)"
    }
    Write-Host "Backup File    : $(Test-Path -LiteralPath $BackupPath)"
}

$adb = Resolve-AdbPath
Invoke-Adb -Adb $adb -Arguments @("start-server") -TimeoutMs 8000 | Out-Null

if ($Mode -eq "Status") {
    Show-ProxyStatus -Adb $adb
    exit 0
}

Write-Host "[USB-Proxy] Using adb: $adb"

if ($Mode -eq "Restore") {
    Remove-AdbForward -Adb $adb -Local $LocalPort
    if (Restore-OriginalProxy) {
        Write-Host "[USB-Proxy] Restored original PC proxy settings."
    } else {
        Write-Host "[USB-Proxy] Removed forward tcp:$LocalPort (nothing to restore)."
    }
    exit 0
}

if ($Mode -eq "SwitchToFlClash") {
    $task = Get-ScheduledTask -TaskName $WatcherTaskName -ErrorAction SilentlyContinue
    if ($task -and $task.State -eq "Running") {
        Stop-ScheduledTask -TaskName $WatcherTaskName -ErrorAction SilentlyContinue
        Start-Sleep -Milliseconds 500
        Write-Host "[USB-Proxy] Stopped background watcher task '$WatcherTaskName' so standalone FlClash stays active."
    }
    Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -like '*usb-proxy-auto.ps1*' -and $_.CommandLine -like '*-Mode Watch*' } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    Remove-AdbForward -Adb $adb -Local $LocalPort
    Restore-OriginalProxy -NoRelaunch | Out-Null
    Clear-ResidualUsbProxy -Port $LocalPort | Out-Null
    Resume-FlClashIfNeeded -ForceLaunch $true
    Write-Host "[USB-Proxy] Switched back to standalone FlClash mode."
    exit 0
}

if ($Mode -eq "Once") {
    $serial = Get-AuthorizedDevice -Adb $adb
    if (-not $serial) { throw "No authorized Android device found via adb." }
    if (-not (Test-PhonePortListening -Adb $adb -Serial $serial -Port $PhonePort)) {
        throw "Phone proxy port $PhonePort is not listening. Please enable Clash/FlClash on the phone."
    }
    Ensure-AdbForward -Adb $adb -Serial $serial -Local $LocalPort -Remote $PhonePort
    if (-not (Test-LocalProxyResponsive -Port $LocalPort)) {
        Ensure-AdbForward -Adb $adb -Serial $serial -Local $LocalPort -Remote $PhonePort -ForceRebuild
        if (-not (Test-LocalProxyResponsive -Port $LocalPort)) {
            throw "Forwarded port 127.0.0.1:$LocalPort is not responding end-to-end."
        }
    }
    if (-not (Enable-UsbTunViaFlClash -Port $LocalPort)) {
        Enable-UsbProxy -Port $LocalPort
    }
    Write-Host "[USB-Proxy] Active: $serial -> 127.0.0.1:$LocalPort (phone:$PhonePort)."
    exit 0
}

# Watch mode: single-instance mutex guard
$createdNew = $false
$mutex = $null
try {
    $mutex = New-Object System.Threading.Mutex($true, "Local\CodexUsbProxyWatcher", [ref]$createdNew)
} catch {
    $createdNew = $true
}
if (-not $createdNew) {
    Write-Host "[USB-Proxy] Another USB Proxy Watch instance is already running. Exiting duplicate instance."
    exit 0
}

if (Test-Path -LiteralPath $BackupPath) {
    Restore-OriginalProxy -NoRelaunch | Out-Null
    Write-Log "[USB-Proxy] Recovered leftover backup from previous session."
}
if (Clear-ResidualUsbProxy -Port $LocalPort) {
    Write-Log "[USB-Proxy] Cleared stale 127.0.0.1:$LocalPort proxy settings from previous session."
}

[WinInetHelper]::InstallCloseHandler($BackupPath, $adb, $LocalPort, [bool]$SkipEnvVars)
Write-Log "[USB-Proxy] Auto-watch started (127.0.0.1:$LocalPort -> phone:$PhonePort). Press Ctrl+C or close window to restore."
$active = $false
$lastState = ""
$failStreak = 0

# Keep normal FlClash untouched while waiting; only switch to USB-TUN once an authorized phone proxy is ready.

try {
    while ($true) {
        $dev = Get-AdbDeviceState -Adb $adb
        $serial = if ($dev.State -eq "device") { $dev.Serial } else { $null }
        $ready = $false
        $stateMsg = ""

        if (-not $serial) {
            $stateMsg = if ($dev.State -ne "none") { "waiting_adb_$($dev.State):$($dev.Serial)" } else { "waiting_device" }
        } elseif ($active -and (Test-LocalProxyResponsive -Port $LocalPort)) {
            $ready = $true
            $stateMsg = "active:$serial"
        } elseif (-not (Test-PhonePortListening -Adb $adb -Serial $serial -Port $PhonePort)) {
            $stateMsg = "waiting_phone_proxy:$PhonePort"
        } else {
            Ensure-AdbForward -Adb $adb -Serial $serial -Local $LocalPort -Remote $PhonePort
            if (Test-LocalProxyResponsive -Port $LocalPort) {
                $ready = $true
                $stateMsg = "active:$serial"
            } else {
                Ensure-AdbForward -Adb $adb -Serial $serial -Local $LocalPort -Remote $PhonePort -ForceRebuild
                Start-Sleep -Milliseconds 300
                if (Test-LocalProxyResponsive -Port $LocalPort) {
                    $ready = $true
                    $stateMsg = "active:$serial(rebuilt)"
                } else {
                    $stateMsg = "waiting_forward_ready"
                }
            }
        }

        if ($ready) {
            $failStreak = 0
            if (-not $active) {
                if (Enable-UsbTunViaFlClash -Port $LocalPort) {
                    $active = $true
                    Write-Log "[$(Get-Date -Format 'HH:mm:ss')] CONNECTED ($serial) -> ADB forward active (127.0.0.1:$LocalPort), Auto-Exit using Phone-USB."
                } else {
                    Enable-UsbProxy -Port $LocalPort
                    $active = $true
                    Write-Log "[$(Get-Date -Format 'HH:mm:ss')] CONNECTED ($serial) -> System proxy & env switched to 127.0.0.1:$LocalPort"
                }
            } elseif ($script:UsingUsbTun) {
                $fcState = Get-FlClashState
                if (-not $fcState.HasTun -or $fcState.ProfileId -ne $UsbTunProfileId) {
                    if (-not (Enable-UsbTunViaFlClash -Port $LocalPort)) {
                        Enable-UsbProxy -Port $LocalPort
                    }
                }
            } else {
                $fcState = Get-FlClashState
                if (-not $KeepFlClash -and $fcState.Active) {
                    Suspend-FlClashForUsb
                    Mark-BackupFlClashActive
                }
                $inet = Get-ItemProperty -LiteralPath $RegPath -ErrorAction SilentlyContinue
                if ($inet.ProxyEnable -ne 1 -or $inet.ProxyServer -ne "127.0.0.1:$LocalPort") {
                    Set-ItemProperty -LiteralPath $RegPath -Name "ProxyEnable" -Value 1 -Type DWord
                    Set-ItemProperty -LiteralPath $RegPath -Name "ProxyServer" -Value "127.0.0.1:$LocalPort" -Type String
                    [WinInetHelper]::RefreshProxy()
                    Write-Log "[$(Get-Date -Format 'HH:mm:ss')] Re-asserted USB proxy 127.0.0.1:$LocalPort after external proxy change."
                }
            }
        } elseif ($active) {
            $failStreak++
            $disconnectThreshold = if (-not $serial) { 1 } else { 3 }
            if ($failStreak -ge $disconnectThreshold) {
                Remove-AdbForward -Adb $adb -Local $LocalPort
                if ($script:UsingUsbTun) {
                    Clear-ResidualUsbProxy -Port $LocalPort | Out-Null
                    Resume-FlClashIfNeeded -ForceLaunch $true
                    $active = $false
                    $failStreak = 0
                    Write-Log "[$(Get-Date -Format 'HH:mm:ss')] USB_OFF ($stateMsg) -> Removed ADB forward; restored normal FlClash (Base profile)."
                } else {
                    Restore-OriginalProxy | Out-Null
                    $active = $false
                    $failStreak = 0
                    Write-Log "[$(Get-Date -Format 'HH:mm:ss')] DISCONNECTED ($stateMsg) -> Restored original PC / FlClash mode."
                }
            }
        } else {
            if ($stateMsg -ne $lastState) {
                Write-Log "[$(Get-Date -Format 'HH:mm:ss')] Status: $stateMsg"
            }
        }

        $lastState = $stateMsg
        Start-Sleep -Seconds $PollSeconds
    }
} finally {
    Remove-AdbForward -Adb $adb -Local $LocalPort
    $wasUsbTun = $script:UsingUsbTun
    if (Restore-OriginalProxy) {
        Write-Log "[USB-Proxy] Exiting: restored original PC proxy settings."
    }
    if ($wasUsbTun) {
        Resume-FlClashIfNeeded -ForceLaunch $true
    }
    if ($mutex) {
        try { $mutex.ReleaseMutex() } catch {}
        try { $mutex.Dispose() } catch {}
    }
}
