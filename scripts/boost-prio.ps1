foreach ($name in @('vmmemWSL', 'wslrelay', 'xray', 'v2rayN')) {
    Get-Process -Name $name -ErrorAction SilentlyContinue | ForEach-Object {
        try { $_.PriorityClass = 'AboveNormal' } catch {}
    }
}

# Re-assert /32 direct host routes (Primary + all Backups) & refresh netsh portproxy (10810 + Web UI 10811) after boot
try {
    $baseDir = if ($PSCommandPath) { Split-Path -Parent $PSCommandPath } else { "C:\xray-bbr-nano" }
    $cfgPath = Join-Path $baseDir "xray-nano.json"
    if (Test-Path $cfgPath) {
        $cfg = Get-Content $cfgPath -Raw | ConvertFrom-Json

        # Collect Primary IP + all Backup IPs so Multi-VPS Failover never hits VPN TUN loops!
        $targetIPs = @()
        if ($cfg.remoteIP -and [System.Net.IPAddress]::TryParse($cfg.remoteIP, [ref]$null)) {
            $targetIPs += $cfg.remoteIP
        }
        if ($cfg.PSObject.Properties.Name -contains "backups" -and $cfg.backups) {
            foreach ($b in $cfg.backups) {
                if ($b.remoteIP -and [System.Net.IPAddress]::TryParse($b.remoteIP, [ref]$null) -and ($targetIPs -notcontains $b.remoteIP)) {
                    $targetIPs += $b.remoteIP
                }
            }
        }

        if ($targetIPs.Count -gt 0) {
            $badPattern = 'xray_tun|sing|wintun|wireguard|tap-|tun\b|clash|mihomo|vethernet|hyper-v|radmin|hamachi|tailscale|zerotier|vmware|virtualbox|loopback|cloudflare|warp|amnezia|openvpn|nekobox|happ|hiddify|proton|nordlynx|adguard|kaspersky|outline|v2ray|flclash|vpn'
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
            $phys = $pool | Sort-Object RouteMetric, InterfaceMetric | Select-Object -First 1
            if ($phys) {
                foreach ($ip in $targetIPs) {
                    $existing = Get-NetRoute -DestinationPrefix "$ip/32" -AddressFamily IPv4 -ErrorAction SilentlyContinue | Select-Object -First 1
                    if (-not $existing -or $existing.NextHop -ne $phys.NextHop -or $existing.InterfaceIndex -ne $phys.InterfaceIndex) {
                        & route.exe delete $ip 2>$null | Out-Null
                        & route.exe -p add $ip mask 255.255.255.255 $phys.NextHop metric 1 if $phys.InterfaceIndex 2>$null | Out-Null
                    }
                }
            }
        }

        # Sync netsh portproxy for BOTH localListen (10810) and webListen (10811) if wslrelay is inactive or rules already exist
        $ports = @()
        $mainPort = [int](($cfg.localListen -split ':')[-1])
        if ($mainPort -gt 0) { $ports += $mainPort }
        $webPort = 10811
        if ($cfg.PSObject.Properties.Name -contains "webListen") {
            if ($cfg.webListen -in @("off", "none")) { $webPort = 0 }
            elseif ($cfg.webListen) {
                $wp = ($cfg.webListen -split ':')[-1]
                if ($wp -match '^\d+$') { $webPort = [int]$wp }
            }
        }
        if ($webPort -gt 0 -and ($ports -notcontains $webPort)) { $ports += $webPort }

        $ppOut = (& netsh.exe interface portproxy show v4tov4 2>$null) -join "`n"
        $wslIP = ""
        $getWslIP = {
            if ($wslIP) { return $wslIP }
            for ($try = 0; $try -lt 10; $try++) {
                $out = (& wsl.exe -d bbr-xray -u root -- ip -4 addr show eth0 2>$null) -join " "
                $m = [regex]::Match($out, 'inet (\d+\.\d+\.\d+\.\d+)')
                if ($m.Success) { $wslIP = $m.Groups[1].Value; return $wslIP }
                Start-Sleep -Seconds 1
            }
            return ""
        }

        foreach ($port in $ports) {
            $ppMatch = [regex]::Match($ppOut, "127\.0\.0\.1\s+$port\s+(\d+\.\d+\.\d+\.\d+)\s+$port")
            $hasPortProxy = $ppMatch.Success
            $curProxyTarget = if ($hasPortProxy) { $ppMatch.Groups[1].Value } else { "" }

            $portOpen = $false
            if (-not $hasPortProxy) {
                $tries = if ($port -eq $mainPort) { 10 } else { 3 }
                for ($w = 0; $w -lt $tries; $w++) {
                    try {
                        $tcp = New-Object System.Net.Sockets.TcpClient
                        $ar = $tcp.BeginConnect("127.0.0.1", $port, $null, $null)
                        $ok = ($ar.AsyncWaitHandle.WaitOne(300) -and $tcp.Connected)
                        $tcp.Close()
                        if ($ok) { $portOpen = $true; break }
                    } catch {}
                    Start-Sleep -Milliseconds 450
                }
            }

            if ($hasPortProxy -or -not $portOpen) {
                $ipNow = & $getWslIP
                if ($ipNow -and ($ipNow -ne $curProxyTarget)) {
                    $svc = Get-Service -Name "iphlpsvc" -ErrorAction SilentlyContinue
                    if ($svc -and $svc.Status -ne "Running") {
                        Set-Service -Name "iphlpsvc" -StartupType Automatic -ErrorAction SilentlyContinue
                        Start-Service -Name "iphlpsvc" -ErrorAction SilentlyContinue
                    }
                    & netsh.exe interface portproxy delete v4tov4 listenaddress=127.0.0.1 listenport=$port 2>$null | Out-Null
                    & netsh.exe interface portproxy add v4tov4 listenaddress=127.0.0.1 listenport=$port connectaddress=$ipNow connectport=$port 2>$null | Out-Null
                }
            }
        }
    }
} catch {}
