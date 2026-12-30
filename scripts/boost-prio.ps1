foreach ($name in @('vmmemWSL', 'wslrelay', 'xray', 'v2rayN')) {
    Get-Process -Name $name -ErrorAction SilentlyContinue | ForEach-Object {
        try { $_.PriorityClass = 'AboveNormal' } catch {}
    }
}

# Re-assert /32 direct host route for VPS IP & portproxy fallback after every boot
try {
    $cfgPath = Join-Path (Split-Path -Parent $PSCommandPath) "xray-nano.json"
    if (Test-Path $cfgPath) {
        $cfg = Get-Content $cfgPath -Raw | ConvertFrom-Json
        $ip = $cfg.remoteIP
        if ($ip -and [System.Net.IPAddress]::TryParse($ip, [ref]$null)) {
            $phys = Get-NetRoute -DestinationPrefix "0.0.0.0/0" -AddressFamily IPv4 -ErrorAction SilentlyContinue |
                Where-Object {
                    $_.NextHop -and $_.NextHop -ne "0.0.0.0" -and
                    $_.InterfaceAlias -notmatch 'xray_tun|sing|wintun|tun|clash|mihomo|vEthernet|WireGuard|Tailscale|ZeroTier'
                } | Sort-Object RouteMetric, InterfaceMetric | Select-Object -First 1
            if ($phys) {
                $existing = Get-NetRoute -DestinationPrefix "$ip/32" -AddressFamily IPv4 -ErrorAction SilentlyContinue | Select-Object -First 1
                if (-not $existing -or $existing.NextHop -ne $phys.NextHop -or $existing.InterfaceIndex -ne $phys.InterfaceIndex) {
                    & route.exe delete $ip 2>$null | Out-Null
                    & route.exe -p add $ip mask 255.255.255.255 $phys.NextHop metric 1 if $phys.InterfaceIndex 2>$null | Out-Null
                }
            }
        }

        # Auto-refresh netsh portproxy if WSL2 wslrelay.exe is not forwarding 127.0.0.1:$port
        $port = [int](($cfg.localListen -split ':')[-1])
        if ($port -gt 0) {
            $hasRelay = Get-Process wslrelay -ErrorAction SilentlyContinue
            $portOpen = $false
            try {
                $tcp = New-Object System.Net.Sockets.TcpClient
                $ar = $tcp.BeginConnect("127.0.0.1", $port, $null, $null)
                $portOpen = ($ar.AsyncWaitHandle.WaitOne(300) -and $tcp.Connected)
                $tcp.Close()
            } catch {}
            if (-not $hasRelay -or -not $portOpen) {
                $out = (& wsl.exe -d bbr-xray -u root -- ip -4 addr show eth0 2>$null) -join " "
                $m = [regex]::Match($out, 'inet (\d+\.\d+\.\d+\.\d+)')
                if ($m.Success) {
                    $wslIP = $m.Groups[1].Value
                    & netsh.exe interface portproxy delete v4tov4 listenaddress=127.0.0.1 listenport=$port 2>$null | Out-Null
                    & netsh.exe interface portproxy add v4tov4 listenaddress=127.0.0.1 listenport=$port connectaddress=$wslIP connectport=$port 2>$null | Out-Null
                }
            }
        }
    }
} catch {}

