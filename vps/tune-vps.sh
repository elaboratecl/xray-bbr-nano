#!/usr/bin/env bash
# Companion real-time Linux VPS tuner for xray-bbr-nano (3x-ui / Xray REALITY servers)
# Eliminates VPS Delayed ACK (+20-40ms tax), UdpRcvbufErrors, swap stutter, and prioritizes
# Discord Voice/1440p60/Games UDP in tc fq Band 0 + DSCP EF.
# Safe for multi-user VPS: does NOT restart x-ui or drop active connections!
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
    echo "Please run as root (sudo bash tune-vps.sh)"
    exit 1
fi

# Ensure kernel modules for BBR and FQ are loaded if built as modules
modprobe tcp_bbr 2>/dev/null || true
modprobe sch_fq 2>/dev/null || true

echo "=== 1. Writing /etc/sysctl.d/99-xray-bbr-nano.conf ==="
cat > /etc/sysctl.d/99-xray-bbr-nano.conf << 'EOF'
# xray-bbr-nano real-time BBRv1 + UDP jitter tuning
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr

# Eliminate UdpRcvbufErrors during screen shares / gaming / multi-client load
net.core.rmem_default = 2097152
net.core.wmem_default = 2097152
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.ipv4.udp_rmem_min = 65536
net.ipv4.udp_wmem_min = 65536

# Low-latency TCP tuning (prevents Nagle/autocork coalescing & stops TSPU packet reordering from causing false retransmits!)
net.ipv4.tcp_rmem = 4096 262144 16777216
net.ipv4.tcp_wmem = 4096 262144 16777216
net.ipv4.tcp_notsent_lowat = 65536
net.ipv4.tcp_autocorking = 0
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_thin_linear_timeouts = 1
net.ipv4.tcp_recovery = 1
net.ipv4.tcp_frto = 2
net.ipv4.tcp_reordering = 30
net.ipv4.tcp_max_reordering = 300
net.ipv4.tcp_sack = 1
net.ipv4.tcp_dsack = 1
net.ipv4.tcp_ecn = 0
net.ipv4.tcp_base_mss = 1388
net.core.netdev_budget = 600
net.core.netdev_budget_usecs = 4000
net.core.netdev_max_backlog = 8192

# Keep Xray resident in RAM (avoid swap latency spikes)
vm.swappiness = 1
EOF
# Apply ONLY our file (ignore any unrelated broken keys in other /etc/sysctl.d files or older kernels)
sysctl -e -p /etc/sysctl.d/99-xray-bbr-nano.conf >/dev/null || true

echo "=== 2. Installing persistent quickack 1 + tc fq (12mbit) + DSCP EF service ==="
cat > /usr/local/sbin/vps-realtime-net.sh << 'EOF'
#!/bin/sh
DEF=$(ip -o -4 route show default | head -n 1)
IF=$(printf '%s\n' "$DEF" | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
GW=$(printf '%s\n' "$DEF" | awk '{for(i=1;i<=NF;i++) if($i=="via"){print $(i+1); exit}}')
[ -n "$IF" ] || exit 0
if [ -n "$GW" ]; then
    ip route replace default via "$GW" dev "$IF" onlink initcwnd 32 initrwnd 64 quickack 1 2>/dev/null || \
      ip route replace default via "$GW" dev "$IF" quickack 1 2>/dev/null || true
else
    ip route replace default dev "$IF" initcwnd 32 initrwnd 64 quickack 1 2>/dev/null || \
      ip route replace default dev "$IF" quickack 1 2>/dev/null || true
fi
tc qdisc replace dev "$IF" root fq limit 40000 flow_limit 2000 buckets 2048 quantum 1514 initial_quantum 15140 low_rate_threshold 12mbit 2>/dev/null || true
if command -v iptables >/dev/null 2>&1; then
    iptables -t mangle -C OUTPUT -p udp ! --dport 443 -j DSCP --set-dscp-class EF 2>/dev/null || \
      iptables -t mangle -A OUTPUT -p udp ! --dport 443 -j DSCP --set-dscp-class EF 2>/dev/null || true
fi
EOF
chmod 0755 /usr/local/sbin/vps-realtime-net.sh
/usr/local/sbin/vps-realtime-net.sh

cat > /etc/systemd/system/vps-realtime-net.service << 'EOF'
[Unit]
Description=xray-bbr-nano VPS Real-Time Network Tuning (quickack + fq + DSCP EF)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/vps-realtime-net.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
if command -v systemctl >/dev/null 2>&1; then
    systemctl daemon-reload
    systemctl enable vps-realtime-net.service >/dev/null 2>&1 || true
fi

echo "=== 3. Boosting x-ui / xray priority (live, no restart!) ==="
if command -v systemctl >/dev/null 2>&1 && systemctl list-unit-files | grep -q '^x-ui\.service'; then
    mkdir -p /etc/systemd/system/x-ui.service.d
    cat > /etc/systemd/system/x-ui.service.d/20-realtime-priority.conf << 'EOF'
[Service]
Nice=-10
IOSchedulingClass=best-effort
IOSchedulingPriority=0
MemorySwapMax=0
EOF
    systemctl daemon-reload
fi
for p in $(pgrep -x 'xray-linux-amd6' 2>/dev/null || true) $(pgrep -x 'xray-linux-arm6' 2>/dev/null || true) $(pgrep -x 'xray' 2>/dev/null || true) $(pgrep -x 'x-ui' 2>/dev/null || true); do
    renice -n -10 -p "$p" >/dev/null 2>&1 || true
done

echo "=== DONE! Verified live VPS network state ==="
DEF=$(ip -o -4 route show default | head -n 1)
IF=$(printf '%s\n' "$DEF" | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
ip route show default
[ -n "$IF" ] && tc qdisc show dev "$IF" || true
sysctl net.ipv4.tcp_congestion_control net.core.rmem_default net.ipv4.tcp_notsent_lowat 2>/dev/null || true
