#Requires -Version 5.1
<#
.SYNOPSIS
  Clean uninstaller for xray-bbr-nano.
  Unregisters 'bbr-xray' WSL2 distro, removes Scheduled Task, and restores backed-up .wslconfig.
#>
param(
    [string]$InstallDir = ""
)

$ErrorActionPreference = "Continue"
if (-not $InstallDir) {
    $InstallDir = if ($PSCommandPath) { Split-Path -Parent $PSCommandPath } else { "C:\xray-bbr-nano" }
}

Write-Host "`n=== Uninstalling xray-bbr-nano ===" -ForegroundColor Yellow

# 1. Remove Scheduled Task
Unregister-ScheduledTask -TaskName "Xray-BBR-Nano" -Confirm:$false -ErrorAction SilentlyContinue
Write-Host "  Removed Scheduled Task 'Xray-BBR-Nano'" -ForegroundColor Gray

# 1.5. Remove persistent /32 VPS bypass route and portproxy rule if present
$cfgFile = Join-Path $InstallDir "xray-nano.json"
if (Test-Path $cfgFile) {
    try {
        $cfg = Get-Content $cfgFile -Raw | ConvertFrom-Json
        if ($cfg.remoteIP) {
            & route.exe delete $cfg.remoteIP 2>$null | Out-Null
            Write-Host "  Removed persistent /32 route for $($cfg.remoteIP)" -ForegroundColor Gray
        }
        $port = [int](($cfg.localListen -split ':')[-1])
        if ($port -gt 0) {
            & netsh.exe interface portproxy delete v4tov4 listenaddress=127.0.0.1 listenport=$port 2>$null | Out-Null
        }
    } catch {}
}

# 2. Terminate & unregister WSL2 distro
& wsl.exe --terminate bbr-xray 2>$null
& wsl.exe --unregister bbr-xray 2>$null
& wsl.exe --shutdown 2>$null
Write-Host "  Unregistered WSL2 distro 'bbr-xray'" -ForegroundColor Gray

# 3. Restore most recent .wslconfig backup if present
$wslCfg = Join-Path $env:USERPROFILE ".wslconfig"
$baks = Get-ChildItem -Path $env:USERPROFILE -Filter ".wslconfig.bak.*" -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending
if ($baks -and $baks.Count -gt 0) {
    Copy-Item $baks[0].FullName $wslCfg -Force
    Write-Host "  Restored .wslconfig from $($baks[0].Name)" -ForegroundColor Green
} elseif (Test-Path $wslCfg) {
    $txt = Get-Content $wslCfg -Raw
    if ($txt -match 'bzImage-nano') {
        Remove-Item $wslCfg -Force
        Write-Host "  Removed nano .wslconfig" -ForegroundColor Gray
    }
}

Write-Host "`n  You may now delete folder: $InstallDir" -ForegroundColor Cyan
Write-Host "  Uninstall complete." -ForegroundColor Green
