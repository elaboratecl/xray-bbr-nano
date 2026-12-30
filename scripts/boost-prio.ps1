foreach ($name in @('vmmemWSL', 'wslrelay', 'xray', 'v2rayN')) {
    Get-Process -Name $name -ErrorAction SilentlyContinue | ForEach-Object {
        try { $_.PriorityClass = 'AboveNormal' } catch {}
    }
}

# Re-assert /32 direct host route for VPS IP & refresh netsh portproxy after every Windows boot / WSL IP change
try {
    $baseDir = if ($PSCommandPath) { Split-Path -Parent $PSCommandPath } else { "C:\xray-bbr-nano" }
    $cfgPath = Join-Path $baseDir "xray-nano.json"
    if (Test-Path $cfgPath) {
        $cfg = Get-Content $cfgPath -Raw | ConvertFrom-Json
        $ip = $cfg.remoteIP
        if ($ip -and [System.Net.IPAddress]::TryParse($ip, [ref]$null)) {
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
                $existing = Get-NetRoute -DestinationPrefix "$ip/32" -AddressFamily IPv4 -ErrorAction SilentlyContinue | Select-Object -First 1
                if (-not $existing -or $existing.NextHop -ne $phys.NextHop -or $existing.InterfaceIndex -ne $phys.InterfaceIndex) {
                    & route.exe delete $ip 2>$null | Out-Null
                    & route.exe -p add $ip mask 255.255.255.255 $phys.NextHop metric 1 if $phys.InterfaceIndex 2>$null | Out-Null
                }
            }
        }

        # Sync netsh portproxy:
        # 1) If a persistent portproxy rule already exists for 127.0.0.1:$port, ALWAYS update it to the live WSL eth0 IP
        #    (prevents stale WSL2 DHCP IP breakage after Windows reboot!).
        # 2) Otherwise, if 127.0.0.1:$port is not reachable (wslrelay inactive), create the portproxy rule now.
        $port = [int](($cfg.localListen -split ':')[-1])
        if ($port -gt 0) {
            $ppOut = (& netsh.exe interface portproxy show v4tov4 2>$null) -join "`n"
            $ppMatch = [regex]::Match($ppOut, "127\.0\.0\.1\s+$port\s+(\d+\.\d+\.\d+\.\d+)\s+$port")
            $hasPortProxy = $ppMatch.Success
            $curProxyTarget = if ($hasPortProxy) { $ppMatch.Groups[1].Value } else { "" }

            $portOpen = $false
            if (-not $hasPortProxy) {
                # Give wslrelay up to 5s on cold Windows boot before falling back to netsh portproxy
                for ($w = 0; $w -lt 10; $w++) {
                    try {
                        $tcp = New-Object System.Net.Sockets.TcpClient
                        $ar = $tcp.BeginConnect("127.0.0.1", $port, $null, $null)
                        $ok = ($ar.AsyncWaitHandle.WaitOne(350) -and $tcp.Connected)
                        $tcp.Close()
                        if ($ok) { $portOpen = $true; break }
                    } catch {}
                    Start-Sleep -Milliseconds 500
                }
            }

            if ($hasPortProxy -or -not $portOpen) {
                $wslIP = ""
                for ($try = 0; $try -lt 10; $try++) {
                    $out = (& wsl.exe -d bbr-xray -u root -- ip -4 addr show eth0 2>$null) -join " "
                    $m = [regex]::Match($out, 'inet (\d+\.\d+\.\d+\.\d+)')
                    if ($m.Success) { $wslIP = $m.Groups[1].Value; break }
                    Start-Sleep -Seconds 1
                }
                if ($wslIP -and ($wslIP -ne $curProxyTarget)) {
                    $svc = Get-Service -Name "iphlpsvc" -ErrorAction SilentlyContinue
                    if ($svc -and $svc.Status -ne "Running") {
                        Set-Service -Name "iphlpsvc" -StartupType Automatic -ErrorAction SilentlyContinue
                        Start-Service -Name "iphlpsvc" -ErrorAction SilentlyContinue
                    }
                    & netsh.exe interface portproxy delete v4tov4 listenaddress=127.0.0.1 listenport=$port 2>$null | Out-Null
                    & netsh.exe interface portproxy add v4tov4 listenaddress=127.0.0.1 listenport=$port connectaddress=$wslIP connectport=$port 2>$null | Out-Null
                }
            }
        }
    }
} catch {}
