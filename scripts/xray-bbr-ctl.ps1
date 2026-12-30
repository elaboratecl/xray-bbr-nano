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
$CfgFile   = Join-Path $InstallDir "xray-nano.json"
$BoostFile = Join-Path $InstallDir "boost-prio.ps1"
$TaskName  = "Xray-BBR-Nano"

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

$script:VpnBadPattern = 'xray_tun|sing|wintun|wireguard|tap-|tun\b|clash|mihomo|vethernet|hyper-v|radmin|hamachi|tailscale|zerotier|vmware|virtualbox|loopback|cloudflare|warp|amnezia|openvpn|nekobox|happ|hiddify|proton|nordlynx|adguard|kaspersky|outline|v2ray|flclash|vpn'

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
    Write-Host "`nLocal v2rayN / Happ / Hiddify key (copied to clipboard):" -ForegroundColor Cyan
    Write-Host "  $uri`n" -ForegroundColor Yellow
}

function Invoke-ImportLink {
    param([string]$Raw)
    Require-Admin "import-link"
    if (-not (Test-Path $CfgFile)) { throw "Config not found: $CfgFile (run install.ps1 first)" }

    if (-not $Raw) {
        $Raw = (Read-Host "Paste FULL vless:// REALITY link (or type 'c' to read from clipboard)").Trim()
    }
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
    $hashIdx = $Raw.IndexOf('#')
    if ($hashIdx -ge 0) { $Raw = $Raw.Substring(0, $hashIdx) }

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
        throw "Invalid REALITY public key (pbk) '$($q['pbk'])' (truncated copy/paste?)."
    }
    $sid = if ($q.ContainsKey("sid")) { $q["sid"] } else { "" }
    if ($sid -and ($sid -notmatch '^[0-9a-fA-F]{1,16}$' -or ($sid.Length % 2 -ne 0))) {
        throw "Invalid REALITY shortId '$sid' (must be even-length hex up to 16 chars)."
    }
    $flow = if ($q.ContainsKey("flow")) { $q["flow"] } else { "" }
    if (-not $flow) {
        Write-Warning "Link has no flow= parameter; ensure 'xtls-rprx-vision' is enabled on this client in 3x-ui."
    } elseif ($flow -ne "xtls-rprx-vision") {
        Write-Warning "Source link flow is '$flow'; xray-nano enforces 'xtls-rprx-vision'."
    }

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

    $cfg = Get-Content $CfgFile -Raw | ConvertFrom-Json
    $oldIP = $cfg.remoteIP
    $localPort = [int](($cfg.localListen -split ':')[-1])
    if ($localPort -gt 0) { $cfg.localListen = "0.0.0.0:$localPort" }
    $cfg.remoteAddr  = "${ip}:${port}"
    $cfg.remoteIP    = $ip
    $cfg.remoteUUID  = $uid
    $cfg.remoteSNI   = $q["sni"]
    $cfg.remotePubK  = $q["pbk"]
    $cfg.remoteSID   = $sid
    $cfg.remoteSPX   = if ($q.ContainsKey("spx") -and $q["spx"]) { $q["spx"] } else { "/" }
    $cfg.fingerprint = if ($q.ContainsKey("fp") -and $q["fp"]) { $q["fp"] } else { "firefox" }

    # Pin /32 bypass route BEFORE RTT probe so active VPN TUN doesn't spoof or skew baseline RTT
    if ($oldIP -and $oldIP -ne $ip) {
        & route.exe delete $oldIP 2>$null | Out-Null
    }
    $phys = Get-PhysicalDefaultRoute
    if ($phys) {
        & route.exe delete $ip 2>$null | Out-Null
        & route.exe -p add $ip mask 255.255.255.255 $phys.NextHop metric 1 if $phys.InterfaceIndex 2>$null | Out-Null
        Write-Host "  Pinned TUN-bypass route: $ip/32 -> $($phys.NextHop) ($($phys.InterfaceAlias))" -ForegroundColor Green
    }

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
    Write-Host "  Config updated -> $($cfg.remoteAddr) ($($cfg.remoteSNI)). Restarting..." -ForegroundColor Green
    Invoke-Restart
}

function Invoke-Start {
    Require-Admin "start"
    if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
        Start-ScheduledTask -TaskName $TaskName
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

    # 1. Local TCP check + check portproxy/wslrelay status
    $tcpOk = $false
    try {
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $t = New-Object System.Net.Sockets.TcpClient
        $ar = $t.BeginConnect("127.0.0.1", $port, $null, $null)
        if ($ar.AsyncWaitHandle.WaitOne(800) -and $t.Connected) {
            $sw.Stop(); $t.Close(); $tcpOk = $true
            Write-Host "  [OK] Local listener 127.0.0.1:$port reachable ($($sw.ElapsedMilliseconds) ms)" -ForegroundColor Green
        } else {
            $t.Close()
        }
    } catch {}
    if (-not $tcpOk) {
        Write-Host "  [FAIL] Cannot connect to 127.0.0.1:$port" -ForegroundColor Red
        $pp = (& netsh.exe interface portproxy show v4tov4 2>$null) -join " | "
        $hr = if (Get-Process wslrelay -ErrorAction SilentlyContinue) { "running" } else { "NOT running" }
        Write-Host "         wslrelay=$hr | portproxy=$pp" -ForegroundColor Yellow
    }

    # 2. WSL2 kernel/net/process checks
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

    # 3. Path MTU DF check against configured remoteIP (guard against spoofed <=3ms VPN TUN replies)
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

    # 3.5. Verify anti-TUN-loop /32 host route points to physical NIC (not a VPN TUN)
    $vpsRoute = Get-NetRoute -DestinationPrefix "$($cfg.remoteIP)/32" -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.NextHop -ne "0.0.0.0" -and $_.InterfaceAlias -notmatch $script:VpnBadPattern } |
        Select-Object -First 1
    if ($vpsRoute) {
        Write-Host "  [OK] Anti-TUN-loop route: $($cfg.remoteIP)/32 -> $($vpsRoute.NextHop) ($($vpsRoute.InterfaceAlias))" -ForegroundColor Green
    } else {
        Write-Host "  [FAIL] Missing physical $($cfg.remoteIP)/32 direct host route! VPN TUN mode will loop!" -ForegroundColor Red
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
    Write-Host "  [4] Show & copy local v2rayN / Happ / Hiddify key"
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
    "start"       { Invoke-Start }
    "stop"        { & wsl.exe --terminate bbr-xray 2>$null; Write-Host "Stopped." -ForegroundColor Yellow }
}
