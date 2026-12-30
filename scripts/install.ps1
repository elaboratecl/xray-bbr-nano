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
    [switch]$SkipNetworkTweaks,
    [switch]$PauseOnExit
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"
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

function Test-SamePath {
    param([string]$A, [string]$B)
    if (-not $A -or -not $B) { return $false }
    try {
        $fa = [System.IO.Path]::GetFullPath($A).TrimEnd('\')
        $fb = [System.IO.Path]::GetFullPath($B).TrimEnd('\')
        return ($fa -ieq $fb)
    } catch { return $false }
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
        if (-not $t) { continue }
        # Skip localized "no installed distributions" / URL / help lines in ANY Windows language
        if ($t -match 'http|aka\.ms|--install|[:/\\]|[\.\!\?]$' -or (($t -split '\s+').Count -gt 2)) { continue }
        $list += $t
    }
    return $list
}

function Ensure-Wsl2Installed {
    $wslCmd = Get-Command wsl.exe -ErrorAction SilentlyContinue
    if (-not $wslCmd) {
        Write-Host "[ERROR] wsl.exe not found. Windows 10 2004+ / Windows 11 x64 is required." -ForegroundColor Red
        return 1
    }
    $st = Invoke-WslRaw -Arguments "--status"
    $combined = ($st.StdOut + "`n" + $st.StdErr)
    $notInstalled = ($st.ExitCode -ne 0) -or ($combined -match 'is not installed|wsl\.exe --install|0x8007019e|0x80370102|HCS_E_HYPERV')
    if ($notInstalled) {
        Write-Host "[!] WSL2 / Virtual Machine Platform is not ready on this PC yet." -ForegroundColor Yellow
        $ans = Read-Host "Install WSL2 automatically right now (wsl --install --no-distribution)? [Y/n]"
        if ($ans.Trim() -match '^(n|N)') {
            Write-Host "  Run manually as Admin:  wsl --install --no-distribution" -ForegroundColor Gray
            Write-Host "  Enable Virtualization (SVM / Intel VT-x) in BIOS, reboot, and re-run." -ForegroundColor Gray
            return 1
        }
        Write-Host "  Installing WSL2 (this may take 1-2 minutes)..." -ForegroundColor Cyan
        & wsl.exe --install --no-distribution
        Write-Host ""
        Write-Host "  [OK] WSL2 installation triggered!" -ForegroundColor Green
        Write-Host "  Please REBOOT Windows now (ensure SVM Mode / Intel VT-x is Enabled in BIOS)," -ForegroundColor Yellow
        Write-Host "  then run this installer again." -ForegroundColor Yellow
        return 0
    }
    $null = Invoke-WslRaw -Arguments "--set-default-version 2"
    return -1
}

function Get-PhysicalDefaultRoute {
    $badPattern = 'xray_tun|sing|wintun|wireguard|tap-|tun\b|clash|mihomo|vethernet|hyper-v|radmin|hamachi|tailscale|zerotier|vmware|virtualbox|loopback|cloudflare|warp|amnezia|openvpn|nekobox|happ|hiddify|proton|nordlynx|adguard|kaspersky|outline|v2ray|flclash|vpn'
    $adapters = @{}
    Get-NetAdapter -ErrorAction SilentlyContinue | ForEach-Object { $adapters[$_.ifIndex] = $_ }

    $candidates = @(Get-NetRoute -DestinationPrefix "0.0.0.0/0" -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object {
            if (-not $_.NextHop -or $_.NextHop -eq "0.0.0.0") { return $false }
            if ($_.InterfaceAlias -match $badPattern) { return $false }
            $ad = $adapters[$_.InterfaceIndex]
            if ($ad) {
                if ($ad.Status -ne "Up") { return $false }
                if ($ad.InterfaceDescription -match $badPattern) { return $false }
                if ($ad.Virtual -eq $true) { return $false }
            }
            return $true
        })

    # Prefer physical hardware adapters with lowest metric
    $hw = @($candidates | Where-Object { $a = $adapters[$_.InterfaceIndex]; $a -and $a.HardwareInterface })
    $pool = if ($hw.Count -gt 0) { $hw } else { $candidates }
    return ($pool | Sort-Object RouteMetric, InterfaceMetric | Select-Object -First 1)
}

function Ensure-VpsDirectRoute {
    param([string]$TargetIP)
    if (-not $TargetIP -or -not [System.Net.IPAddress]::TryParse($TargetIP, [ref]$null)) { return }
    $physRoute = Get-PhysicalDefaultRoute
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

function Ensure-PortProxyService {
    try {
        $svc = Get-Service -Name "iphlpsvc" -ErrorAction SilentlyContinue
        if ($svc -and $svc.Status -ne "Running") {
            Set-Service -Name "iphlpsvc" -StartupType Automatic -ErrorAction SilentlyContinue
            Start-Service -Name "iphlpsvc" -ErrorAction SilentlyContinue
            Start-Sleep -Milliseconds 500
        }
    } catch {}
}

function Push-FileToWsl {
    param([string]$Distro, [string]$LocalPath, [string]$RemotePath, [string]$Chmod = "0644", [switch]$UnixLF)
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

function Resolve-HostIPv4 {
    param([string]$HostOrIP)
    $ipObj = $null
    if ([System.Net.IPAddress]::TryParse($HostOrIP, [ref]$ipObj)) {
        if ($ipObj.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) {
            throw "IPv6-only VPS address '$HostOrIP' is not supported (Nano Mode disables IPv6). Use an IPv4 address."
        }
        return $ipObj.IPAddressToString
    }
    Write-Host "  Resolving $HostOrIP ..." -ForegroundColor DarkGray
    try {
        $addrs = @([System.Net.Dns]::GetHostAddresses($HostOrIP) | Where-Object { $_.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork })
    } catch {
        throw "DNS resolution failed for '$HostOrIP': $($_.Exception.Message)"
    }
    if ($addrs.Count -eq 0) {
        throw "Host '$HostOrIP' has no IPv4 (A) record."
    }
    return $addrs[0].IPAddressToString
}

function Parse-VlessUri {
    param([string]$Raw)
    # Strip newlines, zero-width spaces / BOM / NBSP from chat/web copy-paste, and outer quotes
    $Raw = ($Raw -replace '[\r\n\u200B\u200C\u200D\uFEFF\u00A0]+', '').Trim().Trim('"', "'", '<', '>')
    if (-not $Raw.StartsWith("vless://", [System.StringComparison]::OrdinalIgnoreCase)) {
        if ($Raw -match '^[^:@/\s]+@[^/\s]+') {
            $Raw = "vless://" + $Raw
        } else {
            throw "URI must start with vless://"
        }
    }

    # Split #fragment BEFORE [System.Uri] so emojis/spaces/brackets in remark never crash Uri parser
    $remark = "BBR-Nano"
    $hashIdx = $Raw.IndexOf('#')
    if ($hashIdx -ge 0) {
        $rawFrag = $Raw.Substring($hashIdx + 1)
        $Raw = $Raw.Substring(0, $hashIdx)
        if ($rawFrag) {
            try { $remark = [System.Uri]::UnescapeDataString($rawFrag).Trim() } catch { $remark = $rawFrag.Trim() }
        }
    }

    try {
        $uri = [System.Uri]$Raw
    } catch {
        throw "Malformed vless:// link: $($_.Exception.Message)"
    }

    $uuid = ""
    if ($uri.UserInfo) {
        try { $uuid = [System.Uri]::UnescapeDataString($uri.UserInfo) } catch { $uuid = $uri.UserInfo }
    }
    $hostAddr = $uri.Host
    $port = if ($uri.Port -gt 0) { $uri.Port } else { 443 }

    $q = @{}
    $qStr = $uri.Query.TrimStart('?')
    foreach ($pair in ($qStr -split '&')) {
        if ($pair -match '^([^=]+)=(.*)$') {
            $k = try { [System.Uri]::UnescapeDataString($matches[1]).ToLowerInvariant() } catch { $matches[1].ToLowerInvariant() }
            $v = try { [System.Uri]::UnescapeDataString($matches[2]) } catch { $matches[2] }
            $q[$k] = $v
        }
    }

    $sec = if ($q.ContainsKey("security")) { $q["security"].ToLowerInvariant() } else { "" }
    if ($sec -ne "reality") {
        throw "Only VLESS + REALITY links are supported (found security='$sec')."
    }
    $netType = if ($q.ContainsKey("type")) { $q["type"].ToLowerInvariant() } else { "tcp" }
    if ($netType -and $netType -notin @("tcp", "raw")) {
        throw "Only TCP/RAW transport is supported by xray-nano (found type='$netType')."
    }
    $enc = if ($q.ContainsKey("encryption")) { $q["encryption"].ToLowerInvariant() } else { "none" }
    if ($enc -and $enc -ne "none") {
        throw "Only encryption=none is supported (found encryption='$enc')."
    }

    $sni  = $q["sni"]
    $pbk  = $q["pbk"]
    $sid  = if ($q.ContainsKey("sid")) { $q["sid"] } else { "" }
    $spx  = if ($q.ContainsKey("spx") -and $q["spx"]) { $q["spx"] } else { "/" }
    $fp   = if ($q.ContainsKey("fp") -and $q["fp"]) { $q["fp"] } else { "firefox" }
    $flow = if ($q.ContainsKey("flow")) { $q["flow"] } else { "" }

    if (-not $uuid -or -not $hostAddr -or -not $sni -or -not $pbk) {
        throw "Incomplete vless:// link (requires id/uuid, host, sni, pbk)."
    }
    # Xray-core uuid.ParseString accepts either a standard GUID (32-36 chars) OR any custom 1-30 char string (UUIDv5)
    $parsedGuid = [guid]::Empty
    if ($uuid.Length -gt 30 -and (-not [guid]::TryParse($uuid, [ref]$parsedGuid))) {
        throw "Invalid VLESS ID '$uuid' (expected 1-30 char custom string or standard 36-char UUID)."
    }
    if ($pbk -notmatch '^[A-Za-z0-9_\-+/=]{40,46}$') {
        throw "Invalid REALITY public key (pbk) '$pbk' (truncated copy/paste? Expected ~43-char Base64URL key)."
    }
    if ($sid -and ($sid -notmatch '^[0-9a-fA-F]{1,16}$' -or ($sid.Length % 2 -ne 0))) {
        throw "Invalid REALITY shortId '$sid' (must be even-length hex up to 16 chars)."
    }
    if (-not $flow) {
        Write-Warning "Link has no flow= parameter; ensure 'xtls-rprx-vision' is enabled on this client in 3x-ui."
    } elseif ($flow -ne "xtls-rprx-vision") {
        Write-Warning "Source link flow is '$flow'; xray-nano enforces 'xtls-rprx-vision'."
    }

    $resolvedIP = Resolve-HostIPv4 -HostOrIP $hostAddr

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

    $tunUp = Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object {
        $_.Status -eq "Up" -and (
            $_.Name -match 'xray_tun|sing|wintun|tun|clash|mihomo|radmin|warp|amnezia' -or
            $_.InterfaceDescription -match 'Wintun|WireGuard|TAP-Windows|Radmin|OpenVPN|Cloudflare'
        )
    }

    $rtts = @()
    $pingOut = & ping.exe -n 5 -w 1000 $TargetIP 2>&1
    foreach ($line in $pingOut) {
        if ($line -match '[=<](\d+)\s*[^\s=<0-9]+\s+TTL=') {
            $rtts += [int]$matches[1]
        }
    }

    $minRTT = if ($rtts.Count -gt 0) { ($rtts | Measure-Object -Minimum).Minimum } else { -1 }
    $isFakeLocalTun = ($minRTT -ge 0 -and $minRTT -le 3) -or ($tunUp -and $minRTT -ge 0 -and $minRTT -le 5)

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
            if (-not (Test-SamePath $src $DestPath)) {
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
    } catch {
        $ex = $_.Exception
        $inEx = $ex.InnerException
        $msg = "$($ex.Message) $($inEx.Message)"
        $isLock = ($ex -is [System.IO.IOException]) -or ($inEx -is [System.IO.IOException]) `
            -or ($ex.HResult -eq -2147024864) -or ($inEx -and $inEx.HResult -eq -2147024864) `
            -or ($msg -match 'being used by another process|cannot access the file|denied')
        if ($isLock) {
            Write-Host "  File locked ($FileName) - stopping WSL2 and retrying..." -ForegroundColor Yellow
            $null = Invoke-WslRaw -Arguments "--shutdown"
            Start-Sleep -Seconds 2
            & $doCopy
        } else {
            throw
        }
    }
    if (-not (Test-Path $DestPath) -or (Get-Item $DestPath).Length -lt 102400) {
        throw "Downloaded $FileName is missing or truncated (<100 KB). Check network / GitHub access."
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

function Test-LocalPortOpen {
    param([int]$Port)
    try {
        $tcp = New-Object System.Net.Sockets.TcpClient
        $ar = $tcp.BeginConnect("127.0.0.1", $Port, $null, $null)
        $ok = ($ar.AsyncWaitHandle.WaitOne(350) -and $tcp.Connected)
        $tcp.Close()
        return $ok
    } catch { return $false }
}

function Test-PortOwnedByOtherApp {
    param([int]$Port)
    try {
        $listeners = @(Get-NetTCPConnection -LocalAddress "127.0.0.1", "0.0.0.0" -LocalPort $Port -State Listen -ErrorAction SilentlyContinue)
        foreach ($l in $listeners) {
            $proc = Get-Process -Id $l.OwningProcess -ErrorAction SilentlyContinue
            if ($proc -and $proc.Name -notin @("wslrelay", "svchost", "Idle", "System")) {
                return "$($proc.Name) (PID $($proc.Id))"
            }
        }
    } catch {}
    return ""
}

# ======================== MAIN ========================
function Invoke-InstallerMain {
Write-Banner

if (-not (Test-IsAdmin)) {
    if ($PSCommandPath -and (Test-Path $PSCommandPath)) {
        Write-Host "Requesting Administrator privileges..." -ForegroundColor Yellow
        $argList = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "`"$PSCommandPath`"", "-PauseOnExit")
        if ($script:BoundParams.ContainsKey("InstallDir"))        { $argList += @("-InstallDir", "`"$InstallDir`"") }
        if ($script:BoundParams.ContainsKey("Repo"))              { $argList += @("-Repo", "`"$Repo`"") }
        if ($script:BoundParams.ContainsKey("VlessLink"))         { $argList += @("-VlessLink", "`"$VlessLink`"") }
        if ($script:BoundParams.ContainsKey("Mode"))              { $argList += @("-Mode", $Mode) }
        if ($script:BoundParams.ContainsKey("LocalPort"))         { $argList += @("-LocalPort", "$LocalPort") }
        if ($script:BoundParams.ContainsKey("SkipNetworkTweaks")) { $argList += "-SkipNetworkTweaks" }
        Start-Process powershell.exe -Verb RunAs -ArgumentList $argList
        return -2
    } else {
        Write-Host "[ERROR] Please run this installer from an Administrator PowerShell window!" -ForegroundColor Red
        Write-Host "  Right-click Start -> Terminal (Admin) / PowerShell (Admin), then re-run." -ForegroundColor Yellow
        return 1
    }
}

# Check & auto-install WSL2 if needed
$wslRc = Ensure-Wsl2Installed
if ($wslRc -ge 0) { return $wslRc }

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

# 1. Choose Install Directory (warn against OneDrive / non-ASCII paths which break WSL2 VHDX or .wslconfig!)
$dirPrompt = Read-Host "Install directory [Enter for $InstallDir]"
if ($dirPrompt.Trim()) { $InstallDir = $dirPrompt.Trim().Trim('"') }
if ($InstallDir -match 'OneDrive' -or $InstallDir -match '[^\x20-\x7E]') {
    Write-Host "  [!] Warning: '$InstallDir' contains OneDrive or non-ASCII characters (can lock WSL2 VHDX or break .wslconfig)." -ForegroundColor Yellow
    $useSafe = Read-Host "  Switch to safe path 'C:\xray-bbr-nano' instead? [Y/n]"
    if ($useSafe.Trim() -notmatch '^(n|N)') { $InstallDir = "C:\xray-bbr-nano" }
}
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
        Write-Host "      Nano Mode disables GUI/Docker/9p in global .wslconfig (original backup will be preserved)." -ForegroundColor Yellow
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
            Write-Host "  Server: $($cand.RemoteAddr) | SNI: $($cand.RemoteSNI) | ID: $uMask | fp: $($cand.Fingerprint)" -ForegroundColor White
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
    while (-not $parsed) {
        try {
            $rHost = (Read-Host "VPS IP or domain").Trim()
            $rPort = (Read-Host "VPS port [443]").Trim(); if (-not $rPort) { $rPort = "443" }
            $rUUID = (Read-Host "VLESS UUID or custom ID (1-30 chars)").Trim()
            $rSNI  = (Read-Host "REALITY SNI (e.g. your-domain.com)").Trim()
            $rPubK = (Read-Host "REALITY Public Key (pbk)").Trim()
            $rSID  = (Read-Host "REALITY Short ID (sid, optional)").Trim()
            $rSPX  = (Read-Host "REALITY SpiderX (spx) [/]").Trim(); if (-not $rSPX) { $rSPX = "/" }
            $rFP   = (Read-Host "uTLS Fingerprint [firefox]").Trim(); if (-not $rFP) { $rFP = "firefox" }
            if (-not $rHost -or -not $rUUID -or -not $rSNI -or -not $rPubK) {
                throw "VPS host, VLESS ID, SNI, and Public Key are all required."
            }
            if ($rPort -notmatch '^\d+$' -or [int]$rPort -lt 1 -or [int]$rPort -gt 65535) {
                throw "Invalid port '$rPort' (must be 1..65535)."
            }
            $parsedGuid = [guid]::Empty
            if ($rUUID.Length -gt 30 -and (-not [guid]::TryParse($rUUID, [ref]$parsedGuid))) {
                throw "Invalid VLESS ID '$rUUID' (expected 1-30 char custom string or standard 36-char UUID)."
            }
            if ($rPubK -notmatch '^[A-Za-z0-9_\-+/=]{40,46}$') {
                throw "Invalid REALITY Public Key (pbk) '$rPubK' (expected ~43-char Base64URL key)."
            }
            if ($rSID -and ($rSID -notmatch '^[0-9a-fA-F]{1,16}$' -or ($rSID.Length % 2 -ne 0))) {
                throw "Invalid REALITY Short ID '$rSID' (must be even-length hex up to 16 chars)."
            }
            $rIP = Resolve-HostIPv4 -HostOrIP $rHost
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
        } catch {
            Write-Host "  [!] $_ - please try again." -ForegroundColor Yellow
        }
    }
}

# Validate local port (1024..65535 & not taken by another non-WSL app like v2rayN :10808)
if ($LocalPort -lt 1024 -or $LocalPort -gt 65535) { $LocalPort = 10810 }
while ($true) {
    $portIn = (Read-Host "Local listen port on 127.0.0.1 [$LocalPort]").Trim()
    if ($portIn) {
        if ($portIn -notmatch '^\d+$' -or [int]$portIn -lt 1024 -or [int]$portIn -gt 65535) {
            Write-Host "  [!] Port must be between 1024 and 65535." -ForegroundColor Yellow
            continue
        }
        $LocalPort = [int]$portIn
    }
    $owner = Test-PortOwnedByOtherApp -Port $LocalPort
    if ($owner) {
        $nextPort = if ($LocalPort -lt 65535) { $LocalPort + 1 } else { 10810 }
        Write-Host "  [!] Port $LocalPort is already used by $owner! Pick another port (e.g. $nextPort)." -ForegroundColor Yellow
        $LocalPort = $nextPort
        continue
    }
    break
}

# Read previous config early (preserve localUUID & clean up old /32 route / old portproxy on reinstall)
$cfgFile = Join-Path $InstallDir "xray-nano.json"
$localUUID = [guid]::NewGuid().ToString()
$oldRemoteIP = ""
$oldLocalPort = 0
$oldBackups = @()
if (Test-Path $cfgFile) {
    try {
        $oldCfg = Get-Content $cfgFile -Raw | ConvertFrom-Json
        if ($oldCfg.localUUID) { $localUUID = $oldCfg.localUUID }
        if ($oldCfg.remoteIP)  { $oldRemoteIP = $oldCfg.remoteIP }
        if ($oldCfg.PSObject.Properties.Name -contains "backups" -and $oldCfg.backups) { $oldBackups = @($oldCfg.backups) }
        if ($oldCfg.localListen) {
            $pPart = ($oldCfg.localListen -split ':')[-1]
            if ($pPart -match '^\d+$') { $oldLocalPort = [int]$pPart }
        }
    } catch {}
}

# 3.5. Pin direct /32 anti-TUN-loop route BEFORE probing so active VPN TUN doesn't hijack or skew MTU/RTT probe!
Write-Host "`n[Routing] Pinning direct /32 bypass route for VPS $($parsed.RemoteIP) (anti-TUN-loop) ..." -ForegroundColor Cyan
if ($oldRemoteIP -and $oldRemoteIP -ne $parsed.RemoteIP) {
    & route.exe delete $oldRemoteIP 2>$null | Out-Null
}
Ensure-VpsDirectRoute -TargetIP $parsed.RemoteIP

# 4. Auto-probe exact Path MTU and baseline RTT (now routed directly over physical ISP!)
$probe = Measure-PathMTUAndRTT -TargetIP $parsed.RemoteIP

# 5. Download & verify release artifacts (SHA256)
Write-Host "`n[Download] Fetching reproducible release artifacts from github.com/$Repo ..." -ForegroundColor Cyan
$hashes = @{}
$sumsPath = Join-Path $InstallDir "SHA256SUMS.txt"
try {
    $localSums = if ($localBundleDir) { Join-Path $localBundleDir "SHA256SUMS.txt" } else { "" }
    if ($localSums -and (Test-Path $localSums)) {
        if (-not (Test-SamePath $localSums $sumsPath)) { Copy-Item $localSums $sumsPath -Force }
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
    $repoSrc  = if ($scriptDir) { Join-Path (Split-Path -Parent $scriptDir) $item.Rel } else { "" }
    if ($localSrc -and (Test-Path $localSrc)) {
        if (-not (Test-SamePath $localSrc $dstFile)) { Copy-Item $localSrc $dstFile -Force }
    } elseif ($repoSrc -and (Test-Path $repoSrc)) {
        if (-not (Test-SamePath $repoSrc $dstFile)) { Copy-Item $repoSrc $dstFile -Force }
    } else {
        Invoke-WebRequest -Uri "$rawBase/$($item.Rel)" -OutFile $dstFile -UseBasicParsing
    }
}

# 6. Write clean xray-nano.json (preserving localUUID read in step 3)

$cfgObj = [ordered]@{
    name              = if ($parsed.Remark) { $parsed.Remark } else { "Primary" }
    localListen       = "0.0.0.0:$LocalPort"
    webListen         = "0.0.0.0:10811"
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
    callBulkPaceMbps  = 32
    enableXUDPCarrier = $true
}
if ($oldBackups.Count -gt 0) { $cfgObj["backups"] = $oldBackups }
Write-Utf8NoBom -Path $cfgFile -Text ($cfgObj | ConvertTo-Json -Depth 6) -UnixLF

# 7. Configure .wslconfig in Nano Mode (preserve original pre-nano backup ONLY once so reinstalls never overwrite it!)
$wslCfgPath = Join-Path $env:USERPROFILE ".wslconfig"
if ($Mode -eq "nano") {
    Write-Host "`n[WSL2] Configuring ultra-slim <50 MB .wslconfig ..." -ForegroundColor Cyan
    if (Test-Path $wslCfgPath) {
        $existingWslCfg = Get-Content $wslCfgPath -Raw -ErrorAction SilentlyContinue
        if ($existingWslCfg -notmatch 'bzImage-nano') {
            $origBak = "$wslCfgPath.bak.orig"
            if (-not (Test-Path $origBak)) {
                Copy-Item $wslCfgPath $origBak -Force
                Write-Host "  Backed up original .wslconfig -> $origBak" -ForegroundColor DarkGray
            } else {
                $tsBak = "$wslCfgPath.bak.$(Get-Date -Format 'yyyyMMdd-HHmmss')"
                Copy-Item $wslCfgPath $tsBak -Force
                Write-Host "  Backed up existing .wslconfig -> $tsBak" -ForegroundColor DarkGray
            }
        }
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
& compact.exe /u "$rootfsDir" 2>$null | Out-Null
$staleVhdx = Join-Path $rootfsDir "ext4.vhdx"
if (Test-Path $staleVhdx) {
    try {
        Remove-Item $staleVhdx -Force
    } catch {
        $null = Invoke-WslRaw -Arguments "--shutdown"
        Start-Sleep -Seconds 2
        Remove-Item $staleVhdx -Force -ErrorAction SilentlyContinue
    }
}
$imp = Invoke-WslRaw -Arguments "--import bbr-xray `"$rootfsDir`" `"$rootfsTar`" --version 2"
if ($imp.ExitCode -ne 0) {
    $errAll = "$($imp.StdOut) $($imp.StdErr)"
    if ($errAll -match '0x80370102|HCS_E_HYPERV|virtualization') {
        Write-Host "`n[ERROR] Hardware Virtualization (BIOS SVM / Intel VT-x) or Virtual Machine Platform is disabled!" -ForegroundColor Red
        Write-Host "  1. Reboot into BIOS -> enable SVM Mode (AMD) or Intel VT-x / Virtualization Technology." -ForegroundColor Yellow
        Write-Host "  2. In Admin PowerShell run:  wsl --install --no-distribution  and reboot." -ForegroundColor Yellow
        return 1
    }
    throw "wsl --import bbr-xray failed (exit $($imp.ExitCode)): $errAll"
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

# 9. Create hidden VBS launcher (UTF-16LE for full Unicode InstallDir safety) + Windows Scheduled Task
Write-Host "`n[Autostart] Registering Windows Scheduled Task 'Xray-BBR-Nano' ..." -ForegroundColor Cyan
$vbsPath = Join-Path $InstallDir "start-hidden.vbs"
$boostPath = Join-Path $InstallDir "boost-prio.ps1"
$vbsText = @"
Set WshShell = CreateObject("WScript.Shell")
WshShell.Run "wsl.exe -d bbr-xray -u root -- /usr/local/bin/start-bbr-xray.sh", 0, False
WScript.Sleep 6000
WshShell.Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File ""$boostPath""", 0, False
"@
[System.IO.File]::WriteAllText($vbsPath, $vbsText, [System.Text.Encoding]::Unicode)

$taskName = "Xray-BBR-Nano"
Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
$currentUserId = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
$action    = New-ScheduledTaskAction -Execute "wscript.exe" -Argument "`"$vbsPath`""
$trigger   = New-ScheduledTaskTrigger -AtLogOn
$principal = New-ScheduledTaskPrincipal -UserId $currentUserId -LogonType Interactive -RunLevel Highest
$settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -ExecutionTimeLimit (New-TimeSpan -Seconds 0) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) `
    -Priority 3 -MultipleInstances IgnoreNew
Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null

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

# 11. Start now & verify live listener (with automatic iphlpsvc + netsh portproxy fallback if wslrelay is inactive!)
Write-Host "`n[Start] Launching Xray-BBR-Nano ..." -ForegroundColor Cyan
# Clear any stale/old portproxy rule first so wslrelay gets first chance cleanly
if ($oldLocalPort -gt 0 -and $oldLocalPort -ne $LocalPort) {
    & netsh.exe interface portproxy delete v4tov4 listenaddress=127.0.0.1 listenport=$oldLocalPort 2>$null | Out-Null
}
& netsh.exe interface portproxy delete v4tov4 listenaddress=127.0.0.1 listenport=$LocalPort 2>$null | Out-Null
Start-ScheduledTask -TaskName $taskName

$ready = $false
for ($i = 0; $i -lt 10; $i++) {
    Start-Sleep -Milliseconds 600
    if (Test-LocalPortOpen -Port $LocalPort) { $ready = $true; break }
}

if (-not $ready) {
    Ensure-PortProxyService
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
    Write-Warning "127.0.0.1:$LocalPort did not respond. Checking /tmp/xray-nano.log:"
    $logOut = Invoke-WslRaw -Arguments "-d bbr-xray -u root -- cat /tmp/xray-nano.log"
    if ($logOut.StdOut.Trim()) { Write-Host "  $($logOut.StdOut.Trim())" -ForegroundColor Yellow }
    Write-Host "  Run: powershell -ExecutionPolicy Bypass -File `"$InstallDir\xray-bbr-ctl.ps1`" doctor" -ForegroundColor Yellow
} else {
    Start-Sleep -Seconds 2
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $boostPath
    $vmmem = Get-Process vmmemWSL -ErrorAction SilentlyContinue
    $ramStr = if ($vmmem) { "$([math]::Round($vmmem.WorkingSet64/1MB,1)) MB" } else { "n/a" }
    Write-Host "  READY! 127.0.0.1:$LocalPort is live | vmmemWSL RAM: $ramStr" -ForegroundColor Green
}

# 12. Generate universal local key (type=tcp works in v2rayN, Happ, Hiddify, NekoRay, sing-box!) & copy to clipboard
$tagLabel = if (-not $parsed.Remark -or $parsed.Remark -match '^BBR-Nano') {
    if ($parsed.Remark) { $parsed.Remark } else { "BBR-Nano" }
} else {
    "BBR-Nano-$($parsed.Remark)"
}
$cleanName = [System.Uri]::EscapeDataString($tagLabel)
$localUri = "vless://${localUUID}@127.0.0.1:${LocalPort}?encryption=none&security=none&type=tcp#${cleanName}"
try { Set-Clipboard -Value $localUri } catch {}

Write-Host ""
Write-Host "  ============================================================" -ForegroundColor Green
Write-Host "   INSTALLATION COMPLETE!" -ForegroundColor White
Write-Host "  ============================================================" -ForegroundColor Green
Write-Host ""
Write-Host "  Your local v2rayN / Hiddify / Happ / NekoRay key (COPIED TO CLIPBOARD!):" -ForegroundColor Cyan
Write-Host "  $localUri" -ForegroundColor Yellow
Write-Host ""
Write-Host "  Next steps:" -ForegroundColor White
Write-Host "   1. Open v2rayN (or Happ/Hiddify) -> press Ctrl+V to import -> set it as Active." -ForegroundColor Gray
Write-Host "   2. Live Web Dashboard:  http://127.0.0.1:10811" -ForegroundColor Cyan
Write-Host "   3. Manage / Update / Bench / Add Backups:" -ForegroundColor Gray
Write-Host "      powershell -ExecutionPolicy Bypass -File `"$InstallDir\xray-bbr-ctl.ps1`"" -ForegroundColor Gray
Write-Host "   4. (Optional) Tune your Linux VPS too for 99.9% instant ACKs & zero UDP drops:" -ForegroundColor Gray
Write-Host "      curl -fsSL https://raw.githubusercontent.com/$Repo/main/vps/tune-vps.sh | sudo bash" -ForegroundColor DarkCyan
Write-Host ""
return 0
}

$script:BoundParams = $PSBoundParameters
$exitCode = 0
try {
    $exitCode = Invoke-InstallerMain
} catch {
    Write-Host "`n[ERROR] $($_.Exception.Message)" -ForegroundColor Red
    $exitCode = 1
}
if ($exitCode -eq -2) {
    # Re-elevated child process owns the UI; exit parent silently if run from file
    if ($PSCommandPath) { exit 0 }
} else {
    if ($PauseOnExit) {
        Write-Host ""
        Read-Host "Press Enter to close this window" | Out-Null
    }
    # Never call 'exit' under irm|iex ($PSCommandPath empty) or it will close the user's PowerShell window!
    if ($PSCommandPath) { exit $exitCode }
}
