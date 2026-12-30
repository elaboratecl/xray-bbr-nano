#!/bin/sh
# xray-bbr-nano WSL2 launcher: sets exact Path MTU, quickack 1, tc fq 12mbit, and runs xray-nano

CFG="/etc/xray-nano.json"

# Extract configured MTU from JSON without requiring jq/python (defaults to 1460)
MTU=$(sed -n 's/.*"mtu"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$CFG" 2>/dev/null | head -n 1)
case "$MTU" in
    ''|*[!0-9]*) MTU=1460 ;;
esac
[ "$MTU" -lt 1280 ] && MTU=1280
[ "$MTU" -gt 1500 ] && MTU=1500

BASE_MSS=$((MTU - 72))
FQ_QUANTUM=$((MTU + 14))
FQ_INIT_QUANTUM=$((FQ_QUANTUM * 10))

# Exact Path MTU avoids silent WinNAT PMTU blackholes when ICMP Frag Needed is dropped
ip link set dev eth0 mtu "$MTU" 2>/dev/null || true
echo "$BASE_MSS" > /proc/sys/net/ipv4/tcp_base_mss 2>/dev/null || true
echo 0 > /proc/sys/net/ipv4/tcp_mtu_probing 2>/dev/null || true

# Disable Delayed ACK on eth0 default route (eliminates +20-40ms ato tax on Discord/game UDP-over-TCP)
set -- $(ip route show default)
GW="$3"
if [ -n "$GW" ]; then
    ip route replace default via "$GW" dev eth0 onlink quickack 1 2>/dev/null || true
fi

# Replace default qdisc with fq (BBR pacing + 12mbit low_rate_threshold for Discord 1440p60/voice/games Band 0)
tc qdisc replace dev eth0 root fq limit 12000 flow_limit 4000 quantum "$FQ_QUANTUM" initial_quantum "$FQ_INIT_QUANTUM" low_rate_threshold 12mbit 2>/dev/null || true

killall xray xray-mini xray-nano 2>/dev/null || true
exec nice -n -10 /usr/local/bin/xray-nano -c "$CFG" >/dev/null 2>&1
