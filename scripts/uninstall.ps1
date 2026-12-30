#Requires -Version 5.1
<#
.SYNOPSIS
  Clean uninstaller for xray-bbr-nano.
  Unregisters 'bbr-xray' WSL2 distro, removes Scheduled Task, /32 route, portproxy, and restores original .wslconfig.
#>
param(
    [string]$InstallDir = "",
    [switch]$PauseOnExit
)

$ErrorActionPreference = "Continue"
if (-not $InstallDir) {
    $InstallDir = if ($PSCommandPath) { Split-Path -Parent $PSCommandPath } else { "C:\xray-bbr-nano" }
}

$id = [Security.Principal.WindowsIdentity]::GetCurrent()
$pr = New-Object Security.Principal.WindowsPrincipal($id)
if (-not $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    if ($PSCommandPath -and (Test-Path $PSCommandPath)) {
        Start-Process powershell.exe -Verb RunAs -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "`"$PSCommandPath`"", "-InstallDir", "`"$InstallDir`"", "-PauseOnExit")
        exit 0
    } else {
        Write-Host "[ERROR] Please run uninstall.ps1 from an Administrator PowerShell window!" -ForegroundColor Red
        exit 1
    }
}

Write-Host "`n=== Uninstalling xray-bbr-nano ===" -ForegroundColor Yellow

# 1. Remove Scheduled Task
Unregister-ScheduledTask -TaskName "Xray-BBR-Nano" -Confirm:$false -ErrorAction SilentlyContinue
Write-Host "  Removed Scheduled Task 'Xray-BBR-Nano'" -ForegroundColor Gray

# 1.5. Remove persistent /32 VPS bypass routes (primary + backups) and portproxy rules if present
$cfgFile = Join-Path $InstallDir "xray-nano.json"
if (Test-Path $cfgFile) {
    try {
        $cfg = Get-Content $cfgFile -Raw | ConvertFrom-Json
        $allIPs = @()
        if ($cfg.remoteIP) { $allIPs += $cfg.remoteIP }
        if ($cfg.PSObject.Properties.Name -contains "backups" -and $cfg.backups) {
            foreach ($b in $cfg.backups) { if ($b.remoteIP -and ($allIPs -notcontains $b.remoteIP)) { $allIPs += $b.remoteIP } }
        }
        foreach ($tip in $allIPs) {
            & route.exe delete $tip 2>$null | Out-Null
            Write-Host "  Removed persistent /32 route for $tip" -ForegroundColor Gray
        }
        $ports = @()
        $port = [int](($cfg.localListen -split ':')[-1])
        if ($port -gt 0) { $ports += $port }
        $webPort = 10811
        if ($cfg.PSObject.Properties.Name -contains "webListen" -and $cfg.webListen -notin @("off", "none", "")) {
            $wp = ($cfg.webListen -split ':')[-1]
            if ($wp -match '^\d+$') { $webPort = [int]$wp }
        }
        if ($webPort -gt 0 -and ($ports -notcontains $webPort)) { $ports += $webPort }
        foreach ($pt in $ports) {
            & netsh.exe interface portproxy delete v4tov4 listenaddress=127.0.0.1 listenport=$pt 2>$null | Out-Null
            Write-Host "  Removed portproxy rule for 127.0.0.1:$pt" -ForegroundColor Gray
        }
    } catch {}
}

# 2. Terminate & unregister WSL2 distro
& wsl.exe --terminate bbr-xray 2>$null
& wsl.exe --unregister bbr-xray 2>$null
& wsl.exe --shutdown 2>$null
Write-Host "  Unregistered WSL2 distro 'bbr-xray'" -ForegroundColor Gray

# 3. Restore original pre-nano .wslconfig backup if present (never restore a nano backup!)
$wslCfg = Join-Path $env:USERPROFILE ".wslconfig"
$origBak = "$wslCfg.bak.orig"
$restored = $false
if (Test-Path $origBak) {
    Copy-Item $origBak $wslCfg -Force
    Write-Host "  Restored original .wslconfig from .wslconfig.bak.orig" -ForegroundColor Green
    $restored = $true
} else {
    $baks = @(Get-ChildItem -Path $env:USERPROFILE -Filter ".wslconfig.bak.*" -ErrorAction SilentlyContinue | Sort-Object LastWriteTime)
    foreach ($b in $baks) {
        $bt = Get-Content $b.FullName -Raw -ErrorAction SilentlyContinue
        if ($bt -and $bt -notmatch 'bzImage-nano') {
            Copy-Item $b.FullName $wslCfg -Force
            Write-Host "  Restored .wslconfig from $($b.Name)" -ForegroundColor Green
            $restored = $true
            break
        }
    }
}
if (-not $restored -and (Test-Path $wslCfg)) {
    $txt = Get-Content $wslCfg -Raw -ErrorAction SilentlyContinue
    if ($txt -match 'bzImage-nano') {
        Remove-Item $wslCfg -Force
        Write-Host "  Removed nano .wslconfig" -ForegroundColor Gray
    }
}

Write-Host "`n  You may now delete folder: $InstallDir" -ForegroundColor Cyan
Write-Host "  Uninstall complete." -ForegroundColor Green
if ($PauseOnExit) { Read-Host "`nPress Enter to close" | Out-Null }
