foreach ($name in @('vmmemWSL', 'wslrelay', 'xray', 'v2rayN')) {
    Get-Process -Name $name -ErrorAction SilentlyContinue | ForEach-Object {
        try { $_.PriorityClass = 'AboveNormal' } catch {}
    }
}

# Re-assert /32 direct host route for VPS IP in case DHCP/Wi-Fi gateway changed after boot (prevents TUN loop)
try {
    $cfgPath = Join-Path (Split-Path -Parent $PSCommandPath) "xray-nano.json"
    if (Test-Path $cfgPath) {
        $ip = (Get-Content $cfgPath -Raw | ConvertFrom-Json).remoteIP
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
    }
} catch {}

