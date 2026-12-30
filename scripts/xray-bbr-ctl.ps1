#Requires -Version 5.1
<#
.SYNOPSIS
  xray-bbr-nano QoL Control, Benchmark, Auto-Update & Multi-VPS Backup Utility
.EXAMPLE
  .\xray-bbr-ctl.ps1 status
  .\xray-bbr-ctl.ps1 ui
  .\xray-bbr-ctl.ps1 bench
  .\xray-bbr-ctl.ps1 update
  .\xray-bbr-ctl.ps1 add-backup "vless://..."
  .\xray-bbr-ctl.ps1 import-link "vless://..."
  .\xray-bbr-ctl.ps1 doctor
#>
param(
    [ValidateSet("", "menu", "status", "ui", "bench", "update", "add-backup", "remove-backup", "backups", "import-link", "doctor", "restart", "start", "stop", "key")]
    [string]$Command = "",
    [string]$Arg = "",
    [string]$InstallDir = "",
    [string]$Repo = "elaboratecl/xray-bbr-nano"
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

if (-not $InstallDir) {
    $InstallDir = if ($PSCommandPath) { Split-Path -Parent $PSCommandPath } else { "C:\xray-bbr-nano" }
}
$CfgFile   = Join-Path $InstallDir "xray-nano.json"
$BoostFile = Join-Path $InstallDir "boost-prio.ps1"
$TaskName  = "Xray-BBR-Nano"
$script:VpnBadPattern = 'xray_tun|sing|wintun|wireguard|tap-|tun\b|clash|mihomo|vethernet|hyper-v|radmin|hamachi|tailscale|zerotier|vmware|virtualbox|loopback|cloudflare|warp|amnezia|openvpn|nekobox|happ|hiddify|proton|nordlynx|adguard|kaspersky|outline|v2ray|flclash|vpn'

function Test-IsAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $p = New-Object Security.Principal.WindowsPrincipal($id)
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Require-Admin {
    param([string]$ActionName)
    if (-not (Test-IsAdmin)) {
        throw "'$ActionName' requires Administrator privileges. Open PowerShell (Admin) and re-run."
    }
}

function Write-Utf8NoBom {
    param([string]$Path, [string]$Text, [switch]$UnixLF)
    if ($UnixLF) { $Text = $Text -replace "`r`n", "`n" }
    [System.IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding($false)))
}

function Invoke-WslRaw {
    param([string]$Arguments)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = "wsl.exe"
    $psi.Arguments = $Arguments
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $proc = [System.Diagnostics.Process]::Start($psi)
    $out = $proc.StandardOutput.ReadToEnd()
    $err = $proc.StandardError.ReadToEnd()
    $proc.WaitForExit()
    return [PSCustomObject]@{ ExitCode = $proc.ExitCode; StdOut = ($out -replace "`0", ""); StdErr = ($err -replace "`0", "") }
}

function Push-FileToWsl {
    param([string]$LocalPath, [string]$RemotePath, [string]$Chmod = "0644", [switch]$UnixLF)
    $srcPath = $LocalPath
    $tmpFile = $null
    try {
        if ($UnixLF) {
            $bytes = [System.IO.File]::ReadAllBytes($LocalPath)
            if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
                $bytes = $bytes[3..($bytes.Length - 1)]
            }
            $text = [System.Text.Encoding]::UTF8.GetString($bytes) -replace "`r`n", "`n"
            $tmpFile = [System.IO.Path]::GetTempFileName()
            [System.IO.File]::WriteAllBytes($tmpFile, (New-Object System.Text.UTF8Encoding($false)).GetBytes($text))
            $srcPath = $tmpFile
        }
        $shCmd = "cat > $RemotePath.tmp && chmod $Chmod $RemotePath.tmp && mv -f $RemotePath.tmp $RemotePath"
        $out = & cmd.exe /c "wsl.exe -d bbr-xray -u root -- sh -c `"$shCmd`" < `"$srcPath`" 2>&1"
        if ($LASTEXITCODE -ne 0) { throw "Failed to push $RemotePath to WSL: $out" }
    } finally {
        if ($tmpFile -and (Test-Path $tmpFile)) { Remove-Item $tmpFile -Force -ErrorAction SilentlyContinue }
    }
}

function Invoke-WslSh {
    param([string]$Script)
    $tmpFile = [System.IO.Path]::GetTempFileName()
    try {
        $clean = ($Script -replace "`r`n", "`n") + "`n"
        [System.IO.File]::WriteAllBytes($tmpFile, (New-Object System.Text.UTF8Encoding($false)).GetBytes($clean))
        $out = & cmd.exe /c "wsl.exe -d bbr-xray -u root -- sh -s < `"$tmpFile`" 2>&1"
        return @($out)
    } finally {
        if (Test-Path $tmpFile) { Remove-Item $tmpFile -Force -ErrorAction SilentlyContinue }
    }
}

function Get-PhysicalDefaultRoute {
    $badPattern = $script:VpnBadPattern
    $adapters = @{}
    Get-NetAdapter -ErrorAction SilentlyContinue | ForEach-Object { $adapters[$_.ifIndex] = $_ }
    $candidates = @(Get-NetRoute -DestinationPrefix "0.0.0.0/0" -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object {
            if (-not $_.NextHop -or $_.NextHop -eq "0.0.0.0") { return $false }
            if ($_.InterfaceAlias -match $badPattern) { return $false }
            $ad = $adapters[$_.InterfaceIndex]
            if ($ad -and ($ad.Status -ne "Up" -or $ad.InterfaceDescription -match $badPattern -or $ad.Virtual -eq $true)) { return $false }
            return $true
        })
    $hw = @($candidates | Where-Object { $a = $adapters[$_.InterfaceIndex]; $a -and $a.HardwareInterface })
    $pool = if ($hw.Count -gt 0) { $hw } else { $candidates }
    return ($pool | Sort-Object RouteMetric, InterfaceMetric | Select-Object -First 1)
}

function Pin-VpsRoute {
    param([string]$IP)
    if (-not $IP -or -not [System.Net.IPAddress]::TryParse($IP, [ref]$null)) { return }
    $phys = Get-PhysicalDefaultRoute
    if ($phys) {
        & route.exe delete $IP 2>$null | Out-Null
        & route.exe -p add $IP mask 255.255.255.255 $phys.NextHop metric 1 if $phys.InterfaceIndex 2>$null | Out-Null
        Write-Host "  Pinned TUN-bypass route: $IP/32 -> $($phys.NextHop) ($($phys.InterfaceAlias))" -ForegroundColor Green
    }
}

function Get-WebPort {
    if (Test-Path $CfgFile) {
        try {
            $c = Get-Content $CfgFile -Raw | ConvertFrom-Json
            if ($c.webListen -and $c.webListen -notin @("off", "none")) {
                $p = ($c.webListen -split ':')[-1]
                if ($p -match '^\d+$') { return [int]$p }
            } elseif ($c.webListen -in @("off", "none")) {
                return 0
            }
        } catch {}
    }
    return 10811
}

function Get-NanoApiStatus {
    $wp = Get-WebPort
    if ($wp -le 0) { return $null }
    try {
        return Invoke-RestMethod -Uri "http://127.0.0.1:$wp/api/status" -TimeoutSec 2 -ErrorAction Stop
    } catch { return $null }
}

function Parse-VlessLink {
    param([string]$Raw)
    if ($Raw -eq "c" -or $Raw -eq "C") {
        $cb = (Get-Clipboard -Format Text -ErrorAction SilentlyContinue)
        if ($cb -is [array]) { $cb = ($cb -join "") }
        $Raw = if ($cb) { $cb.Trim() } else { "" }
    }
    $Raw = ($Raw -replace '[\r\n\u200B\u200C\u200D\uFEFF\u00A0]+', '').Trim().Trim('"', "'", '<', '>')
    if (-not $Raw.StartsWith("vless://", [System.StringComparison]::OrdinalIgnoreCase)) {
        if ($Raw -match '^[^:@/\s]+@[^/\s]+') { $Raw = "vless://" + $Raw }
        else { throw "Link must start with vless://" }
    }
    $remark = ""
    $hashIdx = $Raw.IndexOf('#')
    if ($hashIdx -ge 0) {
        $rawFrag = $Raw.Substring($hashIdx + 1)
        $Raw = $Raw.Substring(0, $hashIdx)
        if ($rawFrag) {
            try { $remark = [System.Uri]::UnescapeDataString($rawFrag).Trim() } catch { $remark = $rawFrag.Trim() }
        }
    }
    $uri = [System.Uri]$Raw
    $uid = ""
    if ($uri.UserInfo) {
        try { $uid = [System.Uri]::UnescapeDataString($uri.UserInfo) } catch { $uid = $uri.UserInfo }
    }
    $parsedGuid = [guid]::Empty
    if (-not $uid -or ($uid.Length -gt 30 -and (-not [guid]::TryParse($uid, [ref]$parsedGuid)))) {
        throw "Invalid VLESS ID '$uid' (expected 1-30 char custom string or standard 36-char UUID)."
    }
    $q = @{}
    foreach ($pair in ($uri.Query.TrimStart('?') -split '&')) {
        if ($pair -match '^([^=]+)=(.*)$') {
            $k = try { [System.Uri]::UnescapeDataString($matches[1]).ToLowerInvariant() } catch { $matches[1].ToLowerInvariant() }
            $v = try { [System.Uri]::UnescapeDataString($matches[2]) } catch { $matches[2] }
            $q[$k] = $v
        }
    }
    $sec = if ($q.ContainsKey("security")) { $q["security"].ToLowerInvariant() } else { "" }
    if ($sec -ne "reality") { throw "Only VLESS + REALITY links are supported (found security='$sec')." }
    $netType = if ($q.ContainsKey("type")) { $q["type"].ToLowerInvariant() } else { "tcp" }
    if ($netType -and $netType -notin @("tcp", "raw")) { throw "Only TCP/RAW transport is supported (found type='$netType')." }
    if (-not $q["sni"] -or -not $q["pbk"]) { throw "Incomplete vless:// link (missing sni or pbk)." }
    if ($q["pbk"] -notmatch '^[A-Za-z0-9_\-+/=]{40,46}$') {
        throw "Invalid REALITY public key (pbk) '$($q['pbk'])'."
    }
    $sid = if ($q.ContainsKey("sid")) { $q["sid"] } else { "" }
    if ($sid -and ($sid -notmatch '^[0-9a-fA-F]{1,16}$' -or ($sid.Length % 2 -ne 0))) {
        throw "Invalid REALITY shortId '$sid' (must be even-length hex up to 16 chars)."
    }
    $flow = if ($q.ContainsKey("flow") -and $q["flow"]) { $q["flow"] } else { "xtls-rprx-vision" }

    $hostAddr = $uri.Host
    $port = if ($uri.Port -gt 0) { $uri.Port } else { 443 }
    $ipObj = $null
    if ([System.Net.IPAddress]::TryParse($hostAddr, [ref]$ipObj)) {
        if ($ipObj.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) { throw "IPv6-only VPS is not supported." }
        $ip = $ipObj.IPAddressToString
    } else {
        $addrs = @([System.Net.Dns]::GetHostAddresses($hostAddr) | Where-Object { $_.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork })
        if ($addrs.Count -eq 0) { throw "Host '$hostAddr' has no IPv4 record." }
        $ip = $addrs[0].IPAddressToString
    }
    if (-not $remark) { $remark = $q["sni"] }
    return [PSCustomObject]@{
        Name        = $remark
        RemoteAddr  = "${ip}:${port}"
        RemoteIP    = $ip
        RemoteUUID  = $uid
        RemoteSNI   = $q["sni"]
        RemotePubK  = $q["pbk"]
        RemoteSID   = $sid
        RemoteSPX   = if ($q.ContainsKey("spx") -and $q["spx"]) { $q["spx"] } else { "/" }
        Fingerprint = if ($q.ContainsKey("fp") -and $q["fp"]) { $q["fp"] } else { "firefox" }
        Flow        = $flow
    }
}

function Show-Status {
    Write-Host "`n=== xray-bbr-nano STATUS ===" -ForegroundColor Cyan
    $vmmem = Get-Process vmmemWSL -ErrorAction SilentlyContinue
    if ($vmmem) {
        $ws = [math]::Round($vmmem.WorkingSet64 / 1MB, 1)
        $pr = [math]::Round($vmmem.PrivateMemorySize64 / 1MB, 1)
        Write-Host ("  vmmemWSL : RUNNING | RAM: {0} MB WS ({1} MB Private) | Priority: {2}" -f $ws, $pr, $vmmem.PriorityClass) -ForegroundColor Green
    } else {
        Write-Host "  vmmemWSL : STOPPED" -ForegroundColor Red
        return
    }
    $api = Get-NanoApiStatus
    if ($api) {
        $wp = Get-WebPort
        $modeTxt = if ($api.pinned) { "PINNED" } else { "AUTO-FAILOVER" }
        $paceTxt = if ($api.inCall -and $api.callBulkPaceMbps -gt 0) { "Call-Safe $($api.callBulkPaceMbps)M" } else { "Unlimited" }
        Write-Host ("  Dashboard: http://127.0.0.1:$wp | v{0} | Mode: {1} | Failovers: {2} | BulkPace: {3}" -f $api.version, $modeTxt, $api.failoverCount, $paceTxt) -ForegroundColor Cyan
        if ($api.voice.active) {
            Write-Host ("  VoiceLane: [{0}] {1} ms (var +/-{2} ms, min {3} ms) | ret={4} | sess={5} | {6}" -f $api.voice.health, $api.voice.srttMs, $api.voice.rttVarMs, $api.voice.minRTTMs, $api.voice.totalRetrans, $api.voice.sessions, $api.voice.serverName) -ForegroundColor Green
        } else {
            Write-Host "  VoiceLane: IDLE (ready for Discord Voice / Games)" -ForegroundColor DarkGray
        }
        if ($api.media.active) {
            Write-Host ("  MediaLane: [{0}] {1} ms (var +/-{2} ms) | rx={3} MB | sess={4}" -f $api.media.health, $api.media.srttMs, $api.media.rttVarMs, $api.media.bytesRecvMB, $api.media.sessions) -ForegroundColor Magenta
        }
        Write-Host ("  Servers  : {0} configured | Speed: RX {1} / TX {2} Mbps" -f $api.servers.Count, $api.rxMbps, $api.txMbps) -ForegroundColor White
        foreach ($s in $api.servers) {
            $mark = if ($s.active) { "*" } else { " " }
            $st = if ($s.active) { "ACTIVE" } elseif ($s.alive) { "STANDBY" } else { "DOWN" }
            $rttS = if ($s.probeRTTMs -gt 0) { "$($s.probeRTTMs) ms" } else { "--" }
            Write-Host ("    {0} [{1}] {2} ({3}) | {4} | {5}" -f $mark, $s.index, $s.name, $s.remoteAddr, $rttS, $st) -ForegroundColor $(if ($s.active) { "Green" } else { "Gray" })
        }
    }

    $remoteIP = ""
    if (Test-Path $CfgFile) {
        try { $remoteIP = (Get-Content $CfgFile -Raw | ConvertFrom-Json).remoteIP } catch {}
    }
    $dstFilter = if ($remoteIP) { "dst $remoteIP" } else { "" }
    $shScript = @'
echo "  Kernel   : $(uname -r)"
echo "  Process  : $(ps | grep xray-nano | grep -v grep | head -n 1)"
echo "  Link/MTU : $(ip link show eth0 | head -n 1)"
echo "  Route    : $(ip route show default | head -n 1)"
echo "  Qdisc    : $(tc qdisc show dev eth0 | head -n 1)"
echo "  TCP Cong : $(cat /proc/sys/net/ipv4/tcp_congestion_control)"
echo "  Sockets  : $(ss -tin __DST__ 2>/dev/null | grep -c ESTAB) established"
'@ -replace '__DST__', $dstFilter -replace "`r`n", "`n"
    $out = Invoke-WslSh -Script $shScript
    $out | Where-Object { $_ -ne "" } | ForEach-Object { Write-Host $_ }
}

function Open-WebUI {
    $wp = Get-WebPort
    if ($wp -le 0) { throw "Web dashboard is disabled in xray-nano.json (webListen=off)." }
    $url = "http://127.0.0.1:$wp"
    Write-Host "Opening xray-bbr-nano dashboard: $url" -ForegroundColor Cyan
    Start-Process $url
}

function Show-Key {
    if (-not (Test-Path $CfgFile)) { throw "Config not found: $CfgFile" }
    $c = Get-Content $CfgFile -Raw | ConvertFrom-Json
    $port = ($c.localListen -split ':')[-1]
    $uri = "vless://$($c.localUUID)@127.0.0.1:${port}?encryption=none&security=none&type=tcp#BBR-Nano"
    try { Set-Clipboard -Value $uri } catch {}
    Write-Host "`nLocal v2rayN / Happ / Hiddify key (copied to clipboard):" -ForegroundColor Cyan
    Write-Host "  $uri`n" -ForegroundColor Yellow
}

function Invoke-AddBackup {
    param([string]$Raw)
    Require-Admin "add-backup"
    if (-not (Test-Path $CfgFile)) { throw "Config not found: $CfgFile" }
    if (-not $Raw) {
        $Raw = (Read-Host "Paste backup FULL vless:// REALITY link (or type 'c' from clipboard)").Trim()
    }
    $p = Parse-VlessLink -Raw $Raw
    Pin-VpsRoute -IP $p.RemoteIP

    # Measure real baseline RTT directly over physical NIC
    $fastRTT = 60
    $rtts = @()
    foreach ($line in (& ping.exe -n 4 -w 1000 $p.RemoteIP 2>&1)) {
        if ($line -match '[=<](\d+)\s*[^\s=<0-9]+\s+TTL=') { $rtts += [int]$matches[1] }
    }
    $minR = if ($rtts.Count -gt 0) { ($rtts | Measure-Object -Minimum).Minimum } else { -1 }
    if ($minR -gt 3) { $fastRTT = [int][math]::Max(25, $minR + 8) }

    $cfg = Get-Content $CfgFile -Raw | ConvertFrom-Json
    $existingBackups = @()
    if ($cfg.PSObject.Properties.Name -contains "backups" -and $cfg.backups) {
        $existingBackups = @($cfg.backups)
    }
    $entry = [ordered]@{
        name        = $p.Name
        remoteAddr  = $p.RemoteAddr
        remoteIP    = $p.RemoteIP
        remoteUUID  = $p.RemoteUUID
        remoteSNI   = $p.RemoteSNI
        remotePubK  = $p.RemotePubK
        remoteSID   = $p.RemoteSID
        remoteSPX   = $p.RemoteSPX
        fingerprint = $p.Fingerprint
        flow        = $p.Flow
        fastRTTMs   = $fastRTT
    }
    $existingBackups += $entry
    if ($cfg.PSObject.Properties.Name -contains "backups") {
        $cfg.backups = $existingBackups
    } else {
        $cfg | Add-Member -NotePropertyName "backups" -NotePropertyValue $existingBackups
    }
    Write-Utf8NoBom -Path $CfgFile -Text ($cfg | ConvertTo-Json -Depth 6) -UnixLF
    Push-FileToWsl -LocalPath $CfgFile -RemotePath "/etc/xray-nano.json" -Chmod "0644" -UnixLF

    # Hot-reload without dropping active Discord calls!
    $wp = Get-WebPort
    $reloaded = $false
    if ($wp -gt 0) {
        try {
            $null = Invoke-RestMethod -Uri "http://127.0.0.1:$wp/api/reload" -Method Post -Headers @{ "X-Nano-CSRF" = "1" } -TimeoutSec 3
            $reloaded = $true
        } catch {}
    }
    Write-Host "  Added backup #$($existingBackups.Count): $($p.Name) ($($p.RemoteAddr), fastRTT=${fastRTT}ms)" -ForegroundColor Green
    if ($reloaded) {
        Write-Host "  Hot-reloaded live xray-nano (0 ms downtime)!" -ForegroundColor DarkGreen
    } else {
        Write-Host "  Restarting xray-nano to activate backup..." -ForegroundColor Yellow
        Invoke-Restart
    }
}

function Invoke-RemoveBackup {
    param([string]$IndexArg)
    Require-Admin "remove-backup"
    if (-not (Test-Path $CfgFile)) { throw "Config not found: $CfgFile" }
    $cfg = Get-Content $CfgFile -Raw | ConvertFrom-Json
    $backups = if ($cfg.PSObject.Properties.Name -contains "backups" -and $cfg.backups) { @($cfg.backups) } else { @() }
    if ($backups.Count -eq 0) { Write-Host "No backup servers configured." -ForegroundColor Yellow; return }
    if (-not $IndexArg) {
        for ($i = 0; $i -lt $backups.Count; $i++) {
            Write-Host "  [$($i+1)] $($backups[$i].name) ($($backups[$i].remoteAddr))"
        }
        $IndexArg = (Read-Host "Enter backup number to remove [1-$($backups.Count)]").Trim()
    }
    if ($IndexArg -notmatch '^\d+$') { throw "Invalid backup number '$IndexArg'." }
    $idx = [int]$IndexArg - 1
    if ($idx -lt 0 -or $idx -ge $backups.Count) { throw "Backup index out of range." }
    $removed = $backups[$idx]
    $newList = @()
    for ($i = 0; $i -lt $backups.Count; $i++) { if ($i -ne $idx) { $newList += $backups[$i] } }
    $cfg.backups = $newList
    Write-Utf8NoBom -Path $CfgFile -Text ($cfg | ConvertTo-Json -Depth 6) -UnixLF
    Push-FileToWsl -LocalPath $CfgFile -RemotePath "/etc/xray-nano.json" -Chmod "0644" -UnixLF
    if ($removed.remoteIP -and $removed.remoteIP -ne $cfg.remoteIP) {
        & route.exe delete $removed.remoteIP 2>$null | Out-Null
    }
    $wp = Get-WebPort
    if ($wp -gt 0) {
        try { $null = Invoke-RestMethod -Uri "http://127.0.0.1:$wp/api/reload" -Method Post -Headers @{ "X-Nano-CSRF" = "1" } -TimeoutSec 3 } catch {}
    }
    Write-Host "  Removed backup: $($removed.name) ($($removed.remoteAddr))" -ForegroundColor Green
}

function Invoke-ImportLink {
    param([string]$Raw)
    Require-Admin "import-link"
    if (-not (Test-Path $CfgFile)) { throw "Config not found: $CfgFile (run install.ps1 first)" }
    if (-not $Raw) {
        $Raw = (Read-Host "Paste FULL vless:// REALITY link (or type 'c' to read from clipboard)").Trim()
    }
    $p = Parse-VlessLink -Raw $Raw
    $cfg = Get-Content $CfgFile -Raw | ConvertFrom-Json
    $oldIP = $cfg.remoteIP
    $localPort = [int](($cfg.localListen -split ':')[-1])
    if ($localPort -gt 0) { $cfg.localListen = "0.0.0.0:$localPort" }
    $cfg.remoteAddr  = $p.RemoteAddr
    $cfg.remoteIP    = $p.RemoteIP
    $cfg.remoteUUID  = $p.RemoteUUID
    $cfg.remoteSNI   = $p.RemoteSNI
    $cfg.remotePubK  = $p.RemotePubK
    $cfg.remoteSID   = $p.RemoteSID
    $cfg.remoteSPX   = $p.RemoteSPX
    $cfg.fingerprint = $p.Fingerprint
    if ($cfg.PSObject.Properties.Name -contains "name") { $cfg.name = $p.Name } else { $cfg | Add-Member -NotePropertyName "name" -NotePropertyValue $p.Name }
    if ($cfg.PSObject.Properties.Name -contains "flow") { $cfg.flow = $p.Flow } else { $cfg | Add-Member -NotePropertyName "flow" -NotePropertyValue $p.Flow }

    if ($oldIP -and $oldIP -ne $p.RemoteIP) {
        & route.exe delete $oldIP 2>$null | Out-Null
    }
    Pin-VpsRoute -IP $p.RemoteIP

    $rtts = @()
    foreach ($line in (& ping.exe -n 4 -w 1000 $p.RemoteIP 2>&1)) {
        if ($line -match '[=<](\d+)\s*[^\s=<0-9]+\s+TTL=') { $rtts += [int]$matches[1] }
    }
    $minR = if ($rtts.Count -gt 0) { ($rtts | Measure-Object -Minimum).Minimum } else { -1 }
    if ($minR -gt 3) {
        $cfg.fastRTTMs = [int][math]::Max(20, $minR + 8)
        Write-Host "  Updated fastRTTMs -> $($cfg.fastRTTMs) ms (minRTT=${minR} ms)" -ForegroundColor Green
    } else {
        if (-not $cfg.fastRTTMs -or $cfg.fastRTTMs -lt 30) { $cfg.fastRTTMs = 60 }
        Write-Host "  Active VPN TUN or blocked ICMP (minRTT=${minR} ms) -> keeping fastRTTMs=$($cfg.fastRTTMs) ms" -ForegroundColor Yellow
    }

    Write-Utf8NoBom -Path $CfgFile -Text ($cfg | ConvertTo-Json -Depth 6) -UnixLF
    Push-FileToWsl -LocalPath $CfgFile -RemotePath "/etc/xray-nano.json" -Chmod "0644" -UnixLF
    Write-Host "  Primary updated -> $($cfg.remoteAddr) ($($cfg.remoteSNI)). Restarting..." -ForegroundColor Green
    Invoke-Restart
}

function Invoke-Update {
    Require-Admin "update"
    Write-Host "`n=== xray-bbr-nano AUTO-UPDATE ===" -ForegroundColor Cyan
    $rel = Invoke-RestMethod -Uri "https://api.github.com/repos/$Repo/releases/latest" -Headers @{ "User-Agent" = "xray-bbr-nano" } -TimeoutSec 15
    $latestTag = $rel.tag_name
    $curVer = (Invoke-WslRaw -Arguments "-d bbr-xray -u root -- /usr/local/bin/xray-nano -version").StdOut.Trim()
    Write-Host "  Installed : $curVer" -ForegroundColor Gray
    Write-Host "  Latest    : $latestTag ($($rel.html_url))" -ForegroundColor Green

    $sumsUrl = "https://github.com/$Repo/releases/download/$latestTag/SHA256SUMS.txt"
    $sumsPath = Join-Path $InstallDir "SHA256SUMS.txt"
    Invoke-WebRequest -Uri $sumsUrl -OutFile $sumsPath -UseBasicParsing
    $hashes = @{}
    foreach ($line in (Get-Content $sumsPath)) {
        if ($line -match '^([a-fA-F0-9]{64})\s+\*?(.+)$') {
            $hashes[$matches[2].Trim()] = $matches[1].Trim().ToLowerInvariant()
        }
    }

    $downloadWithVerify = {
        param([string]$Name, [string]$Dest)
        if ((Test-Path $Dest) -and $hashes.ContainsKey($Name)) {
            $curH = (Get-FileHash -Path $Dest -Algorithm SHA256).Hash.ToLowerInvariant()
            if ($curH -eq $hashes[$Name]) {
                Write-Host "  [OK] $Name already matches $latestTag SHA256" -ForegroundColor DarkGreen
                return $false
            }
        }
        $url = "https://github.com/$Repo/releases/download/$latestTag/$Name"
        Write-Host "  Downloading $Name ($latestTag)..." -ForegroundColor Cyan
        try {
            Invoke-WebRequest -Uri $url -OutFile $Dest -UseBasicParsing
        } catch {
            $ex = $_.Exception; $inEx = $ex.InnerException
            $isLock = ($ex -is [System.IO.IOException]) -or ($inEx -is [System.IO.IOException]) -or ($ex.HResult -eq -2147024864) -or ($inEx -and $inEx.HResult -eq -2147024864)
            if ($isLock) {
                Write-Host "  File locked ($Name) -> stopping WSL2 and retrying..." -ForegroundColor Yellow
                $null = Invoke-WslRaw -Arguments "--shutdown"
                Start-Sleep -Seconds 2
                Invoke-WebRequest -Uri $url -OutFile $Dest -UseBasicParsing
            } else { throw }
        }
        if ($hashes.ContainsKey($Name)) {
            $gotH = (Get-FileHash -Path $Dest -Algorithm SHA256).Hash.ToLowerInvariant()
            if ($gotH -ne $hashes[$Name]) { throw "SHA256 mismatch for $Name! Expected $($hashes[$Name]), got $gotH" }
            Write-Host "  [OK] SHA256 verified: $Name" -ForegroundColor Green
        }
        return $true
    }

    $xrayBin = Join-Path $InstallDir "xray-nano"
    $kernelBin = Join-Path $InstallDir "bzImage-nano"
    $xrayUpdated = & $downloadWithVerify "xray-nano" $xrayBin
    $kernelUpdated = $false
    if (Test-Path $kernelBin) {
        $kernelUpdated = & $downloadWithVerify "bzImage-nano" $kernelBin
    }

    $rawBase = "https://raw.githubusercontent.com/$Repo/main"
    foreach ($item in @(
        @{ Rel = "wsl/start-bbr-xray.sh";    Dst = "start-bbr-xray.sh" },
        @{ Rel = "scripts/boost-prio.ps1";   Dst = "boost-prio.ps1" },
        @{ Rel = "scripts/uninstall.ps1";    Dst = "uninstall.ps1" },
        @{ Rel = "scripts/xray-bbr-ctl.ps1"; Dst = "xray-bbr-ctl.ps1" }
    )) {
        $dst = Join-Path $InstallDir $item.Dst
        $tmp = "$dst.new"
        Invoke-WebRequest -Uri "$rawBase/$($item.Rel)" -OutFile $tmp -UseBasicParsing
        Move-Item $tmp $dst -Force
    }
    Write-Host "  [OK] Updated companion scripts" -ForegroundColor Green

    Push-FileToWsl -LocalPath $xrayBin -RemotePath "/usr/local/bin/xray-nano" -Chmod "0755"
    Push-FileToWsl -LocalPath (Join-Path $InstallDir "start-bbr-xray.sh") -RemotePath "/usr/local/bin/start-bbr-xray.sh" -Chmod "0755" -UnixLF

    if ($kernelUpdated) {
        Write-Host "  Kernel updated -> restarting WSL2 VM cleanly..." -ForegroundColor Cyan
        $null = Invoke-WslRaw -Arguments "--shutdown"
        Start-Sleep -Seconds 2
        Invoke-Start
    } elseif ($xrayUpdated) {
        Invoke-Restart
    } else {
        Write-Host "  Everything is already up-to-date ($latestTag)!" -ForegroundColor Green
    }
}

function Invoke-Bench {
    Write-Host "`n=== xray-bbr-nano BENCHMARK (Real Latency, Jitter & Speed) ===" -ForegroundColor Cyan
    if (-not (Test-Path $CfgFile)) { throw "Config not found: $CfgFile" }
    $cfg = Get-Content $CfgFile -Raw | ConvertFrom-Json
    $ip = $cfg.remoteIP
    $port = [int](($cfg.remoteAddr -split ':')[-1])

    # 1. Direct Windows TCP SYN-ACK RTT (20 samples)
    Write-Host "  [1/3] Probing 20 direct TCP SYN-ACKs to ${ip}:${port} ..." -ForegroundColor Gray
    $tcpRtts = @()
    $tcpFails = 0
    for ($i = 0; $i -lt 20; $i++) {
        try {
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $c = New-Object System.Net.Sockets.TcpClient
            $ar = $c.BeginConnect($ip, $port, $null, $null)
            if ($ar.AsyncWaitHandle.WaitOne(1200) -and $c.Connected) {
                $sw.Stop()
                $tcpRtts += [math]::Round($sw.Elapsed.TotalMilliseconds, 1)
            } else { $tcpFails++ }
            $c.Close()
        } catch { $tcpFails++ }
        Start-Sleep -Milliseconds 120
    }
    $sorted = @($tcpRtts | Sort-Object)
    $tMin = if ($sorted.Count -gt 0) { $sorted[0] } else { 0 }
    $tAvg = if ($sorted.Count -gt 0) { [math]::Round(($sorted | Measure-Object -Average).Average, 1) } else { 0 }
    $p95i = [int][math]::Min($sorted.Count - 1, [math]::Floor($sorted.Count * 0.95))
    $tP95 = if ($sorted.Count -gt 0) { $sorted[$p95i] } else { 0 }
    $tMax = if ($sorted.Count -gt 0) { $sorted[$sorted.Count - 1] } else { 0 }
    $diffs = @()
    for ($i = 1; $i -lt $tcpRtts.Count; $i++) { $diffs += [math]::Abs($tcpRtts[$i] - $tcpRtts[$i-1]) }
    $tJit = if ($diffs.Count -gt 0) { [math]::Round(($diffs | Measure-Object -Average).Average, 1) } else { 0 }

    # 2. Live Tunnel Throughput (Cloudflare 20MB Down / 10MB Up)
    Write-Host "  [2/3] Measuring Download (20 MB) & Upload (10 MB) via Cloudflare ..." -ForegroundColor Gray
    $dlMbps = 0.0; $ulMbps = 0.0
    try {
        $wc = New-Object System.Net.WebClient
        $swD = [System.Diagnostics.Stopwatch]::StartNew()
        $dataD = $wc.DownloadData("https://speed.cloudflare.com/__down?bytes=20000000")
        $swD.Stop()
        if ($dataD.Length -gt 0 -and $swD.Elapsed.TotalSeconds -gt 0) {
            $dlMbps = [math]::Round(($dataD.Length * 8.0) / $swD.Elapsed.TotalSeconds / 1e6, 1)
        }
        $payload = New-Object byte[] 10000000
        $swU = [System.Diagnostics.Stopwatch]::StartNew()
        $null = $wc.UploadData("https://speed.cloudflare.com/__up", "POST", $payload)
        $swU.Stop()
        if ($swU.Elapsed.TotalSeconds -gt 0) {
            $ulMbps = [math]::Round(($payload.Length * 8.0) / $swU.Elapsed.TotalSeconds / 1e6, 1)
        }
        $wc.Dispose()
    } catch {
        Write-Host "  [WARN] Cloudflare speed test error: $($_.Exception.Message)" -ForegroundColor Yellow
    }

    # 3. Live WSL2 BBRv1+fq & Carrier TCP_INFO
    Write-Host "  [3/3] Collecting live WSL2 BBRv1+fq & Voice Carrier telemetry ..." -ForegroundColor Gray
    $vmmem = Get-Process vmmemWSL -ErrorAction SilentlyContinue
    $ramMB = if ($vmmem) { [math]::Round($vmmem.WorkingSet64 / 1MB, 1) } else { 0 }
    $api = Get-NanoApiStatus
    $voiceStr = if ($api -and $api.voice.active) {
        "$($api.voice.srttMs) ms +/- $($api.voice.rttVarMs) ms (min $($api.voice.minRTTMs) ms, ret $($api.voice.totalRetrans), $($api.voice.health))"
    } else { "Idle (join Discord Voice to see live carrier)" }
    $verStr = if ($api) { "v$($api.version)" } else { (Invoke-WslRaw -Arguments "-d bbr-xray -u root -- /usr/local/bin/xray-nano -version").StdOut.Trim() }
    $fqOut = (Invoke-WslSh -Script "tc -s qdisc show dev eth0 | grep -E 'dropped|latency' | tr '\n' ' '") -join " "

    Write-Host ""
    Write-Host "  =================== BENCHMARK RESULT ===================" -ForegroundColor Green
    Write-Host "  Version         : $verStr"
    Write-Host "  VPS Direct TCP  : min=${tMin}ms | avg=${tAvg}ms | p95=${tP95}ms | max=${tMax}ms | jitter=${tJit}ms | loss=${tcpFails}/20"
    Write-Host "  Download / Up   : $dlMbps Mbps / $ulMbps Mbps" -ForegroundColor Yellow
    Write-Host "  Voice Carrier   : $voiceStr" -ForegroundColor Cyan
    Write-Host "  vmmemWSL RAM    : $ramMB MB Working Set"
    Write-Host "  tc fq qdisc     : $($fqOut.Trim())"
    Write-Host ""
    Write-Host "  --- Shareable Markdown Table ---" -ForegroundColor DarkGray
    Write-Host "| Metric | Value |"
    Write-Host "| :--- | :--- |"
    Write-Host "| **xray-bbr-nano** | $verStr (WSL2 Linux 6.18 BBRv1+fq, MTU $($cfg.mtu)) |"
    Write-Host "| **Download / Upload** | **$dlMbps / $ulMbps Mbps** |"
    Write-Host "| **VPS TCP RTT (20x)** | min ${tMin}ms / avg ${tAvg}ms / p95 ${tP95}ms / jitter ${tJit}ms |"
    Write-Host "| **Voice Carrier** | $voiceStr |"
    Write-Host "| **vmmemWSL RAM** | $ramMB MB WS |"
    Write-Host ""
}

function Invoke-Start {
    Require-Admin "start"
    $task = Get-ScheduledTask -TaskName $TaskName, "BBR-Xray-WSL2" -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($task) {
        Start-ScheduledTask -TaskName $task.TaskName
    } else {
        $vbs = Join-Path $InstallDir "start-hidden.vbs"
        if (Test-Path $vbs) {
            Start-Process wscript.exe -ArgumentList "`"$vbs`""
        } else {
            Start-Process wsl.exe -WindowStyle Hidden -ArgumentList "-d bbr-xray -u root -- /usr/local/bin/start-bbr-xray.sh"
        }
    }
    Start-Sleep -Seconds 4
    if (Test-Path $BoostFile) {
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $BoostFile
    }
    Show-Status
}

function Invoke-Restart {
    Require-Admin "restart"
    & wsl.exe --terminate bbr-xray 2>$null
    Start-Sleep -Seconds 1
    Invoke-Start
}

function Invoke-Doctor {
    Write-Host "`n=== xray-bbr-nano DOCTOR ===" -ForegroundColor Cyan
    if (-not (Test-Path $CfgFile)) { Write-Host "[FAIL] Missing $CfgFile" -ForegroundColor Red; return }
    $cfg = Get-Content $CfgFile -Raw | ConvertFrom-Json
    $port = [int](($cfg.localListen -split ':')[-1])

    $tcpOk = $false
    try {
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $t = New-Object System.Net.Sockets.TcpClient
        $ar = $t.BeginConnect("127.0.0.1", $port, $null, $null)
        if ($ar.AsyncWaitHandle.WaitOne(800) -and $t.Connected) {
            $sw.Stop(); $t.Close(); $tcpOk = $true
            Write-Host "  [OK] Local listener 127.0.0.1:$port reachable ($($sw.ElapsedMilliseconds) ms)" -ForegroundColor Green
        } else { $t.Close() }
    } catch {}
    if (-not $tcpOk) {
        Write-Host "  [FAIL] Cannot connect to 127.0.0.1:$port" -ForegroundColor Red
        $pp = (& netsh.exe interface portproxy show v4tov4 2>$null) -join " | "
        $hr = if (Get-Process wslrelay -ErrorAction SilentlyContinue) { "running" } else { "NOT running" }
        Write-Host "         wslrelay=$hr | portproxy=$pp" -ForegroundColor Yellow
    }

    $wp = Get-WebPort
    if ($wp -gt 0) {
        $api = Get-NanoApiStatus
        if ($api) {
            Write-Host "  [OK] Web Dashboard reachable at http://127.0.0.1:$wp (v$($api.version), $($api.servers.Count) server(s))" -ForegroundColor Green
        } else {
            Write-Host "  [WARN] Web Dashboard http://127.0.0.1:$wp not responding (run boost-prio.ps1 if wslrelay is off)" -ForegroundColor Yellow
        }
    }

    $docScript = @'
echo "PROC=$(ps | grep xray-nano | grep -v grep | head -n 1)"
echo "LISTEN=$(ss -tlnH | awk '{print $4}' | tr '\n' ' ')"
echo "ETH0_IP=$(ip -4 addr show eth0 | awk '/inet /{print $2; exit}')"
echo "CC=$(cat /proc/sys/net/ipv4/tcp_congestion_control)"
echo "QDISC=$(tc qdisc show dev eth0 | head -n 1)"
echo "MTU=$(cat /sys/class/net/eth0/mtu)"
echo "ROUTE=$(ip route show default | head -n 1)"
echo "DROPS=$(cat /sys/class/net/eth0/statistics/rx_dropped)/$(cat /sys/class/net/eth0/statistics/tx_dropped)"
if [ -s /tmp/xray-nano.log ]; then echo "LOG=$(tail -n 3 /tmp/xray-nano.log | tr '\n' ' ')"; fi
'@ -replace "`r`n", "`n"
    $chk = Invoke-WslSh -Script $docScript
    $chk | Where-Object { $_ -ne "" } | ForEach-Object { Write-Host "  $_" }

    $mtuVal = if ($cfg.mtu) { [int]$cfg.mtu } else { 1460 }
    $payload = $mtuVal - 28
    $pOk = & ping.exe -n 2 -w 1000 -f -l $payload $cfg.remoteIP 2>&1
    $dfRtts = @()
    foreach ($line in $pOk) {
        if ($line -match '[=<](\d+)\s*[^\s=<0-9]+\s+TTL=') { $dfRtts += [int]$matches[1] }
    }
    if ($LASTEXITCODE -eq 0 -and $dfRtts.Count -gt 0) {
        $minDf = ($dfRtts | Measure-Object -Minimum).Minimum
        if ($minDf -le 3) {
            Write-Host "  [WARN] DF ping replied in ${minDf}ms (likely spoofed locally by an active VPN TUN)" -ForegroundColor Yellow
        } else {
            Write-Host "  [OK] DF ping at configured MTU $mtuVal (payload $payload) to $($cfg.remoteIP) PASSED (${minDf} ms)" -ForegroundColor Green
        }
    } else {
        Write-Host "  [WARN] DF ping at MTU $mtuVal did not pass (ICMP blocked or MTU too high)" -ForegroundColor Yellow
    }

    # Check anti-TUN-loop /32 routes for primary + all backups
    $allIPs = @($cfg.remoteIP)
    if ($cfg.PSObject.Properties.Name -contains "backups" -and $cfg.backups) {
        foreach ($b in $cfg.backups) { if ($b.remoteIP -and ($allIPs -notcontains $b.remoteIP)) { $allIPs += $b.remoteIP } }
    }
    foreach ($tip in $allIPs) {
        $vpsRoute = Get-NetRoute -DestinationPrefix "${tip}/32" -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object { $_.NextHop -ne "0.0.0.0" -and $_.InterfaceAlias -notmatch $script:VpnBadPattern } |
            Select-Object -First 1
        if ($vpsRoute) {
            Write-Host "  [OK] Anti-TUN-loop route: ${tip}/32 -> $($vpsRoute.NextHop) ($($vpsRoute.InterfaceAlias))" -ForegroundColor Green
        } else {
            Write-Host "  [FAIL] Missing physical ${tip}/32 direct route! Run boost-prio.ps1 as Admin." -ForegroundColor Red
        }
    }

    $vmmem = Get-Process vmmemWSL -ErrorAction SilentlyContinue
    if ($vmmem) {
        Write-Host ("  [OK] vmmemWSL RAM={0} MB WS | Priority={1}" -f [math]::Round($vmmem.WorkingSet64/1MB,1), $vmmem.PriorityClass) -ForegroundColor Green
    }
}

if (-not $Command -or $Command -eq "menu") {
    Write-Host "`n  xray-bbr-nano Control Menu ($InstallDir)" -ForegroundColor Cyan
    Write-Host "  [1] Status (RAM, Voice/Media lanes, Failover pool, BBR/fq)"
    Write-Host "  [2] Open Live Web Dashboard (http://127.0.0.1:$(Get-WebPort))"
    Write-Host "  [3] Doctor (full self-diagnostic)"
    Write-Host "  [4] Bench (latency, jitter & speed benchmark)"
    Write-Host "  [5] Update to latest GitHub release"
    Write-Host "  [6] Import new primary vless:// link"
    Write-Host "  [7] Add failover backup vless:// link (0ms downtime)"
    Write-Host "  [8] Remove failover backup"
    Write-Host "  [9] Show & copy local v2rayN / Happ / Hiddify key"
    Write-Host "  [R] Restart   |   [S] Stop"
    $ch = (Read-Host "`nChoose").Trim().ToUpperInvariant()
    switch ($ch) {
        "1" { Show-Status }
        "2" { Open-WebUI }
        "3" { Invoke-Doctor }
        "4" { Invoke-Bench }
        "5" { Invoke-Update }
        "6" { Invoke-ImportLink "" }
        "7" { Invoke-AddBackup "" }
        "8" { Invoke-RemoveBackup "" }
        "9" { Show-Key }
        "R" { Invoke-Restart }
        "S" { & wsl.exe --terminate bbr-xray 2>$null; Write-Host "Stopped." -ForegroundColor Yellow }
    }
    exit 0
}

switch ($Command) {
    "status"        { Show-Status }
    "ui"            { Open-WebUI }
    "doctor"        { Invoke-Doctor }
    "bench"         { Invoke-Bench }
    "update"        { Invoke-Update }
    "import-link"   { Invoke-ImportLink $Arg }
    "add-backup"    { Invoke-AddBackup $Arg }
    "remove-backup" { Invoke-RemoveBackup $Arg }
    "backups"       { Show-Status }
    "key"           { Show-Key }
    "restart"       { Invoke-Restart }
    "start"         { Invoke-Start }
    "stop"          { & wsl.exe --terminate bbr-xray 2>$null; Write-Host "Stopped." -ForegroundColor Yellow }
}
