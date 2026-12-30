#Requires -Version 5.1
<#
.SYNOPSIS
  xray-bbr-nano QoL Windows Installer
  Installs an ultra-lightweight (<50 MB RAM) WSL2 Linux 6.18 BBRv1+fq + Xray REALITY Vision
  appliance with Persistent Golden XUDP Carrier & Fast-Exit ECMP Hunter.
.EXAMPLE
  irm https://raw.githubusercontent.com/elaboratecl/xray-bbr-nano/main/scripts/install.ps1 | iex
#>
param(
    [string]$InstallDir = "C:\xray-bbr-nano",
    [string]$Repo = "elaboratecl/xray-bbr-nano",
    [string]$VlessLink = "",
    [ValidateSet("", "nano", "coexist")]
    [string]$Mode = "",
    [int]$LocalPort = 10810,
    [switch]$SkipNetworkTweaks
)

$ErrorActionPreference = "Stop"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

function Write-Banner {
    Write-Host ""
    Write-Host "  ============================================================" -ForegroundColor Cyan
    Write-Host "     xray-bbr-nano  |  <50 MB WSL2 BBRv1+fq + XUDP Carrier" -ForegroundColor White
    Write-Host "     Zero WinDivert (FACEIT-safe)  |  100% REALITY + Vision" -ForegroundColor DarkGray
    Write-Host "  ============================================================" -ForegroundColor Cyan
    Write-Host ""
}

function Test-IsAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $p = New-Object Security.Principal.WindowsPrincipal($id)
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Write-Utf8NoBom {
    param([string]$Path, [string]$Text, [switch]$UnixLF)
    if ($UnixLF) { $Text = $Text -replace "`r`n", "`n" }
    $enc = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $Text, $enc)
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
    return [PSCustomObject]@{
        ExitCode = $proc.ExitCode
        StdOut   = ($out -replace "`0", "")
        StdErr   = ($err -replace "`0", "")
    }
}

function Get-WslDistros {
    $res = Invoke-WslRaw -Arguments "-l -q"
    if ($res.ExitCode -ne 0) { return @() }
    $list = @()
    foreach ($line in ($res.StdOut -split "`r?`n")) {
        $t = $line.Trim()
        if ($t -and $t -notmatch 'has no installed distributions' -and $t -notmatch 'wsl\.exe --install') {
            $list += $t
        }
    }
    return $list
}

function Ensure-Wsl2Installed {
    $wslCmd = Get-Command wsl.exe -ErrorAction SilentlyContinue
    if (-not $wslCmd) {
        Write-Host "[ERROR] wsl.exe not found. Windows 10 2004+ / Windows 11 is required." -ForegroundColor Red
        exit 1
    }
    $st = Invoke-WslRaw -Arguments "--status"
    $combined = ($st.StdOut + "`n" + $st.StdErr)
    $notInstalled = ($st.ExitCode -ne 0) -or ($combined -match 'is not installed|wsl\.exe --install|0x8007019e|0x80370102')
    if ($notInstalled) {
        Write-Host "[!] WSL2 is not installed on this PC yet." -ForegroundColor Yellow
        $ans = Read-Host "Install WSL2 automatically right now (wsl --install --no-distribution)? [Y/n]"
        if ($ans.Trim() -match '^(n|N)') {
            Write-Host "  Run manually as Admin:  wsl --install --no-distribution" -ForegroundColor Gray
            Write-Host "  Then reboot Windows and re-run this installer." -ForegroundColor Gray
            exit 1
        }
        Write-Host "  Installing WSL2 (this may take 1-2 minutes)..." -ForegroundColor Cyan
        & wsl.exe --install --no-distribution
        Write-Host ""
        Write-Host "  [OK] WSL2 installation triggered!" -ForegroundColor Green
        Write-Host "  Please REBOOT Windows now (also ensure Virtualization / SVM / VT-x is enabled in BIOS)," -ForegroundColor Yellow
        Write-Host "  then run this installer again." -ForegroundColor Yellow
        exit 0
    }
    # Ensure default version is WSL2
    $null = Invoke-WslRaw -Arguments "--set-default-version 2"
}

function Ensure-VpsDirectRoute {
    param([string]$TargetIP)
    if (-not $TargetIP -or -not [System.Net.IPAddress]::TryParse($TargetIP, [ref]$null)) { return }
    # Find the real physical IPv4 default gateway (exclude VPN TUN & WSL virtual adapters!)
    $physRoute = Get-NetRoute -DestinationPrefix "0.0.0.0/0" -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object {
            $_.NextHop -and $_.NextHop -ne "0.0.0.0" -and
            $_.InterfaceAlias -notmatch 'xray_tun|sing|wintun|tun|clash|mihomo|vEthernet|WireGuard|Tailscale|ZeroTier'
        } | Sort-Object RouteMetric, InterfaceMetric | Select-Object -First 1
    if (-not $physRoute) {
        Write-Warning "Could not auto-detect physical gateway for $TargetIP/32 TUN-bypass route."
        return
    }
    $gw = $physRoute.NextHop
    $ifIdx = $physRoute.InterfaceIndex
    $ifName = $physRoute.InterfaceAlias
    & route.exe delete $TargetIP 2>$null | Out-Null
    & route.exe -p add $TargetIP mask 255.255.255.255 $gw metric 1 if $ifIdx 2>$null | Out-Null
    if ($LASTEXITCODE -eq 0) {
        Write-Host "  Added persistent TUN-bypass route: $TargetIP/32 -> $gw ($ifName)" -ForegroundColor Green
    } else {
        Write-Warning "route -p add $TargetIP via $gw failed (exit $LASTEXITCODE)"
    }
}

function Push-FileToWsl {
    param([string]$Distro, [string]$LocalPath, [string]$RemotePath, [string]$Chmod = "0644", [switch]$UnixLF)
    $srcPath = $LocalPath
    $tmpFile = $null
    try {
        if ($UnixLF) {
            $bytes = [System.IO.File]::ReadAllBytes($LocalPath)
            # Strip UTF-8 BOM if present and normalize CRLF -> LF
            if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
                $bytes = $bytes[3..($bytes.Length - 1)]
            }
            $text = [System.Text.Encoding]::UTF8.GetString($bytes) -replace "`r`n", "`n"
            $tmpFile = [System.IO.Path]::GetTempFileName()
            [System.IO.File]::WriteAllBytes($tmpFile, (New-Object System.Text.UTF8Encoding($false)).GetBytes($text))
            $srcPath = $tmpFile
        }
        # Native Win32 file redirection (<) passes raw bytes with ZERO .NET StreamWriter UTF-8 BOM!
        $shCmd = "cat > $RemotePath.tmp && chmod $Chmod $RemotePath.tmp && mv -f $RemotePath.tmp $RemotePath"
        $out = & cmd.exe /c "wsl.exe -d $Distro -u root -- sh -c `"$shCmd`" < `"$srcPath`" 2>&1"
        if ($LASTEXITCODE -ne 0) {
            throw "Failed to push $RemotePath into WSL ($Distro): $out"
        }
    } finally {
        if ($tmpFile -and (Test-Path $tmpFile)) { Remove-Item $tmpFile -Force -ErrorAction SilentlyContinue }
    }
}

function Parse-VlessUri {
    param([string]$Raw)
    $Raw = $Raw.Trim()
    if (-not $Raw.StartsWith("vless://", [System.StringComparison]::OrdinalIgnoreCase)) {
        if ($Raw -match '^[0-9a-fA-F-]{36}@') {
            $Raw = "vless://" + $Raw
        } else {
            throw "URI must start with vless://"
        }
    }
    $uri = [System.Uri]$Raw
    $uuid = $uri.UserInfo
    $hostAddr = $uri.Host
    $port = if ($uri.Port -gt 0) { $uri.Port } else { 443 }

    $q = @{}
    $qStr = $uri.Query.TrimStart('?')
    foreach ($pair in ($qStr -split '&')) {
        if ($pair -match '^([^=]+)=(.*)$') {
            $k = [System.Uri]::UnescapeDataString($matches[1]).ToLowerInvariant()
            $v = [System.Uri]::UnescapeDataString($matches[2])
            $q[$k] = $v
        }
    }

    $sec = if ($q.ContainsKey("security")) { $q["security"].ToLowerInvariant() } else { "" }
    if ($sec -ne "reality") {
        throw "Only VLESS + REALITY links are supported (found security='$sec')."
    }
    $sni = $q["sni"]
    $pbk = $q["pbk"]
    $sid = if ($q.ContainsKey("sid")) { $q["sid"] } else { "" }
    $spx = if ($q.ContainsKey("spx") -and $q["spx"]) { $q["spx"] } else { "/" }
    $fp  = if ($q.ContainsKey("fp") -and $q["fp"]) { $q["fp"] } else { "firefox" }
    $flow = if ($q.ContainsKey("flow")) { $q["flow"] } else { "" }
    $remark = if ($uri.Fragment) { [System.Uri]::UnescapeDataString($uri.Fragment.TrimStart('#')) } else { "BBR-Nano" }

    if (-not $uuid -or -not $hostAddr -or -not $sni -or -not $pbk) {
        throw "Incomplete vless:// link (requires id/uuid, host, sni, pbk)."
    }
    # Xray-core uuid.ParseString accepts either a standard GUID (32-36 chars) OR any custom 1-30 char string (hashed via UUIDv5)
    $parsedGuid = [guid]::Empty
    if ($uuid.Length -gt 30 -and (-not [guid]::TryParse($uuid, [ref]$parsedGuid))) {
        throw "Invalid VLESS ID '$uuid' (expected 1-30 char custom string or standard 36-char UUID)."
    }
    if ($flow -and $flow -ne "xtls-rprx-vision") {
        Write-Warning "Source link flow is '$flow'; xray-nano enforces 'xtls-rprx-vision'."
    }

    $resolvedIP = $hostAddr
    if (-not [System.Net.IPAddress]::TryParse($hostAddr, [ref]$null)) {
        Write-Host "  Resolving $hostAddr ..." -ForegroundColor DarkGray
        $addrs = [System.Net.Dns]::GetHostAddresses($hostAddr) | Where-Object { $_.AddressFamily -eq "InterNetwork" }
        if ($addrs) { $resolvedIP = $addrs[0].IPAddressToString }
    }

    return [PSCustomObject]@{
        RemoteAddr  = "${resolvedIP}:${port}"
        RemoteIP    = $resolvedIP
        RemoteUUID  = $uuid
        RemoteSNI   = $sni
        RemotePubK  = $pbk
        RemoteSID   = $sid
        RemoteSPX   = $spx
        Fingerprint = $fp
        Remark      = $remark
    }
}

function Measure-PathMTUAndRTT {
    param([string]$TargetIP)
    Write-Host "`n[Probe] Measuring ISP Path MTU & clean baseline RTT to $TargetIP ..." -ForegroundColor Cyan

    # Detect active local VPN TUN adapters (xray_tun / sing-box / Wintun) which spoof ICMP echo locally at <1ms / MTU 1500!
    $tunUp = Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object {
        $_.Status -eq "Up" -and ($_.Name -match 'xray_tun|sing|wintun|tun|clash|mihomo' -or $_.InterfaceDescription -match 'Wintun|WireGuard|TAP-Windows')
    }

    # 1. Measure baseline ICMP RTT (5 pings)
    $rtts = @()
    $pingOut = & ping.exe -n 5 -w 1000 $TargetIP 2>&1
    foreach ($line in $pingOut) {
        if ($line -match '[=<](\d+)\s*[^\s=<0-9]+\s+TTL=') {
            $rtts += [int]$matches[1]
        }
    }

    $minRTT = if ($rtts.Count -gt 0) { ($rtts | Measure-Object -Minimum).Minimum } else { -1 }
    $isFakeLocalTun = ($minRTT -ge 0 -and $minRTT -le 3) -or ($tunUp -and $minRTT -le 5)

    if ($isFakeLocalTun) {
        Write-Host "  [!] Active VPN TUN detected (local spoofed ${minRTT}ms ICMP reply)!" -ForegroundColor Yellow
        Write-Host "      Skipping ICMP probe -> using safe defaults: MTU = 1460, fastRTTMs = 60 ms." -ForegroundColor Yellow
        Write-Host "      Tip: For exact auto-calibration, pause VPN TUN or edit xray-nano.json later." -ForegroundColor DarkGray
        return [PSCustomObject]@{ MTU = 1460; FastRTTMs = 60 }
    }

    $fastRTT = 60
    if ($minRTT -gt 3) {
        $fastRTT = [int][math]::Max(20, $minRTT + 8)
        Write-Host "  Baseline ICMP minRTT: ${minRTT} ms -> ECMP Fast-Path threshold: ${fastRTT} ms" -ForegroundColor Green
    } else {
        Write-Host "  ICMP ping blocked by server/ISP -> using default fastRTTMs = 60 ms (editable in config.json)" -ForegroundColor Yellow
    }

    # 2. Binary search exact DF (Don't Fragment) Path MTU (payload 1252..1472 -> MTU 1280..1500)
    $mtu = 1460
    if ($minRTT -gt 3) {
        $lo = 1252; $hi = 1472; $best = 1432
        $test1500 = & ping.exe -n 1 -w 800 -f -l 1472 $TargetIP 2>&1
        if ($LASTEXITCODE -eq 0 -and ($test1500 -match 'TTL=')) {
            $best = 1472
        } else {
            while ($lo -le $hi) {
                $mid = [int][math]::Floor(($lo + $hi) / 2)
                $res = & ping.exe -n 1 -w 700 -f -l $mid $TargetIP 2>&1
                if ($LASTEXITCODE -eq 0 -and ($res -match 'TTL=')) {
                    $best = $mid
                    $lo = $mid + 1
                } else {
                    $hi = $mid - 1
                }
            }
        }
        $mtu = [int]([math]::Floor(($best + 28) / 2) * 2)
        Write-Host "  Exact ISP Path MTU discovered: $mtu (avoids silent WinNAT PMTU blackhole!)" -ForegroundColor Green
    } else {
        Write-Host "  Using safe default MTU = 1460 (Rostelecom/PPPoE safe)" -ForegroundColor Yellow
    }

    return [PSCustomObject]@{ MTU = $mtu; FastRTTMs = $fastRTT }
}

function Download-ReleaseArtifact {
    param([string]$FileName, [string]$DestPath, [hashtable]$ExpectedHashes, [string]$LocalBundleDir)
    # If file already exists with exact expected SHA256 (e.g. locked bzImage-nano on reinstall), skip overwriting!
    if ((Test-Path $DestPath) -and $ExpectedHashes -and $ExpectedHashes.ContainsKey($FileName)) {
        $curHash = (Get-FileHash -Path $DestPath -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($curHash -eq $ExpectedHashes[$FileName].ToLowerInvariant()) {
            Write-Host "  Already up-to-date (SHA256 match): $FileName" -ForegroundColor DarkGreen
            return
        }
    }
    $doCopy = {
        if ($LocalBundleDir -and (Test-Path (Join-Path $LocalBundleDir $FileName))) {
            $src = Join-Path $LocalBundleDir $FileName
            if ([System.IO.Path]::GetFullPath($src) -ne [System.IO.Path]::GetFullPath($DestPath)) {
                Copy-Item $src $DestPath -Force
            }
            Write-Host "  Using bundled $FileName" -ForegroundColor Green
        } else {
            $url = "https://github.com/$Repo/releases/latest/download/$FileName"
            Write-Host "  Downloading $FileName ..." -ForegroundColor DarkGray
            Invoke-WebRequest -Uri $url -OutFile $DestPath -UseBasicParsing
        }
    }
    try {
        & $doCopy
    } catch [System.IO.IOException] {
        # Release Hyper-V/WSL2 file lock (e.g. bzImage-nano in use by running vmmemWSL) and retry once
        Write-Host "  File locked ($FileName) - stopping WSL2 and retrying..." -ForegroundColor Yellow
        $null = Invoke-WslRaw -Arguments "--shutdown"
        Start-Sleep -Seconds 2
        & $doCopy
    }
    if ($ExpectedHashes -and $ExpectedHashes.ContainsKey($FileName)) {
        $actual = (Get-FileHash -Path $DestPath -Algorithm SHA256).Hash.ToLowerInvariant()
        $want = $ExpectedHashes[$FileName].ToLowerInvariant()
        if ($actual -ne $want) {
            throw "SHA256 mismatch for $FileName! Expected $want, got $actual"
        }
        Write-Host "  SHA256 verified: $FileName" -ForegroundColor DarkGreen
    }
}

# ======================== MAIN ========================
Write-Banner

if (-not (Test-IsAdmin)) {
    if ($PSCommandPath -and (Test-Path $PSCommandPath)) {
        Write-Host "Requesting Administrator privileges..." -ForegroundColor Yellow
        $argList = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "`"$PSCommandPath`"")
        if ($InstallDir) { $argList += @("-InstallDir", "`"$InstallDir`"") }
        if ($VlessLink)  { $argList += @("-VlessLink", "`"$VlessLink`"") }
        if ($Mode)       { $argList += @("-Mode", $Mode) }
        Start-Process powershell.exe -Verb RunAs -ArgumentList $argList
        exit 0
    } else {
        Write-Host "[ERROR] Please run this installer from an Administrator PowerShell window!" -ForegroundColor Red
        Write-Host "  Right-click Start -> Terminal (Admin) / PowerShell (Admin), then re-run." -ForegroundColor Yellow
        exit 1
    }
}

# Check & auto-install WSL2 if needed
Ensure-Wsl2Installed

# Detect if running from an unzipped local release folder
$scriptDir = if ($PSCommandPath) { Split-Path -Parent $PSCommandPath } else { "" }
$localBundleDir = ""
if ($scriptDir) {
    foreach ($cand in @($scriptDir, (Split-Path -Parent $scriptDir))) {
        if ($cand -and (Test-Path (Join-Path $cand "xray-nano")) -and (Test-Path (Join-Path $cand "rootfs-mini.tar.gz"))) {
            $localBundleDir = $cand
            break
        }
    }
}

# 1. Choose Install Directory
$dirPrompt = Read-Host "Install directory [Enter for $InstallDir]"
if ($dirPrompt.Trim()) { $InstallDir = $dirPrompt.Trim() }
New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null

# 2. Check existing WSL distros & choose Nano vs Coexist mode
$allDistros = @(Get-WslDistros)
$existingDistros = @($allDistros | Where-Object { $_ -ne "bbr-xray" })
if (-not $Mode) {
    Write-Host "`nSelect WSL2 Kernel Mode:" -ForegroundColor Cyan
    Write-Host "  [1] Nano Mode    - <50 MB idle RAM, custom Linux 6.18 BBRv1+fq kernel (Recommended)" -ForegroundColor White
    Write-Host "  [2] Coexist Mode - Keep your existing .wslconfig / Docker / Ubuntu untouched" -ForegroundColor White
    if ($existingDistros.Count -gt 0) {
        Write-Host "  (!) Detected other WSL distros: $($existingDistros -join ', ')" -ForegroundColor Yellow
        Write-Host "      Nano Mode disables GUI/Docker/9p in global .wslconfig (backup will be saved)." -ForegroundColor Yellow
    }
    $mChoice = Read-Host "Choose [1/2, default 1]"
    $Mode = if ($mChoice.Trim() -eq "2") { "coexist" } else { "nano" }
}

# 3. Parse VLESS REALITY credentials (auto-detect clipboard, paste vless:// link, OR manual)
$parsed = $null
if ($VlessLink.Trim()) {
    $parsed = Parse-VlessUri -Raw $VlessLink
    Write-Host "  Parsed server: $($parsed.RemoteAddr) | SNI: $($parsed.RemoteSNI) | fp: $($parsed.Fingerprint)" -ForegroundColor Green
} else {
    # QoL: Auto-detect full vless:// link in clipboard (avoids Windows console paste truncation!)
    $clipLink = ""
    try {
        $cb = (Get-Clipboard -Format Text -ErrorAction SilentlyContinue)
        if ($cb -is [array]) { $cb = ($cb -join "") }
        if ($cb) {
            $cb = $cb.Trim()
            if ($cb.StartsWith("vless://", [System.StringComparison]::OrdinalIgnoreCase)) {
                $clipLink = $cb
            }
        }
    } catch {}

    if ($clipLink) {
        try {
            $cand = Parse-VlessUri -Raw $clipLink
            $uMask = if ($cand.RemoteUUID.Length -gt 8) { $cand.RemoteUUID.Substring(0, 8) + "-****" } else { $cand.RemoteUUID }
            Write-Host "`n[Clipboard] Detected valid vless:// REALITY link in clipboard:" -ForegroundColor Green
            Write-Host "  Server: $($cand.RemoteAddr) | SNI: $($cand.RemoteSNI) | UUID: $uMask | fp: $($cand.Fingerprint)" -ForegroundColor White
            $useClip = Read-Host "Use this link from clipboard? [Y/n]"
            if ($useClip.Trim() -notmatch '^(n|N)') {
                $parsed = $cand
            }
        } catch {}
    }

    while (-not $parsed) {
        Write-Host "`nPaste your FULL VLESS + REALITY (xtls-rprx-vision) link from 3x-ui / v2rayN" -ForegroundColor Cyan
        Write-Host "  (Tip: copy link to clipboard & type 'c' to read from clipboard, or press Enter for manual input):" -ForegroundColor DarkGray
        $inLink = (Read-Host "Full vless:// link").Trim()
        if ($inLink -eq "c" -or $inLink -eq "C") {
            try {
                $cb = (Get-Clipboard -Format Text -ErrorAction SilentlyContinue)
                if ($cb -is [array]) { $cb = ($cb -join "") }
                $inLink = if ($cb) { $cb.Trim() } else { "" }
            } catch { $inLink = "" }
            if (-not $inLink) {
                Write-Host "  [!] Clipboard is empty. Copy the vless:// link first." -ForegroundColor Yellow
                continue
            }
        }
        if (-not $inLink) {
            break
        }
        try {
            $parsed = Parse-VlessUri -Raw $inLink
            Write-Host "  Parsed server: $($parsed.RemoteAddr) | SNI: $($parsed.RemoteSNI) | fp: $($parsed.Fingerprint)" -ForegroundColor Green
        } catch {
            Write-Host "  [!] $_" -ForegroundColor Yellow
            Write-Host "  Make sure the link has your VLESS ID before '@', e.g.: vless://<uuid-or-id>@host:443?..." -ForegroundColor DarkGray
        }
    }
}

if (-not $parsed) {
    $rHost = (Read-Host "VPS IP or domain").Trim()
    $rPort = (Read-Host "VPS port [443]").Trim(); if (-not $rPort) { $rPort = "443" }
    $rUUID = (Read-Host "VLESS UUID").Trim()
    $rSNI  = (Read-Host "REALITY SNI (e.g. your-domain.com)").Trim()
    $rPubK = (Read-Host "REALITY Public Key (pbk)").Trim()
    $rSID  = (Read-Host "REALITY Short ID (sid, optional)").Trim()
    $rSPX  = (Read-Host "REALITY SpiderX (spx) [/]").Trim(); if (-not $rSPX) { $rSPX = "/" }
    $rFP   = (Read-Host "uTLS Fingerprint [firefox]").Trim(); if (-not $rFP) { $rFP = "firefox" }
    $rIP = $rHost
    if (-not [System.Net.IPAddress]::TryParse($rHost, [ref]$null)) {
        $addrs = [System.Net.Dns]::GetHostAddresses($rHost) | Where-Object { $_.AddressFamily -eq "InterNetwork" }
        if ($addrs) { $rIP = $addrs[0].IPAddressToString }
    }
    $parsed = [PSCustomObject]@{
        RemoteAddr  = "${rIP}:${rPort}"
        RemoteIP    = $rIP
        RemoteUUID  = $rUUID
        RemoteSNI   = $rSNI
        RemotePubK  = $rPubK
        RemoteSID   = $rSID
        RemoteSPX   = $rSPX
        Fingerprint = $rFP
        Remark      = "BBR-Nano"
    }
}

$portIn = Read-Host "Local listen port on 127.0.0.1 [$LocalPort]"
if ($portIn.Trim() -match '^\d+$') { $LocalPort = [int]$portIn.Trim() }

# 4. Auto-probe exact Path MTU and baseline RTT
$probe = Measure-PathMTUAndRTT -TargetIP $parsed.RemoteIP

# 5. Download & verify release artifacts (SHA256)
Write-Host "`n[Download] Fetching reproducible release artifacts from github.com/$Repo ..." -ForegroundColor Cyan
$hashes = @{}
$sumsPath = Join-Path $InstallDir "SHA256SUMS.txt"
try {
    if ($localBundleDir -and (Test-Path (Join-Path $localBundleDir "SHA256SUMS.txt"))) {
        Copy-Item (Join-Path $localBundleDir "SHA256SUMS.txt") $sumsPath -Force
    } else {
        Invoke-WebRequest -Uri "https://github.com/$Repo/releases/latest/download/SHA256SUMS.txt" -OutFile $sumsPath -UseBasicParsing
    }
    foreach ($line in (Get-Content $sumsPath)) {
        if ($line -match '^([a-fA-F0-9]{64})\s+\*?(.+)$') {
            $hashes[$matches[2].Trim()] = $matches[1].Trim()
        }
    }
} catch {
    Write-Warning "Could not fetch SHA256SUMS.txt (continuing without hash check): $_"
}

$xrayBin    = Join-Path $InstallDir "xray-nano"
$rootfsTar  = Join-Path $InstallDir "rootfs-mini.tar.gz"
$kernelPath = Join-Path $InstallDir "bzImage-nano"

Download-ReleaseArtifact -FileName "xray-nano" -DestPath $xrayBin -ExpectedHashes $hashes -LocalBundleDir $localBundleDir
Download-ReleaseArtifact -FileName "rootfs-mini.tar.gz" -DestPath $rootfsTar -ExpectedHashes $hashes -LocalBundleDir $localBundleDir
if ($Mode -eq "nano") {
    Download-ReleaseArtifact -FileName "bzImage-nano" -DestPath $kernelPath -ExpectedHashes $hashes -LocalBundleDir $localBundleDir
}

# Fetch/copy companion scripts into InstallDir
$rawBase = "https://raw.githubusercontent.com/$Repo/main"
foreach ($item in @(
    @{ Rel = "wsl/start-bbr-xray.sh";   Dst = "start-bbr-xray.sh" },
    @{ Rel = "scripts/boost-prio.ps1";  Dst = "boost-prio.ps1" },
    @{ Rel = "scripts/xray-bbr-ctl.ps1"; Dst = "xray-bbr-ctl.ps1" },
    @{ Rel = "scripts/uninstall.ps1";   Dst = "uninstall.ps1" }
)) {
    $dstFile = Join-Path $InstallDir $item.Dst
    $localSrc = if ($localBundleDir) { Join-Path $localBundleDir $item.Dst } else { "" }
    if ($localSrc -and (Test-Path $localSrc)) {
        if ($localSrc -ne $dstFile) { Copy-Item $localSrc $dstFile -Force }
    } elseif ($scriptDir -and (Test-Path (Join-Path (Split-Path -Parent $scriptDir) $item.Rel))) {
        Copy-Item (Join-Path (Split-Path -Parent $scriptDir) $item.Rel) $dstFile -Force
    } else {
        Invoke-WebRequest -Uri "$rawBase/$($item.Rel)" -OutFile $dstFile -UseBasicParsing
    }
}

# 6. Write clean xray-nano.json (preserving existing localUUID on reinstall)
$cfgFile = Join-Path $InstallDir "xray-nano.json"
$localUUID = [guid]::NewGuid().ToString()
if (Test-Path $cfgFile) {
    try {
        $oldCfg = Get-Content $cfgFile -Raw | ConvertFrom-Json
        if ($oldCfg.localUUID) { $localUUID = $oldCfg.localUUID }
    } catch {}
}

$cfgObj = [ordered]@{
    localListen       = "0.0.0.0:$LocalPort"
    localUUID         = $localUUID
    remoteAddr        = $parsed.RemoteAddr
    remoteIP          = $parsed.RemoteIP
    remoteUUID        = $parsed.RemoteUUID
    remoteSNI         = $parsed.RemoteSNI
    remotePubK        = $parsed.RemotePubK
    remoteSID         = $parsed.RemoteSID
    remoteSPX         = $parsed.RemoteSPX
    fingerprint       = $parsed.Fingerprint
    mtu               = $probe.MTU
    fastRTTMs         = $probe.FastRTTMs
    degradeRTTMs      = 0
    enableXUDPCarrier = $true
}
Write-Utf8NoBom -Path $cfgFile -Text ($cfgObj | ConvertTo-Json -Depth 4) -UnixLF

# 7. Configure .wslconfig in Nano Mode (with automatic backup!)
$wslCfgPath = Join-Path $env:USERPROFILE ".wslconfig"
if ($Mode -eq "nano") {
    Write-Host "`n[WSL2] Configuring ultra-slim <50 MB .wslconfig ..." -ForegroundColor Cyan
    if (Test-Path $wslCfgPath) {
        $bak = "$wslCfgPath.bak.$(Get-Date -Format 'yyyyMMdd-HHmmss')"
        Copy-Item $wslCfgPath $bak -Force
        Write-Host "  Backed up existing .wslconfig -> $bak" -ForegroundColor DarkGray
    }
    $escapedKernel = $kernelPath -replace '\\', '\\'
    $wslCfgText = @"
[wsl2]
kernel=$escapedKernel
networkingMode=nat
localhostForwarding=true
dnsTunneling=false
dnsProxy=false
firewall=false
ipv6=false
autoProxy=false
guiApplications=false
gpuSupport=false
nestedVirtualization=false
hardwarePerformanceCounters=false
telemetry=false
virtio=false
virtio9p=false
virtiofs=false
hostFileSystemAccess=false
loadKernelModules=false
loadDefaultKernelModules=false
memory=128MB
swap=0
processors=1
kernelCommandLine=swiotlb=64 hv_netvsc.ring_size=64 hv_storvsc.storvsc_max_hw_queues=1 mitigations=off page_reporting.page_reporting_order=0

[experimental]
autoMemoryReclaim=dropcache
"@
    Write-Utf8NoBom -Path $wslCfgPath -Text $wslCfgText -UnixLF
}

# 8. Import/refresh WSL2 distro 'bbr-xray'
Write-Host "`n[WSL2] Setting up 'bbr-xray' micro-distro ..." -ForegroundColor Cyan
$rootfsDir = Join-Path $InstallDir "rootfs"
$hasBbr = @(Get-WslDistros) -contains "bbr-xray"
if ($hasBbr) {
    Write-Host "  Stopping & replacing existing 'bbr-xray' distro..." -ForegroundColor DarkGray
    $null = Invoke-WslRaw -Arguments "--terminate bbr-xray"
    $null = Invoke-WslRaw -Arguments "--unregister bbr-xray"
}
if ($Mode -eq "nano") {
    $null = Invoke-WslRaw -Arguments "--shutdown"
    Start-Sleep -Seconds 2
}
New-Item -ItemType Directory -Force -Path $rootfsDir | Out-Null
$imp = Invoke-WslRaw -Arguments "--import bbr-xray `"$rootfsDir`" `"$rootfsTar`" --version 2"
if ($imp.ExitCode -ne 0) {
    throw "wsl --import bbr-xray failed (exit $($imp.ExitCode)): $($imp.StdOut) $($imp.StdErr)"
}

# Push files cleanly without UTF-8 BOM and self-verify ELF execution
Push-FileToWsl -Distro "bbr-xray" -LocalPath $xrayBin -RemotePath "/usr/local/bin/xray-nano" -Chmod "0755"
Push-FileToWsl -Distro "bbr-xray" -LocalPath $cfgFile -RemotePath "/etc/xray-nano.json" -Chmod "0644" -UnixLF
Push-FileToWsl -Distro "bbr-xray" -LocalPath (Join-Path $InstallDir "start-bbr-xray.sh") -RemotePath "/usr/local/bin/start-bbr-xray.sh" -Chmod "0755" -UnixLF
$verChk = Invoke-WslRaw -Arguments "-d bbr-xray -u root -- /usr/local/bin/xray-nano -version"
if ($verChk.ExitCode -ne 0) {
    throw "xray-nano verification inside WSL failed: $($verChk.StdOut) $($verChk.StdErr)"
}
Write-Host "  Verified binary inside WSL2: $($verChk.StdOut.Trim())" -ForegroundColor DarkGreen

# 9. Create hidden VBS launcher + Windows Scheduled Task (AtLogOn, Priority=3, Auto-Restart)
Write-Host "`n[Autostart] Registering Windows Scheduled Task 'Xray-BBR-Nano' ..." -ForegroundColor Cyan
$vbsPath = Join-Path $InstallDir "start-hidden.vbs"
$boostPath = Join-Path $InstallDir "boost-prio.ps1"
$vbsText = @"
Set WshShell = CreateObject("WScript.Shell")
WshShell.Run "wsl.exe -d bbr-xray -- /usr/local/bin/start-bbr-xray.sh", 0, False
WScript.Sleep 6000
WshShell.Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File ""$boostPath""", 0, False
"@
Write-Utf8NoBom -Path $vbsPath -Text $vbsText

$taskName = "Xray-BBR-Nano"
Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
$action   = New-ScheduledTaskAction -Execute "wscript.exe" -Argument "`"$vbsPath`""
$trigger  = New-ScheduledTaskTrigger -AtLogOn
$principal = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType Interactive -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -ExecutionTimeLimit (New-TimeSpan -Seconds 0) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) `
    -Priority 3 -MultipleInstances IgnoreNew
Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null

# 9.5. Add persistent /32 Windows host route for VPS IP so VPN TUN adapters (v2rayN/Happ/Hiddify/sing-box)
# NEVER hijack WSL2 WinNAT packets back into 127.0.0.1:10810 (prevents infinite TUN routing loop!)
Write-Host "`n[Routing] Pinning direct /32 bypass route for VPS $($parsed.RemoteIP) (anti-TUN-loop) ..." -ForegroundColor Cyan
Ensure-VpsDirectRoute -TargetIP $parsed.RemoteIP

# 10. Optional Windows low-latency network registry tweak (FACEIT-safe, no drivers)
if (-not $SkipNetworkTweaks) {
    try {
        $mmPath = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile"
        Set-ItemProperty -Path $mmPath -Name "NetworkThrottlingIndex" -Type DWord -Value 0xffffffff -Force
        Set-ItemProperty -Path $mmPath -Name "SystemResponsiveness" -Type DWord -Value 10 -Force
        Write-Host "  Applied Windows NetworkThrottlingIndex=0xffffffff & SystemResponsiveness=10 (active after reboot)" -ForegroundColor DarkGreen
    } catch {
        Write-Warning "Could not apply Multimedia SystemProfile registry tweak: $_"
    }
}

# 11. Start now & verify live listener (with automatic netsh portproxy fallback if wslrelay is inactive!)
Write-Host "`n[Start] Launching Xray-BBR-Nano ..." -ForegroundColor Cyan
Start-ScheduledTask -TaskName $taskName

function Test-LocalPortOpen([int]$Port) {
    try {
        $tcp = New-Object System.Net.Sockets.TcpClient
        $ar = $tcp.BeginConnect("127.0.0.1", $Port, $null, $null)
        $ok = ($ar.AsyncWaitHandle.WaitOne(350) -and $tcp.Connected)
        $tcp.Close()
        return $ok
    } catch { return $false }
}

$ready = $false
for ($i = 0; $i -lt 10; $i++) {
    Start-Sleep -Milliseconds 600
    if (Test-LocalPortOpen -Port $LocalPort) { $ready = $true; break }
}

# Fallback: if WSL2 wslrelay.exe did not bind 127.0.0.1:$LocalPort, bridge via Windows native portproxy -> WSL eth0 IP
if (-not $ready) {
    $ipRes = Invoke-WslRaw -Arguments "-d bbr-xray -u root -- ip -4 addr show eth0"
    $m = [regex]::Match($ipRes.StdOut, 'inet (\d+\.\d+\.\d+\.\d+)')
    if ($m.Success) {
        $wslIP = $m.Groups[1].Value
        Write-Host "  wslrelay inactive -> bridging 127.0.0.1:$LocalPort -> ${wslIP}:$LocalPort via netsh portproxy" -ForegroundColor Yellow
        & netsh.exe interface portproxy delete v4tov4 listenaddress=127.0.0.1 listenport=$LocalPort 2>$null | Out-Null
        & netsh.exe interface portproxy add v4tov4 listenaddress=127.0.0.1 listenport=$LocalPort connectaddress=$wslIP connectport=$LocalPort 2>$null | Out-Null
        Start-Sleep -Milliseconds 500
        $ready = Test-LocalPortOpen -Port $LocalPort
    }
}

if (-not $ready) {
    Write-Warning "127.0.0.1:$LocalPort did not respond. Run: powershell -File `"$InstallDir\xray-bbr-ctl.ps1`" doctor"
} else {
    Start-Sleep -Seconds 2
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $boostPath
    $vmmem = Get-Process vmmemWSL -ErrorAction SilentlyContinue
    $ramStr = if ($vmmem) { "$([math]::Round($vmmem.WorkingSet64/1MB,1)) MB" } else { "n/a" }
    Write-Host "  READY! 127.0.0.1:$LocalPort is live | vmmemWSL RAM: $ramStr" -ForegroundColor Green
}

# 12. Generate ready-to-import v2rayN / NekoRay / Hiddify / Happ key (type=tcp is universal across Xray & sing-box!) & copy to clipboard
$cleanName = [System.Uri]::EscapeDataString("BBR-Nano-$($parsed.Remark)")
$localUri = "vless://${localUUID}@127.0.0.1:${LocalPort}?encryption=none&security=none&type=tcp#${cleanName}"
try { Set-Clipboard -Value $localUri } catch {}

Write-Host ""
Write-Host "  ============================================================" -ForegroundColor Green
Write-Host "   INSTALLATION COMPLETE!" -ForegroundColor White
Write-Host "  ============================================================" -ForegroundColor Green
Write-Host ""
Write-Host "  Your local v2rayN / Hiddify / NekoRay key (COPIED TO CLIPBOARD!):" -ForegroundColor Cyan
Write-Host "  $localUri" -ForegroundColor Yellow
Write-Host ""
Write-Host "  Next steps:" -ForegroundColor White
Write-Host "   1. Open v2rayN -> press Ctrl+V to import the profile -> set it as Active." -ForegroundColor Gray
Write-Host "   2. Manage anytime:  powershell -File `"$InstallDir\xray-bbr-ctl.ps1`"" -ForegroundColor Gray
Write-Host "   3. (Optional) Tune your Linux VPS too for 99.9% instant ACKs & zero UDP drops:" -ForegroundColor Gray
Write-Host "      curl -fsSL https://raw.githubusercontent.com/$Repo/main/vps/tune-vps.sh | sudo bash" -ForegroundColor DarkCyan
Write-Host ""
