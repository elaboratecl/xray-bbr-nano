#Requires -Version 5.1
<#
.SYNOPSIS
  xray-bbr-nano QoL Control & Diagnostic Utility
.EXAMPLE
  .\xray-bbr-ctl.ps1 status
  .\xray-bbr-ctl.ps1 import-link "vless://..."
  .\xray-bbr-ctl.ps1 doctor
  .\xray-bbr-ctl.ps1 restart
#>
param(
    [ValidateSet("", "menu", "status", "import-link", "doctor", "restart", "start", "stop", "key")]
    [string]$Command = "",
    [string]$Arg = "",
    [string]$InstallDir = ""
)

$ErrorActionPreference = "Stop"
if (-not $InstallDir) {
    $InstallDir = if ($PSCommandPath) { Split-Path -Parent $PSCommandPath } else { "C:\xray-bbr-nano" }
}
$CfgFile  = Join-Path $InstallDir "xray-nano.json"
$TaskName = "Xray-BBR-Nano"

function Write-Utf8NoBom {
    param([string]$Path, [string]$Text, [switch]$UnixLF)
    if ($UnixLF) { $Text = $Text -replace "`r`n", "`n" }
    [System.IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding($false)))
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
echo "--- Active High-Traffic / Voice Carrier Sockets ---"
ss -tin __DST__ | grep -B1 -E 'data_segs_out:[0-9]{3,}' | head -n 12 || true
'@ -replace '__DST__', $dstFilter -replace "`r`n", "`n"
    $out = Invoke-WslSh -Script $shScript
    $out | Where-Object { $_ -ne "" } | ForEach-Object { Write-Host $_ }
}

function Show-Key {
    if (-not (Test-Path $CfgFile)) { throw "Config not found: $CfgFile" }
    $c = Get-Content $CfgFile -Raw | ConvertFrom-Json
    $port = ($c.localListen -split ':')[-1]
    $uri = "vless://$($c.localUUID)@127.0.0.1:${port}?encryption=none&security=none&type=tcp#BBR-Nano"
    try { Set-Clipboard -Value $uri } catch {}
    Write-Host "`nLocal v2rayN key (copied to clipboard):" -ForegroundColor Cyan
    Write-Host "  $uri`n" -ForegroundColor Yellow
}

function Invoke-ImportLink {
    param([string]$Raw)
    if (-not $Raw) { $Raw = Read-Host "Paste FULL vless:// REALITY link" }
    $Raw = $Raw.Trim()
    if (-not $Raw.StartsWith("vless://", [System.StringComparison]::OrdinalIgnoreCase)) {
        if ($Raw -match '^[0-9a-fA-F-]{36}@') { $Raw = "vless://" + $Raw }
        else { throw "Link must start with vless://" }
    }
    $uri = [System.Uri]$Raw
    $uid = $uri.UserInfo
    $parsedGuid = [guid]::Empty
    if (-not $uid -or ($uid.Length -gt 30 -and (-not [guid]::TryParse($uid, [ref]$parsedGuid)))) {
        throw "Invalid VLESS ID '$uid' (expected 1-30 char custom string or standard 36-char UUID)."
    }
    $q = @{}
    foreach ($pair in ($uri.Query.TrimStart('?') -split '&')) {
        if ($pair -match '^([^=]+)=(.*)$') {
            $q[[System.Uri]::UnescapeDataString($matches[1]).ToLowerInvariant()] = [System.Uri]::UnescapeDataString($matches[2])
        }
    }
    $hostAddr = $uri.Host
    $port = if ($uri.Port -gt 0) { $uri.Port } else { 443 }
    $ip = $hostAddr
    if (-not [System.Net.IPAddress]::TryParse($hostAddr, [ref]$null)) {
        $addrs = [System.Net.Dns]::GetHostAddresses($hostAddr) | Where-Object { $_.AddressFamily -eq "InterNetwork" }
        if ($addrs) { $ip = $addrs[0].IPAddressToString }
    }

    $cfg = Get-Content $CfgFile -Raw | ConvertFrom-Json
    $cfg.remoteAddr  = "${ip}:${port}"
    $cfg.remoteIP    = $ip
    $cfg.remoteUUID  = $uri.UserInfo
    $cfg.remoteSNI   = $q["sni"]
    $cfg.remotePubK  = $q["pbk"]
    $cfg.remoteSID   = if ($q.ContainsKey("sid")) { $q["sid"] } else { "" }
    $cfg.remoteSPX   = if ($q.ContainsKey("spx") -and $q["spx"]) { $q["spx"] } else { "/" }
    $cfg.fingerprint = if ($q.ContainsKey("fp") -and $q["fp"]) { $q["fp"] } else { "firefox" }

    # Re-probe clean baseline RTT for new server (ignore spoofed <=3ms local VPN TUN ICMP replies)
    $rtts = @()
    foreach ($line in (& ping.exe -n 4 -w 1000 $ip 2>&1)) {
        if ($line -match '[=<](\d+)\s*[^\s=<0-9]+\s+TTL=') { $rtts += [int]$matches[1] }
    }
    $minR = if ($rtts.Count -gt 0) { ($rtts | Measure-Object -Minimum).Minimum } else { -1 }
    if ($minR -gt 3) {
        $cfg.fastRTTMs = [int][math]::Max(20, $minR + 8)
        Write-Host "  Updated fastRTTMs -> $($cfg.fastRTTMs) ms (minRTT=${minR} ms)" -ForegroundColor Green
    } else {
        if (-not $cfg.fastRTTMs -or $cfg.fastRTTMs -lt 30) { $cfg.fastRTTMs = 60 }
        Write-Host "  Active VPN TUN or blocked ICMP (minRTT=${minR} ms) -> keeping safe fastRTTMs=$($cfg.fastRTTMs) ms" -ForegroundColor Yellow
    }

    Write-Utf8NoBom -Path $CfgFile -Text ($cfg | ConvertTo-Json -Depth 4) -UnixLF
    Push-FileToWsl -LocalPath $CfgFile -RemotePath "/etc/xray-nano.json" -Chmod "0644" -UnixLF
    # Pin /32 direct host route for the new VPS IP to prevent TUN routing loops
    $phys = Get-NetRoute -DestinationPrefix "0.0.0.0/0" -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.NextHop -and $_.NextHop -ne "0.0.0.0" -and $_.InterfaceAlias -notmatch 'xray_tun|sing|wintun|tun|clash|mihomo|vEthernet|WireGuard|Tailscale|ZeroTier' } |
        Sort-Object RouteMetric, InterfaceMetric | Select-Object -First 1
    if ($phys) {
        & route.exe delete $ip 2>$null | Out-Null
        & route.exe -p add $ip mask 255.255.255.255 $phys.NextHop metric 1 if $phys.InterfaceIndex 2>$null | Out-Null
        Write-Host "  Pinned TUN-bypass route: $ip/32 -> $($phys.NextHop) ($($phys.InterfaceAlias))" -ForegroundColor Green
    }
    Write-Host "  Config updated -> $($cfg.remoteAddr) ($($cfg.remoteSNI)). Restarting..." -ForegroundColor Green
    Invoke-Restart
}

function Invoke-Restart {
    & wsl.exe --terminate bbr-xray 2>$null
    Start-Sleep -Seconds 1
    if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
        Start-ScheduledTask -TaskName $TaskName
    } else {
        $vbs = Join-Path $InstallDir "start-hidden.vbs"
        if (Test-Path $vbs) { Start-Process wscript.exe -ArgumentList "`"$vbs`"" }
    }
    Start-Sleep -Seconds 3
    Show-Status
}

function Invoke-Doctor {
    Write-Host "`n=== xray-bbr-nano DOCTOR ===" -ForegroundColor Cyan
    if (-not (Test-Path $CfgFile)) { Write-Host "[FAIL] Missing $CfgFile" -ForegroundColor Red; return }
    $cfg = Get-Content $CfgFile -Raw | ConvertFrom-Json
    $port = [int](($cfg.localListen -split ':')[-1])

    # 1. Local TCP check
    try {
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $t = New-Object System.Net.Sockets.TcpClient("127.0.0.1", $port)
        $sw.Stop(); $t.Close()
        Write-Host "  [OK] Local listener 127.0.0.1:$port reachable ($($sw.ElapsedMilliseconds) ms)" -ForegroundColor Green
    } catch {
        Write-Host "  [FAIL] Cannot connect to 127.0.0.1:$port" -ForegroundColor Red
    }

    # 2. WSL2 kernel/net checks
    $docScript = @'
echo "CC=$(cat /proc/sys/net/ipv4/tcp_congestion_control)"
echo "QDISC=$(tc qdisc show dev eth0 | head -n 1)"
echo "MTU=$(cat /sys/class/net/eth0/mtu)"
echo "ROUTE=$(ip route show default | head -n 1)"
echo "DROPS=$(cat /sys/class/net/eth0/statistics/rx_dropped)/$(cat /sys/class/net/eth0/statistics/tx_dropped)"
'@ -replace "`r`n", "`n"
    $chk = Invoke-WslSh -Script $docScript
    $chk | Where-Object { $_ -ne "" } | ForEach-Object { Write-Host "  $_" }

    # 3. Path MTU DF check against configured remoteIP
    $mtuVal = if ($cfg.mtu) { [int]$cfg.mtu } else { 1460 }
    $payload = $mtuVal - 28
    $pOk = & ping.exe -n 2 -w 1000 -f -l $payload $cfg.remoteIP 2>&1
    if ($LASTEXITCODE -eq 0 -and ($pOk -match 'TTL=')) {
        Write-Host "  [OK] DF ping at configured MTU $mtuVal (payload $payload) to $($cfg.remoteIP) PASSED" -ForegroundColor Green
    } else {
        Write-Host "  [WARN] DF ping at MTU $mtuVal did not pass (ICMP blocked or MTU too high)" -ForegroundColor Yellow
    }

    # 3.5. Verify anti-TUN-loop /32 host route for VPS IP
    $vpsRoute = Get-NetRoute -DestinationPrefix "$($cfg.remoteIP)/32" -AddressFamily IPv4 -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($vpsRoute -and $vpsRoute.NextHop -ne "0.0.0.0") {
        Write-Host "  [OK] Anti-TUN-loop route: $($cfg.remoteIP)/32 -> $($vpsRoute.NextHop) ($($vpsRoute.InterfaceAlias))" -ForegroundColor Green
    } else {
        Write-Host "  [FAIL] Missing $($cfg.remoteIP)/32 direct host route! VPN TUN mode will loop!" -ForegroundColor Red
        Write-Host "         Fix: run boost-prio.ps1 as Admin or re-run install.ps1" -ForegroundColor Yellow
    }

    # 4. RAM & Priority check
    $vmmem = Get-Process vmmemWSL -ErrorAction SilentlyContinue
    if ($vmmem) {
        Write-Host ("  [OK] vmmemWSL RAM={0} MB WS | Priority={1}" -f [math]::Round($vmmem.WorkingSet64/1MB,1), $vmmem.PriorityClass) -ForegroundColor Green
    }
}

if (-not $Command -or $Command -eq "menu") {
    Write-Host "`n  xray-bbr-nano Control Menu ($InstallDir)" -ForegroundColor Cyan
    Write-Host "  [1] Status (RAM, RTT, BBR/fq, active carrier)"
    Write-Host "  [2] Doctor (full self-diagnostic)"
    Write-Host "  [3] Import new vless:// link (switch VPS in 3s)"
    Write-Host "  [4] Show & copy local v2rayN key"
    Write-Host "  [5] Restart"
    Write-Host "  [6] Stop"
    $ch = Read-Host "`nChoose [1-6]"
    switch ($ch.Trim()) {
        "1" { Show-Status }
        "2" { Invoke-Doctor }
        "3" { Invoke-ImportLink "" }
        "4" { Show-Key }
        "5" { Invoke-Restart }
        "6" { & wsl.exe --terminate bbr-xray 2>$null; Write-Host "Stopped." -ForegroundColor Yellow }
    }
    exit 0
}

switch ($Command) {
    "status"      { Show-Status }
    "doctor"      { Invoke-Doctor }
    "import-link" { Invoke-ImportLink $Arg }
    "key"         { Show-Key }
    "restart"     { Invoke-Restart }
    "start"       { Start-ScheduledTask -TaskName $TaskName; Start-Sleep -Seconds 3; Show-Status }
    "stop"        { & wsl.exe --terminate bbr-xray 2>$null; Write-Host "Stopped." -ForegroundColor Yellow }
}
