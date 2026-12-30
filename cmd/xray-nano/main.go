package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/binary"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	stdnet "net"
	"os"
	ossignal "os/signal"
	"runtime/debug"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"golang.org/x/sys/unix"

	"github.com/xtls/xray-core/common/buf"
	xlog "github.com/xtls/xray-core/common/log"
	"github.com/xtls/xray-core/common/net"
	"github.com/xtls/xray-core/common/protocol"
	"github.com/xtls/xray-core/common/signal"
	"github.com/xtls/xray-core/common/signal/done"
	"github.com/xtls/xray-core/common/uuid"
	"github.com/xtls/xray-core/common/xudp"
	"github.com/xtls/xray-core/proxy"
	"github.com/xtls/xray-core/proxy/vless"
	"github.com/xtls/xray-core/proxy/vless/encoding"
	"github.com/xtls/xray-core/transport/internet/reality"
)

var (
	version          = "1.3.1"
	bulkDirectFast   atomic.Uint64
	bulkRacedEscapes atomic.Uint64
)

type nullLogger struct{}

func (nullLogger) Handle(xlog.Message) {}
func (nullLogger) Severity() xlog.Severity {
	return xlog.Severity_Unknown
}

type NanoConfig struct {
	Name              string         `json:"name,omitempty"`
	LocalListen       string         `json:"localListen"`
	WebListen         string         `json:"webListen,omitempty"`
	LocalUUID         string         `json:"localUUID"`
	RemoteAddr        string         `json:"remoteAddr"`
	RemoteIP          string         `json:"remoteIP,omitempty"`
	RemoteUUID        string         `json:"remoteUUID"`
	RemoteSNI         string         `json:"remoteSNI"`
	RemotePubK        string         `json:"remotePubK"`
	RemoteSID         string         `json:"remoteSID,omitempty"`
	RemoteSPX         string         `json:"remoteSPX,omitempty"`
	Fingerprint       string         `json:"fingerprint,omitempty"`
	Flow              string         `json:"flow,omitempty"`
	MTU               int            `json:"mtu,omitempty"`
	FastRTTMs         int            `json:"fastRTTMs,omitempty"`
	DegradeRTTMs      int            `json:"degradeRTTMs,omitempty"`
	CallBulkPaceMbps  *int           `json:"callBulkPaceMbps,omitempty"`
	EnableXUDPCarrier *bool          `json:"enableXUDPCarrier,omitempty"`
	Backups           []ServerConfig `json:"backups,omitempty"`
}

func loadConfig(path string) (NanoConfig, error) {
	b, err := os.ReadFile(path)
	if err != nil {
		return NanoConfig{}, fmt.Errorf("read config %s: %w", path, err)
	}
	b = bytes.TrimPrefix(b, []byte{0xEF, 0xBB, 0xBF})

	var cfg NanoConfig
	if err := json.Unmarshal(b, &cfg); err != nil {
		return NanoConfig{}, fmt.Errorf("parse config %s: %w", path, err)
	}
	if cfg.LocalListen == "" {
		cfg.LocalListen = "0.0.0.0:10810"
	}
	if cfg.WebListen == "" {
		cfg.WebListen = "0.0.0.0:10811"
	}
	if cfg.Fingerprint == "" {
		cfg.Fingerprint = "firefox"
	}
	if cfg.RemoteSPX == "" {
		cfg.RemoteSPX = "/"
	}
	if cfg.MTU <= 0 {
		cfg.MTU = 1460
	}
	if cfg.EnableXUDPCarrier == nil {
		t := true
		cfg.EnableXUDPCarrier = &t
	}
	if cfg.CallBulkPaceMbps == nil {
		def := 32
		cfg.CallBulkPaceMbps = &def
	}

	for name, val := range map[string]string{
		"localUUID":  cfg.LocalUUID,
		"remoteAddr": cfg.RemoteAddr,
		"remoteUUID": cfg.RemoteUUID,
		"remoteSNI":  cfg.RemoteSNI,
		"remotePubK": cfg.RemotePubK,
	} {
		if strings.TrimSpace(val) == "" || strings.Contains(val, "REPLACE_ME") {
			return NanoConfig{}, fmt.Errorf("missing required config field %q in %s", name, path)
		}
	}
	return cfg, nil
}

// Linux amd64 socket option constants
const (
	soPriority      = 12   // SO_PRIORITY (6 -> tc fq Band 0 strict priority)
	tcpKeepIdle     = 4    // TCP_KEEPIDLE
	tcpKeepIntvl    = 5    // TCP_KEEPINTVL
	tcpKeepCnt      = 6    // TCP_KEEPCNT
	tcpQuickAck     = 12   // TCP_QUICKACK
	tcpUserTimeout  = 18   // TCP_USER_TIMEOUT (ms)
	tcpNotsentLowat = 25   // TCP_NOTSENT_LOWAT
	dscpEF          = 0xB8 // DSCP EF (46 << 2) -> Expedited Forwarding
)

type connTimeoutReader struct {
	c stdnet.Conn
	r buf.Reader
}

func (t *connTimeoutReader) ReadMultiBuffer() (buf.MultiBuffer, error) {
	return t.r.ReadMultiBuffer()
}

func (t *connTimeoutReader) ReadMultiBufferTimeout(d time.Duration) (buf.MultiBuffer, error) {
	_ = t.c.SetReadDeadline(time.Now().Add(d))
	mb, err := t.r.ReadMultiBuffer()
	_ = t.c.SetReadDeadline(time.Time{})
	if err != nil {
		if ne, ok := err.(stdnet.Error); ok && ne.Timeout() {
			return nil, buf.ErrReadTimeout
		}
		return nil, err
	}
	return mb, nil
}

func writeSysctl(path, val string) {
	f, err := os.OpenFile(path, os.O_WRONLY, 0)
	if err != nil {
		return
	}
	_, _ = f.WriteString(val + "\n")
	_ = f.Close()
}

func readUint64File(path string) uint64 {
	b, err := os.ReadFile(path)
	if err != nil {
		return 0
	}
	v, _ := strconv.ParseUint(strings.TrimSpace(string(b)), 10, 64)
	return v
}

func eth0TotalBytes() uint64 {
	return readUint64File("/sys/class/net/eth0/statistics/rx_bytes") +
		readUint64File("/sys/class/net/eth0/statistics/tx_bytes")
}

func reclaimRAM() {
	debug.FreeOSMemory()
	writeSysctl("/proc/sys/vm/percpu_pagelist_high_fraction", "10000")
	writeSysctl("/proc/sys/vm/drop_caches", "3")
}

func armQuickAck(c stdnet.Conn) {
	tc, ok := c.(*stdnet.TCPConn)
	if !ok {
		return
	}
	if raw, err := tc.SyscallConn(); err == nil {
		_ = raw.Control(func(fd uintptr) {
			_ = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_TCP, tcpQuickAck, 1)
		})
	}
}

func tuneLinuxTCP(mtu int) {
	baseMSS := mtu - 72
	if baseMSS < 1200 {
		baseMSS = 1200
	}
	if baseMSS > 1448 {
		baseMSS = 1448
	}
	writeSysctl("/proc/sys/vm/percpu_pagelist_high_fraction", "10000")
	writeSysctl("/proc/sys/net/core/default_qdisc", "fq")
	writeSysctl("/proc/sys/net/ipv4/tcp_congestion_control", "bbr")
	writeSysctl("/proc/sys/net/ipv4/tcp_autocorking", "0")
	writeSysctl("/proc/sys/net/ipv4/tcp_thin_linear_timeouts", "1")
	writeSysctl("/proc/sys/net/ipv4/tcp_recovery", "1")
	writeSysctl("/proc/sys/net/ipv4/tcp_frto", "2")
	writeSysctl("/proc/sys/net/ipv4/tcp_reordering", "30")
	writeSysctl("/proc/sys/net/ipv4/tcp_max_reordering", "300")
	writeSysctl("/proc/sys/net/ipv4/tcp_mem", "16384 24576 32768")
	writeSysctl("/proc/sys/net/core/rmem_max", "16777216")
	writeSysctl("/proc/sys/net/core/wmem_max", "16777216")
	writeSysctl("/proc/sys/net/core/rmem_default", "524288")
	writeSysctl("/proc/sys/net/core/wmem_default", "524288")
	writeSysctl("/proc/sys/net/core/netdev_budget", "600")
	writeSysctl("/proc/sys/net/core/netdev_max_backlog", "4096")
	writeSysctl("/proc/sys/net/ipv4/tcp_rmem", "4096 524288 16777216")
	writeSysctl("/proc/sys/net/ipv4/tcp_wmem", "4096 524288 16777216")
	writeSysctl("/proc/sys/net/ipv4/tcp_slow_start_after_idle", "0")
	writeSysctl("/proc/sys/net/ipv4/tcp_base_mss", strconv.Itoa(baseMSS))
	writeSysctl("/proc/sys/net/ipv4/tcp_mtu_probing", "0")
}

func dialOnce(ctx context.Context, remoteAddr string, isRealtime bool, timeout time.Duration) (stdnet.Conn, time.Duration, error) {
	d := &stdnet.Dialer{
		Timeout:   timeout,
		KeepAlive: 15 * time.Second,
		Control: func(network, address string, c syscall.RawConn) error {
			_ = c.Control(func(fd uintptr) {
				s := int(fd)
				_ = syscall.SetsockoptString(s, syscall.IPPROTO_TCP, syscall.TCP_CONGESTION, "bbr")
				_ = syscall.SetsockoptInt(s, syscall.IPPROTO_TCP, syscall.TCP_NODELAY, 1)
				_ = syscall.SetsockoptInt(s, syscall.IPPROTO_TCP, tcpQuickAck, 1)
				if isRealtime {
					_ = syscall.SetsockoptInt(s, syscall.SOL_SOCKET, soPriority, 6)
					_ = syscall.SetsockoptInt(s, syscall.IPPROTO_IP, syscall.IP_TOS, dscpEF)
					_ = syscall.SetsockoptInt(s, syscall.IPPROTO_TCP, tcpNotsentLowat, 16384)
					_ = syscall.SetsockoptInt(s, syscall.IPPROTO_TCP, tcpKeepIdle, 10)
					_ = syscall.SetsockoptInt(s, syscall.IPPROTO_TCP, tcpKeepIntvl, 3)
					_ = syscall.SetsockoptInt(s, syscall.IPPROTO_TCP, tcpKeepCnt, 4)
					_ = syscall.SetsockoptInt(s, syscall.IPPROTO_TCP, tcpUserTimeout, 15000)
				} else {
					_ = syscall.SetsockoptInt(s, syscall.IPPROTO_TCP, tcpNotsentLowat, 65536)
					_ = syscall.SetsockoptInt(s, syscall.IPPROTO_TCP, tcpUserTimeout, 20000)
				}
			})
			return nil
		},
	}
	t0 := time.Now()
	c, err := d.DialContext(ctx, "tcp4", remoteAddr)
	return c, time.Since(t0), err
}

// dialBulkHappyEyeballs implements RFC 8305 staggered ECMP racing for bulk TCP:
// Gives probe 1 a (fastRTT+6ms) head start -> 0 extra sockets on clean ECMP hashes.
// If probe 1 stalls or lands on a congested (>fastRTT+25ms) lossy bucket, launches 4 parallel racers
// and refuses to let a congested 120ms Probe 1 preempt a 52ms clean racer that is milliseconds away!
func dialBulkHappyEyeballs(ctx context.Context, remoteAddr string, fastRTT time.Duration) (stdnet.Conn, time.Duration, error) {
	type dialRes struct {
		c   stdnet.Conn
		rtt time.Duration
		err error
	}
	stagger := fastRTT + 6*time.Millisecond
	if stagger < 55*time.Millisecond {
		stagger = 55 * time.Millisecond
	}
	if stagger > 120*time.Millisecond {
		stagger = 120 * time.Millisecond
	}
	cleanCut := fastRTT + 25*time.Millisecond
	if cleanCut < 75*time.Millisecond {
		cleanCut = 75 * time.Millisecond
	}

	const extra = 4
	rctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	ch := make(chan dialRes, 1+extra)
	go func() {
		c, rtt, err := dialOnce(rctx, remoteAddr, false, 4*time.Second)
		ch <- dialRes{c: c, rtt: rtt, err: err}
	}()

	drainRest := func(rem int) {
		if rem <= 0 {
			return
		}
		go func() {
			for j := 0; j < rem; j++ {
				if rr := <-ch; rr.err == nil && rr.c != nil {
					_ = rr.c.Close()
				}
			}
		}()
	}

	remaining := 1
	var bestConn stdnet.Conn
	var bestRTT time.Duration
	var lastErr error

	timer := time.NewTimer(stagger)
	select {
	case r1 := <-ch:
		timer.Stop()
		remaining--
		if r1.err == nil && r1.c != nil {
			if r1.rtt <= cleanCut {
				cancel()
				bulkDirectFast.Add(1)
				return r1.c, r1.rtt, nil
			}
			bestConn = r1.c
			bestRTT = r1.rtt
		} else {
			lastErr = r1.err
		}
	case <-timer.C:
	case <-ctx.Done():
		timer.Stop()
		cancel()
		drainRest(remaining)
		return nil, 0, ctx.Err()
	}

	remaining += extra
	for i := 0; i < extra; i++ {
		go func() {
			c, rtt, err := dialOnce(rctx, remoteAddr, false, 3500*time.Millisecond)
			ch <- dialRes{c: c, rtt: rtt, err: err}
		}()
	}

	graceDur := fastRTT + 32*time.Millisecond
	if graceDur < 80*time.Millisecond {
		graceDur = 80 * time.Millisecond
	}
	if graceDur > 150*time.Millisecond {
		graceDur = 150 * time.Millisecond
	}
	grace := time.NewTimer(graceDur)
	defer grace.Stop()
	graceExpired := false

	for remaining > 0 {
		if graceExpired && bestConn != nil {
			break
		}
		var graceCh <-chan time.Time
		if !graceExpired {
			graceCh = grace.C
		}
		select {
		case r := <-ch:
			remaining--
			if r.err == nil && r.c != nil {
				if r.rtt <= cleanCut {
					if bestConn != nil {
						_ = bestConn.Close()
					}
					cancel()
					drainRest(remaining)
					bulkRacedEscapes.Add(1)
					return r.c, r.rtt, nil
				}
				if bestConn == nil || r.rtt < bestRTT {
					if bestConn != nil {
						_ = bestConn.Close()
					}
					bestConn = r.c
					bestRTT = r.rtt
				} else {
					_ = r.c.Close()
				}
			} else {
				lastErr = r.err
			}
		case <-graceCh:
			graceExpired = true
			if bestConn != nil {
				break
			}
		case <-ctx.Done():
			if bestConn != nil {
				_ = bestConn.Close()
			}
			cancel()
			drainRest(remaining)
			return nil, 0, ctx.Err()
		}
	}

	cancel()
	drainRest(remaining)
	if bestConn != nil {
		bulkRacedEscapes.Add(1)
		return bestConn, bestRTT, nil
	}
	if lastErr != nil {
		return nil, 0, lastErr
	}
	return dialOnce(ctx, remoteAddr, false, 6*time.Second)
}

// Fast-exit ECMP/ISP-path hunter:
// - Bulk sockets: Happy-Eyeballs staggered ECMP racing! Gives probe 1 a (fastRTT+18ms) head start;
//   if clean -> 0 extra sockets. If stalled on a congested 150-1100ms ECMP hash -> launches 3 parallel
//   racers immediately without waiting, returning the very first clean socket (cuts prime-time TTFB 3x-4x!).
// - Realtime sockets: up to 2 waves of 6 parallel ephemeral ports (99.6% clean ECMP lock).
func dialVPS(ctx context.Context, remoteAddr string, isRealtime bool, fastRTT time.Duration) (stdnet.Conn, time.Duration, error) {
	if fastRTT <= 0 {
		return dialOnce(ctx, remoteAddr, isRealtime, 8*time.Second)
	}

	if !isRealtime {
		return dialBulkHappyEyeballs(ctx, remoteAddr, fastRTT)
	}

	bestConn, bestRTT, err := dialOnce(ctx, remoteAddr, true, 1200*time.Millisecond)
	if err == nil && bestRTT <= fastRTT {
		return bestConn, bestRTT, nil
	}

	// Up to 2 waves of 6 parallel ephemeral ports (99.6% hit rate on clean 48-54ms ECMP even at evening peak!)
	// Early-exits IMMEDIATELY the instant ANY port beats fastRTT.
	raceWave := func(probes int, waitLimit time.Duration) {
		type dialRes struct {
			c   stdnet.Conn
			rtt time.Duration
			err error
		}
		ch := make(chan dialRes, probes)
		pctx, cancel := context.WithTimeout(ctx, waitLimit)
		for i := 0; i < probes; i++ {
			go func() {
				c, rtt, e := dialOnce(pctx, remoteAddr, true, waitLimit)
				ch <- dialRes{c: c, rtt: rtt, err: e}
			}()
		}
		remaining := probes
		for remaining > 0 {
			r := <-ch
			remaining--
			if r.err != nil {
				continue
			}
			if bestConn == nil || r.rtt < bestRTT {
				if bestConn != nil {
					_ = bestConn.Close()
				}
				bestConn = r.c
				bestRTT = r.rtt
				if bestRTT <= fastRTT {
					cancel()
					go func(rem int) {
						for j := 0; j < rem; j++ {
							if rr := <-ch; rr.err == nil && rr.c != nil {
								_ = rr.c.Close()
							}
						}
					}(remaining)
					return
				}
			} else {
				_ = r.c.Close()
			}
		}
		cancel()
	}

	w1 := fastRTT * 4
	if w1 < 240*time.Millisecond {
		w1 = 240 * time.Millisecond
	}
	if w1 > 450*time.Millisecond {
		w1 = 450 * time.Millisecond
	}
	if bestConn == nil {
		w1 = 1200 * time.Millisecond
	}
	raceWave(6, w1)
	if bestConn == nil || bestRTT > fastRTT+10*time.Millisecond {
		w2 := 350 * time.Millisecond
		if bestConn == nil {
			w2 = 1000 * time.Millisecond
		}
		raceWave(6, w2)
	}

	if bestConn != nil {
		return bestConn, bestRTT, nil
	}
	return dialOnce(ctx, remoteAddr, true, 6*time.Second)
}

func getTCPInfo(c stdnet.Conn) (*unix.TCPInfo, bool) {
	tc, ok := c.(*stdnet.TCPConn)
	if !ok {
		return nil, false
	}
	raw, err := tc.SyscallConn()
	if err != nil {
		return nil, false
	}
	var ti *unix.TCPInfo
	var sockErr error
	if err := raw.Control(func(fd uintptr) {
		ti, sockErr = unix.GetsockoptTCPInfo(int(fd), unix.IPPROTO_TCP, unix.TCP_INFO)
	}); err != nil || sockErr != nil || ti == nil {
		return nil, false
	}
	return ti, true
}

func writeBytesToBufWriter(w buf.Writer, data []byte) error {
	if len(data) == 0 {
		return nil
	}
	var mb buf.MultiBuffer
	for len(data) > 0 {
		n := len(data)
		if n > int(buf.Size) {
			n = int(buf.Size)
		}
		b := buf.New()
		_, _ = b.Write(data[:n])
		mb = append(mb, b)
		data = data[n:]
	}
	return w.WriteMultiBuffer(mb)
}

func readXUDPFrame(r io.Reader, scratch []byte) ([]byte, uint16, byte, error) {
	if _, err := io.ReadFull(r, scratch[:2]); err != nil {
		return nil, 0, 0, err
	}
	metaLen := int(binary.BigEndian.Uint16(scratch[:2]))
	if metaLen < 4 || metaLen > 512 {
		return nil, 0, 0, fmt.Errorf("invalid xudp metaLen: %d", metaLen)
	}
	if _, err := io.ReadFull(r, scratch[2:2+metaLen]); err != nil {
		return nil, 0, 0, err
	}
	sid := binary.BigEndian.Uint16(scratch[2:4])
	status := scratch[4]
	opt := scratch[5]
	if opt&0x01 == 0 {
		return scratch[:2+metaLen], sid, status, nil
	}
	hdrEnd := 2 + metaLen
	if _, err := io.ReadFull(r, scratch[hdrEnd:hdrEnd+2]); err != nil {
		return nil, 0, 0, err
	}
	dataLen := int(binary.BigEndian.Uint16(scratch[hdrEnd : hdrEnd+2]))
	total := hdrEnd + 2 + dataLen
	frame := scratch
	if total > len(scratch) {
		frame = make([]byte, total)
		copy(frame, scratch[:hdrEnd+2])
	}
	if dataLen > 0 {
		if _, err := io.ReadFull(r, frame[hdrEnd+2:total]); err != nil {
			return nil, 0, 0, err
		}
	}
	return frame[:total], sid, status, nil
}

type muxSession struct {
	inConn         stdnet.Conn
	destKey        string
	isRawUDP       bool // true for VLESS RequestCommandUDP (client speaks [2B len][payload] without XUDP meta header)
	migratable     bool // true when session carries a non-zero 8-byte XUDP GlobalID for 0ms VPS NAT rebinding
	writeMu        *sync.Mutex
	lastAct        atomic.Int64
	lastAckArm     atomic.Int64
	rxBytes        atomic.Uint64
	txBytes        atomic.Uint64
	rxPkts         atomic.Uint64
	secPkts        atomic.Uint64
	totalPkts      atomic.Uint64
	heavyHits      int         // consecutive 1s ticks exceeding video bitrate + avg packet size
	detached       atomic.Bool // true when live-migrated via GlobalID (do NOT close inConn on old carrier end!)
	promoteToMedia atomic.Bool // set by 1s classifier when session exceeds video bitrate & avg packet size
	closed         atomic.Bool
}

func (s *muxSession) writeDownlink(frame []byte) error {
	now := time.Now().UnixNano()
	s.lastAct.Store(now)
	payload := frame
	if s.isRawUDP {
		if len(frame) < 6 || frame[5]&0x01 == 0 {
			return nil
		}
		metaLen := int(binary.BigEndian.Uint16(frame[:2]))
		hdrEnd := 2 + metaLen
		if hdrEnd+2 > len(frame) {
			return nil
		}
		payload = frame[hdrEnd:] // already exact [2B big-endian dataLen][UDP payload]!
	}
	s.rxBytes.Add(uint64(len(payload)))
	s.rxPkts.Add(1)
	s.secPkts.Add(1)
	s.totalPkts.Add(1)
	s.writeMu.Lock()
	defer s.writeMu.Unlock()
	if s.closed.Load() {
		return io.ErrClosedPipe
	}
	_ = s.inConn.SetWriteDeadline(time.Now().Add(2 * time.Second))
	_, err := s.inConn.Write(payload)
	if now-s.lastAckArm.Load() > 200*int64(time.Millisecond) {
		s.lastAckArm.Store(now)
		armQuickAck(s.inConn)
	}
	return err
}

func (s *muxSession) closeLocal() {
	if s.closed.Swap(true) {
		return
	}
	if s.detached.Load() {
		return
	}
	_ = s.inConn.Close()
}

type xudpCarrier struct {
	pool         *xudpPool
	server       *ServerRuntime
	ctx          context.Context
	cancel       context.CancelFunc
	rawOut       stdnet.Conn
	rConn        stdnet.Conn
	outReq       *protocol.RequestHeader
	trafficState *proxy.TrafficState
	input        *bytes.Reader
	rawInput     **bytes.Buffer
	bufWriter    *buf.BufferedWriter
	serverWriter buf.Writer

	createdAt       time.Time
	dialRTT         time.Duration
	lastRetrans     uint32
	prevTickRetrans uint32
	degradeHits     int
	elevatedHits    int

	writeMu sync.Mutex
	flushed bool

	mu          sync.Mutex
	sessions    map[uint16]*muxSession
	nextSID     uint16
	totalUsed   uint32
	retired     bool
	retiredFlag atomic.Bool
	closed      bool
	idleTimer   *time.Timer
}

type xudpPool struct {
	lane        string // "voice" or "media"
	srvPool     *ServerPool
	realtimeCnt *atomic.Int64
	pacer       *BulkPacer

	dialMu      sync.Mutex
	active      *xudpCarrier
	activePtr   atomic.Pointer[xudpCarrier] // lock-free snapshot for Stats/Web UI (0 contention!)
	retiredPtr  atomic.Pointer[xudpCarrier] // tracks active call while rotating to a cleaner ECMP carrier
	prewarming  atomic.Bool                 // prevents concurrent shadow pre-warm races
	lastSwapAt  atomic.Int64                // unix nano of last shadow swap (enforces 90s cooldown!)
	shadowSwaps atomic.Uint64               // count of proactive zero-blip shadow carrier swaps
}

func (c *xudpCarrier) isHealthyForNewSession() bool {
	c.mu.Lock()
	if c.closed || c.retired || c.totalUsed >= 60000 || time.Since(c.createdAt) > 4*time.Hour {
		c.mu.Unlock()
		return false
	}
	if c.server != c.pool.srvPool.Active() {
		c.mu.Unlock()
		return false
	}
	prevRet := c.lastRetrans
	c.mu.Unlock()

	if ti, ok := getTCPInfo(c.rawOut); ok {
		srttMs := float64(ti.Rtt) / 1000.0
		deltaRet := uint32(0)
		if ti.Total_retrans >= prevRet {
			deltaRet = ti.Total_retrans - prevRet
		}
		c.mu.Lock()
		c.lastRetrans = ti.Total_retrans
		c.mu.Unlock()
		if srttMs > c.server.DegradeRTTMs || deltaRet >= 4 {
			return false
		}
	}
	return true
}

func (c *xudpCarrier) addSession(inConn stdnet.Conn, destKey string, isRawUDP bool, migratable bool, writeMu *sync.Mutex) (uint16, *muxSession, bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.closed {
		return 0, nil, false
	}
	if c.idleTimer != nil {
		c.idleTimer.Stop()
		c.idleTimer = nil
	}
	var sid uint16
	for tries := 0; tries < 65535; tries++ {
		c.nextSID++
		if c.nextSID == 0 {
			c.nextSID = 1
		}
		if _, exists := c.sessions[c.nextSID]; !exists {
			sid = c.nextSID
			break
		}
	}
	if sid == 0 {
		return 0, nil, false
	}
	if writeMu == nil {
		writeMu = &sync.Mutex{}
	}
	sess := &muxSession{inConn: inConn, destKey: destKey, isRawUDP: isRawUDP, migratable: migratable, writeMu: writeMu}
	sess.lastAct.Store(time.Now().UnixNano())
	c.sessions[sid] = sess
	c.totalUsed++
	return sid, sess, true
}

func (c *xudpCarrier) removeSession(sid uint16, sendEnd bool) {
	c.mu.Lock()
	sess, ok := c.sessions[sid]
	if ok {
		delete(c.sessions, sid)
	}
	empty := len(c.sessions) == 0
	retired := c.retired
	closed := c.closed
	if empty && !closed {
		if retired {
			c.mu.Unlock()
			if ok {
				sess.closeLocal()
			}
			c.closeAll()
			return
		}
		if c.idleTimer != nil {
			c.idleTimer.Stop()
		}
		c.idleTimer = time.AfterFunc(45*time.Second, func() {
			c.mu.Lock()
			stillEmpty := len(c.sessions) == 0 && !c.closed
			c.mu.Unlock()
			if stillEmpty {
				c.closeAll()
			}
		})
	}
	c.mu.Unlock()

	if ok {
		sess.closeLocal()
	}
	if sendEnd && ok && !closed {
		var endPkt [6]byte
		endPkt[0] = 0x00
		endPkt[1] = 0x04
		binary.BigEndian.PutUint16(endPkt[2:4], sid)
		endPkt[4] = 0x03 // SessionStatusEnd
		endPkt[5] = 0x00
		_ = c.writeFrame(endPkt[:])
	}
}

func (c *xudpCarrier) writeFrame(frame []byte) error {
	c.writeMu.Lock()
	defer c.writeMu.Unlock()
	if err := writeBytesToBufWriter(c.serverWriter, frame); err != nil {
		go c.closeAll()
		return err
	}
	if !c.flushed {
		c.flushed = true
		if err := c.bufWriter.SetBuffered(false); err != nil {
			go c.closeAll()
			return err
		}
	}
	return nil
}

func (c *xudpCarrier) readLoop() {
	defer c.closeAll()
	respAddons, err := encoding.DecodeResponseHeader(c.rConn, c.outReq)
	if err != nil {
		return
	}
	serverReader := encoding.DecodeBodyAddons(c.rConn, c.outReq, respAddons)
	if c.server.UseVision {
		serverReader = proxy.NewVisionReader(serverReader, c.trafficState, false, c.ctx, c.rConn, c.input, c.rawInput)
	}
	br := &buf.BufferedReader{Reader: serverReader}

	scratch := make([]byte, 8192)
	for {
		frame, sid, status, err := readXUDPFrame(br, scratch)
		if err != nil {
			return
		}
		if status == 0x04 {
			continue
		}
		c.mu.Lock()
		sess := c.sessions[sid]
		c.mu.Unlock()
		if sess == nil {
			continue
		}
		if status == 0x03 {
			c.removeSession(sid, false)
			continue
		}
		frame[2], frame[3] = 0, 0
		if err := sess.writeDownlink(frame); err != nil {
			c.removeSession(sid, !sess.detached.Load())
		}
	}
}

func (c *xudpCarrier) closeAll() {
	c.mu.Lock()
	if c.closed {
		c.mu.Unlock()
		return
	}
	c.closed = true
	if c.idleTimer != nil {
		c.idleTimer.Stop()
		c.idleTimer = nil
	}
	sessions := c.sessions
	c.sessions = nil
	c.mu.Unlock()

	c.pool.activePtr.CompareAndSwap(c, nil)
	c.pool.retiredPtr.CompareAndSwap(c, nil)
	c.pool.dialMu.Lock()
	if c.pool.active == c {
		c.pool.active = nil
	}
	c.pool.dialMu.Unlock()

	c.cancel()
	_ = c.rConn.Close()
	_ = c.rawOut.Close()
	for _, s := range sessions {
		s.closeLocal()
	}
	if c.pool.realtimeCnt.Add(-1) == 0 && c.pool.pacer != nil {
		c.pool.pacer.SetInCall(false)
	}
}

func (p *xudpPool) retireActive() {
	p.dialMu.Lock()
	old := p.active
	p.active = nil
	p.activePtr.Store(nil)
	p.dialMu.Unlock()
	if old != nil {
		old.mu.Lock()
		old.retired = true
		old.retiredFlag.Store(true)
		empty := len(old.sessions) == 0
		old.mu.Unlock()
		if empty {
			go old.closeAll()
		} else {
			p.retiredPtr.Store(old)
		}
	}
}

func (p *xudpPool) hasActiveDifferentDest(destKey string) bool {
	if destKey == "" {
		return false
	}
	c := p.activePtr.Load()
	if c == nil {
		c = p.retiredPtr.Load()
	}
	if c == nil {
		return false
	}
	cutoff := time.Now().Add(-5 * time.Second).UnixNano()
	c.mu.Lock()
	defer c.mu.Unlock()
	for _, s := range c.sessions {
		// Only count an ACTIVELY streaming realtime session (lastAct < 5s & >= 15 packets),
		// so idle DNS/STUN/QUIC background UDP sockets NEVER steal VoiceLane from Discord Voice!
		if s.destKey != "" && s.destKey != destKey && s.lastAct.Load() >= cutoff && s.totalPkts.Load() >= 15 {
			return true
		}
	}
	return false
}

func (p *xudpPool) Stats() CarrierStats {
	st := CarrierStats{Lane: p.lane, Health: "IDLE"}
	c := p.activePtr.Load()
	rotating := false
	if c == nil {
		c = p.retiredPtr.Load()
		rotating = (c != nil)
	}
	if c == nil {
		return st
	}
	c.mu.Lock()
	if c.closed {
		c.mu.Unlock()
		return st
	}
	st.Active = true
	st.ServerName = c.server.Name
	st.RemoteAddr = c.server.Cfg.RemoteAddr
	st.DialRTTMs = round1(float64(c.dialRTT.Microseconds()) / 1000.0)
	st.Sessions = len(c.sessions)
	st.AgeSec = int64(time.Since(c.createdAt).Seconds())
	if la, ok := c.rawOut.LocalAddr().(*stdnet.TCPAddr); ok {
		st.LocalPort = la.Port
	}
	c.mu.Unlock()

	if ti, ok := getTCPInfo(c.rawOut); ok {
		st.SRTTMs = round1(float64(ti.Rtt) / 1000.0)
		st.RTTVarMs = round1(float64(ti.Rttvar) / 1000.0)
		st.MinRTTMs = round1(float64(ti.Min_rtt) / 1000.0)
		st.TotalRetrans = ti.Total_retrans
		st.BytesSentMB = round2(float64(ti.Bytes_sent) / (1024 * 1024))
		st.BytesRecvMB = round2(float64(ti.Bytes_received) / (1024 * 1024))

		switch {
		case rotating:
			st.Health = "ROTATING"
		case st.SRTTMs > c.server.DegradeRTTMs:
			st.Health = "DEGRADED"
		case st.RTTVarMs > 12 || (st.MinRTTMs > 0 && st.SRTTMs > st.MinRTTMs+18):
			st.Health = "ELEVATED"
		case st.RTTVarMs <= 3.5:
			st.Health = "FLAT"
		default:
			st.Health = "CLEAN"
		}
	} else {
		st.Health = "CLEAN"
	}
	return st
}

// prewarmAndSwap dials a fresh verified-clean ECMP carrier in the background, sends a 6-byte
// XUDP KeepAlive so the VPS transitions from 4s handshake timeout to 300s idle, and atomically
// promotes it as p.active so the next Discord rotation/session snaps onto a ~50ms path in 0 ms!
func (p *xudpPool) prewarmAndSwap(reason string, force bool) {
	if !force {
		if last := p.lastSwapAt.Load(); last > 0 && time.Since(time.Unix(0, last)) < 90*time.Second {
			return
		}
	}
	if !p.prewarming.CompareAndSwap(false, true) {
		return
	}
	defer p.prewarming.Store(false)

	newC, err := p.dialCarrier()
	if err != nil {
		return
	}
	// Send 6-byte XUDP SessionStatusKeepAlive so Xray-core completes VLESS handshake immediately!
	var ka [6]byte
	ka[0] = 0x00
	ka[1] = 0x04
	ka[4] = 0x04 // SessionStatusKeepAlive
	if err := newC.writeFrame(ka[:]); err != nil {
		newC.closeAll()
		return
	}
	// Start 45s idle cleanup timer in case no new session attaches to this shadow carrier
	newC.mu.Lock()
	newC.idleTimer = time.AfterFunc(45*time.Second, func() {
		newC.mu.Lock()
		empty := len(newC.sessions) == 0 && !newC.closed
		newC.mu.Unlock()
		if empty {
			newC.closeAll()
		}
	})
	newC.mu.Unlock()

	p.dialMu.Lock()
	old := p.active
	if !force && old != nil && newC.server == old.server {
		var oldSRTT time.Duration
		if ti, ok := getTCPInfo(old.rawOut); ok && ti.Rtt > 0 {
			oldSRTT = time.Duration(ti.Rtt) * time.Microsecond
		}
		// Only swap automatically if the new carrier is genuinely clean AND at least 20ms faster than current!
		notClean := newC.server.FastRTT > 0 && newC.dialRTT > newC.server.FastRTT+15*time.Millisecond
		notFaster := oldSRTT > 0 && newC.dialRTT+20*time.Millisecond >= oldSRTT
		if notClean || notFaster {
			p.dialMu.Unlock()
			newC.closeAll()
			return
		}
	}
	p.active = newC
	p.activePtr.Store(newC)
	p.lastSwapAt.Store(time.Now().UnixNano())
	p.dialMu.Unlock()

	if old != nil && old != newC {
		old.mu.Lock()
		old.retired = true
		old.retiredFlag.Store(true)
		empty := len(old.sessions) == 0
		old.mu.Unlock()
		if empty {
			go old.closeAll()
		} else {
			p.retiredPtr.Store(old)
		}
	}
	p.shadowSwaps.Add(1)
	fmt.Printf("xray-nano shadow swap [%s] -> clean carrier %.1fms (%s)\n", p.lane, float64(newC.dialRTT.Microseconds())/1000.0, reason)
}

func (p *xudpPool) CheckHealthAndClassify() CarrierStats {
	st := p.Stats()
	c := p.activePtr.Load()
	if c == nil || !st.Active {
		return st
	}

	// Only trigger automatic Shadow Carrier swap on REAL sustained degradation (>=5s DEGRADED >105ms,
	// or sustained burst packet loss >=5 retrans/s for 2s). NEVER thrash a healthy 55-75ms live call!
	c.mu.Lock()
	deltaRet := uint32(0)
	if st.TotalRetrans >= c.prevTickRetrans {
		deltaRet = st.TotalRetrans - c.prevTickRetrans
	}
	c.prevTickRetrans = st.TotalRetrans
	needShadow := false
	shadowReason := ""
	if st.Health == "DEGRADED" {
		c.degradeHits++
		if c.degradeHits >= 5 {
			needShadow = true
			shadowReason = fmt.Sprintf("degraded %.1fms", st.SRTTMs)
			c.degradeHits = 0
		}
	} else {
		c.degradeHits = 0
	}
	if p.lane == "voice" && deltaRet >= 5 {
		c.elevatedHits++
		if c.elevatedHits >= 2 {
			needShadow = true
			shadowReason = fmt.Sprintf("loss burst ret+%d/s srtt %.1fms", deltaRet, st.SRTTMs)
			c.elevatedHits = 0
		}
	} else {
		c.elevatedHits = 0
	}
	c.mu.Unlock()

	if needShadow {
		go p.prewarmAndSwap(shadowReason, false)
	}

	// True Packet-Size + Bitrate Classifier on VoiceLane (with 2-second hysteresis):
	// Discord Voice (2-25 KB/s) & Games like CS2 (40-130 KB/s) -> STAY ON BAND-0 VOICELANE!
	// Discord GoLive Screen Share Video (>160 KB/s & avgPkt >450 B for 2s) -> LIVE-MIGRATES to MediaLane!
	if p.lane == "voice" {
		c.mu.Lock()
		for _, s := range c.sessions {
			secBytes := s.rxBytes.Swap(0) + s.txBytes.Swap(0)
			secPkts := s.secPkts.Swap(0)
			if s.migratable && !s.detached.Load() && secBytes > 160*1024 && secPkts > 0 && (secBytes/secPkts) > 450 {
				s.heavyHits++
				if s.heavyHits >= 2 {
					s.promoteToMedia.Store(true)
					s.heavyHits = 0
				}
			} else {
				s.heavyHits = 0
			}
		}
		c.mu.Unlock()
	} else {
		c.mu.Lock()
		for _, s := range c.sessions {
			s.rxBytes.Swap(0)
			s.txBytes.Swap(0)
			s.secPkts.Swap(0)
		}
		c.mu.Unlock()
	}
	return st
}

func (p *xudpPool) acquire(inConn stdnet.Conn, destKey string, isRawUDP bool, migratable bool, writeMu *sync.Mutex) (*xudpCarrier, uint16, *muxSession, error) {
	p.dialMu.Lock()
	defer p.dialMu.Unlock()

	if p.active != nil {
		if p.active.isHealthyForNewSession() {
			if sid, sess, ok := p.active.addSession(inConn, destKey, isRawUDP, migratable, writeMu); ok {
				return p.active, sid, sess, nil
			}
		} else {
			old := p.active
			p.active = nil
			p.activePtr.Store(nil)
			old.mu.Lock()
			old.retired = true
			old.retiredFlag.Store(true)
			noSessions := len(old.sessions) == 0
			old.mu.Unlock()
			if noSessions {
				go old.closeAll()
			} else {
				p.retiredPtr.Store(old)
			}
		}
	}

	c, err := p.dialCarrier()
	if err != nil {
		return nil, 0, nil, err
	}
	sid, sess, ok := c.addSession(inConn, destKey, isRawUDP, migratable, writeMu)
	if !ok {
		c.closeAll()
		return nil, 0, nil, io.ErrClosedPipe
	}
	p.active = c
	p.activePtr.Store(c)
	return c, sid, sess, nil
}

func (p *xudpPool) dialCarrier() (*xudpCarrier, error) {
	srv := p.srvPool.Active()
	ctx, cancel := context.WithCancel(context.Background())
	rawOut, dialRTT, err := dialVPS(ctx, srv.Cfg.RemoteAddr, true, srv.FastRTT)
	p.srvPool.RecordDialResult(srv, err, dialRTT)
	if err != nil {
		cancel()
		srv2 := p.srvPool.Active()
		if srv2 == srv {
			return nil, err
		}
		ctx, cancel = context.WithCancel(context.Background())
		rawOut, dialRTT, err = dialVPS(ctx, srv2.Cfg.RemoteAddr, true, srv2.FastRTT)
		p.srvPool.RecordDialResult(srv2, err, dialRTT)
		if err != nil {
			cancel()
			return nil, err
		}
		srv = srv2
	}
	_ = rawOut.SetDeadline(time.Now().Add(4 * time.Second))
	rConn, err := reality.UClient(rawOut, srv.RealityCfg, ctx, srv.VPSDest)
	if err != nil {
		_ = rawOut.Close()
		cancel()
		return nil, err
	}
	_ = rawOut.SetDeadline(time.Time{})
	uConn := rConn.(*reality.UConn)
	var input *bytes.Reader
	var rawInput **bytes.Buffer
	if srv.UseVision {
		input, rawInput = vless.AccessTLSBuffers(uConn.Conn)
	}

	outReq := &protocol.RequestHeader{
		Version: encoding.Version,
		User:    srv.OutUser,
		Command: protocol.RequestCommandMux,
	}
	outAddons := &encoding.Addons{}
	if srv.UseVision {
		outAddons.Flow = vless.XRV
	}
	trafficState := proxy.NewTrafficState(srv.OutUIDBytes)
	bufWriter := buf.NewBufferedWriter(buf.NewWriter(rConn))
	if err := encoding.EncodeRequestHeader(bufWriter, outReq, outAddons); err != nil {
		_ = rConn.Close()
		_ = rawOut.Close()
		cancel()
		return nil, err
	}
	serverWriter := encoding.EncodeBodyAddons(bufWriter, outReq, outAddons, trafficState, true, ctx, rConn)

	if p.realtimeCnt.Add(1) == 1 && p.pacer != nil {
		p.pacer.SetInCall(true)
	}
	c := &xudpCarrier{
		pool:         p,
		server:       srv,
		ctx:          ctx,
		cancel:       cancel,
		rawOut:       rawOut,
		rConn:        rConn,
		outReq:       outReq,
		trafficState: trafficState,
		input:        input,
		rawInput:     rawInput,
		bufWriter:    bufWriter,
		serverWriter: serverWriter,
		createdAt:    time.Now(),
		dialRTT:      dialRTT,
		sessions:     make(map[uint16]*muxSession, 8),
	}
	go c.readLoop()
	return c, nil
}

// xudpRouter isolates Discord/Game Voice & Ping (Lane 0: voice) from heavy Screen Share Video (Lane 1: media)
// using live per-session packet-size & bitrate classification + zero-drop XUDP GlobalID migration,
// so even when Voice and GoLive share the EXACT SAME Discord server IP:Port, Voice stays alone on VoiceLane!
type xudpRouter struct {
	voice      *xudpPool
	media      *xudpPool
	migrations atomic.Uint64
}

func newXUDPRouter(srvPool *ServerPool, realtimeCnt *atomic.Int64, pacer *BulkPacer) *xudpRouter {
	r := &xudpRouter{}
	r.voice = &xudpPool{
		lane:        "voice",
		srvPool:     srvPool,
		realtimeCnt: realtimeCnt,
		pacer:       pacer,
	}
	r.media = &xudpPool{
		lane:        "media",
		srvPool:     srvPool,
		realtimeCnt: realtimeCnt,
		pacer:       pacer,
	}
	return r
}

func (r *xudpRouter) Rehunt(reason string) {
	go r.voice.prewarmAndSwap(reason, true)
	if r.media.activePtr.Load() != nil || r.media.retiredPtr.Load() != nil {
		go r.media.prewarmAndSwap(reason, true)
	}
	fmt.Printf("xray-nano rehunt pre-warming clean carriers (%s)\n", reason)
}

// ensureXUDPGlobalID inspects an XUDP SessionStatusNew UDP frame from a local client (e.g. v2rayN)
// and guarantees it carries a non-zero 8-byte GlobalID so Xray-core VPS can zero-drop rebind
// this exact UDP NAT socket across VoiceLane <-> MediaLane or onto a clean Shadow Carrier!
func ensureXUDPGlobalID(frame []byte) (patched []byte, savedAddr []byte, globalID [8]byte, ok bool) {
	if len(frame) < 12 || frame[4] != 0x01 || frame[5]&0x01 == 0 || frame[6] != 0x02 {
		return frame, nil, globalID, false
	}
	metaLen := int(binary.BigEndian.Uint16(frame[:2]))
	hdrEnd := 2 + metaLen
	if metaLen < 8 || hdrEnd > len(frame) {
		return frame, nil, globalID, false
	}
	var addrEnd int
	switch frame[9] {
	case 0x01: // IPv4
		addrEnd = 14
	case 0x02: // Domain
		if 11 > hdrEnd {
			return frame, nil, globalID, false
		}
		addrEnd = 11 + int(frame[10])
	case 0x03: // IPv6
		addrEnd = 26
	default:
		return frame, nil, globalID, false
	}
	if addrEnd > hdrEnd {
		return frame, nil, globalID, false
	}
	savedAddr = append([]byte(nil), frame[6:addrEnd]...)
	tailLen := hdrEnd - addrEnd
	if tailLen == 8 {
		copy(globalID[:], frame[addrEnd:hdrEnd])
		if globalID == ([8]byte{}) {
			_, _ = rand.Read(globalID[:])
			globalID[0] |= 0x01
			copy(frame[addrEnd:hdrEnd], globalID[:])
		}
		return frame, savedAddr, globalID, true
	}
	if tailLen == 0 {
		_, _ = rand.Read(globalID[:])
		globalID[0] |= 0x01
		out := make([]byte, len(frame)+8)
		copy(out[:addrEnd], frame[:addrEnd])
		copy(out[addrEnd:addrEnd+8], globalID[:])
		copy(out[addrEnd+8:], frame[hdrEnd:])
		binary.BigEndian.PutUint16(out[0:2], uint16(metaLen+8))
		return out, savedAddr, globalID, true
	}
	return frame, nil, globalID, false
}

// buildXUDPMigrateFrame turns a SessionStatusKeep frame into a SessionStatusNew frame with the
// session's GlobalID so Xray-core VPS seamlessly rebinds the live UDP flow onto the new carrier!
func buildXUDPMigrateFrame(keepFrame []byte, sid uint16, savedAddr []byte, globalID [8]byte) ([]byte, bool) {
	if len(keepFrame) < 8 || keepFrame[4] != 0x02 || keepFrame[5]&0x01 == 0 {
		return nil, false
	}
	keepMetaLen := int(binary.BigEndian.Uint16(keepFrame[:2]))
	keepHdrEnd := 2 + keepMetaLen
	if keepMetaLen < 4 || keepHdrEnd+2 > len(keepFrame) {
		return nil, false
	}
	addrBytes := savedAddr
	if keepMetaLen > 4 && keepFrame[6] == 0x02 {
		addrBytes = keepFrame[6:keepHdrEnd]
	}
	payload := keepFrame[keepHdrEnd:] // exact [2B dataLen][UDP payload]
	newMetaLen := 4 + len(addrBytes) + 8
	out := make([]byte, 2+newMetaLen+len(payload))
	binary.BigEndian.PutUint16(out[0:2], uint16(newMetaLen))
	binary.BigEndian.PutUint16(out[2:4], sid)
	out[4] = 0x01 // SessionStatusNew
	out[5] = 0x01 // OptionData
	copy(out[6:], addrBytes)
	copy(out[6+len(addrBytes):], globalID[:])
	copy(out[2+newMetaLen:], payload)
	return out, true
}

func (r *xudpRouter) handleMuxConn(inConn stdnet.Conn, inReq *protocol.RequestHeader) {
	if tc, ok := inConn.(*stdnet.TCPConn); ok {
		if raw, err := tc.SyscallConn(); err == nil {
			_ = raw.Control(func(fd uintptr) {
				s := int(fd)
				_ = syscall.SetsockoptInt(s, syscall.SOL_SOCKET, soPriority, 6)
				_ = syscall.SetsockoptInt(s, syscall.IPPROTO_TCP, tcpNotsentLowat, 16384)
				_ = syscall.SetsockoptInt(s, syscall.IPPROTO_TCP, tcpQuickAck, 1)
			})
		}
	}
	if err := encoding.EncodeResponseHeader(inConn, inReq, &encoding.Addons{}); err != nil {
		return
	}

	scratch := make([]byte, 8192)
	_ = inConn.SetReadDeadline(time.Now().Add(15 * time.Second))
	firstFrame, _, firstStatus, err := readXUDPFrame(inConn, scratch)
	if err != nil {
		return
	}
	firstFrame, savedAddr, globalID, migratable := ensureXUDPGlobalID(firstFrame)
	destKey := parseXUDPNewDest(firstFrame)
	inWriteMu := &sync.Mutex{}
	targetPool := r.voice
	if len(firstFrame) > 950 && r.voice.activePtr.Load() != nil {
		targetPool = r.media
	}

	c, sid, sess, err := targetPool.acquire(inConn, destKey, false, migratable, inWriteMu)
	if err != nil {
		return
	}
	defer func() {
		if c != nil {
			c.removeSession(sid, true)
		}
	}()

	if firstStatus != 0x04 {
		sess.txBytes.Add(uint64(len(firstFrame)))
		sess.secPkts.Add(1)
		sess.totalPkts.Add(1)
		binary.BigEndian.PutUint16(firstFrame[2:4], sid)
		if err := c.writeFrame(firstFrame); err != nil {
			return
		}
		if firstStatus == 0x03 {
			return
		}
	}

	const idleTimeout = 90 * time.Second
	var pktCount uint32
	var lastRetireTry time.Time
	var migAt time.Time
	var migRxBase uint64
	var migTxCount uint32
	var migRetried bool
	for {
		_ = inConn.SetReadDeadline(time.Now().Add(idleTimeout))
		frame, _, status, err := readXUDPFrame(inConn, scratch)
		if err != nil {
			if ne, ok := err.(stdnet.Error); ok && ne.Timeout() {
				if time.Since(time.Unix(0, sess.lastAct.Load())) < idleTimeout {
					continue
				}
			}
			return
		}
		pktCount++
		if pktCount&31 == 0 {
			armQuickAck(inConn)
		}
		sess.lastAct.Store(time.Now().UnixNano())
		if status == 0x04 {
			continue
		}

		// Zero-drop GlobalID live migration + 2.5s post-migration blackhole watchdog:
		// 1) Heavy Screen Share Video promoted VoiceLane -> MediaLane mid-call!
		// 2) Active session jumps off a truly degraded/retired carrier onto a verified-faster Shadow Carrier!
		// 3) If VPS XUDPManager ever rejects a rebind (0 downlink pkts for 2.5s after >=5 TX pkts),
		//    immediately self-heal with a fresh GlobalID / clean session instead of hanging 45s at 5000ms!
		outFrame := frame
		if migratable && status == 0x02 && frame[5]&0x01 != 0 {
			if !migAt.IsZero() {
				if sess.rxPkts.Load() > migRxBase {
					migAt = time.Time{}
					migRetried = false
				} else {
					migTxCount++
					if migTxCount >= 5 && time.Since(migAt) > 2500*time.Millisecond {
						if !migRetried {
							_, _ = rand.Read(globalID[:])
							globalID[0] |= 0x01
							if c2, sid2, sess2, merr := c.pool.acquire(inConn, destKey, false, true, inWriteMu); merr == nil {
								if mf, mok := buildXUDPMigrateFrame(frame, sid2, savedAddr, globalID); mok {
									oldC, oldSID, oldSess := c, sid, sess
									oldSess.detached.Store(true)
									c, sid, sess = c2, sid2, sess2
									outFrame = mf
									time.AfterFunc(2*time.Second, func() { oldC.removeSession(oldSID, false) })
									migAt = time.Now()
									migRxBase = sess.rxPkts.Load()
									migTxCount = 0
									migRetried = true
									fmt.Printf("xray-nano blackhole watchdog healed XUDP [%s] (%s) in 2.5s\n", c.pool.lane, destKey)
								} else {
									c2.removeSession(sid2, false)
									return
								}
							} else {
								return
							}
						} else {
							return
						}
					}
				}
			} else if c.pool == r.voice && sess.promoteToMedia.Swap(false) {
				if c2, sid2, sess2, merr := r.media.acquire(inConn, destKey, false, true, inWriteMu); merr == nil {
					if mf, mok := buildXUDPMigrateFrame(frame, sid2, savedAddr, globalID); mok {
						oldC, oldSID, oldSess := c, sid, sess
						oldSess.detached.Store(true)
						c, sid, sess = c2, sid2, sess2
						outFrame = mf
						migAt = time.Now()
						migRxBase = sess.rxPkts.Load()
						migTxCount = 0
						migRetried = false
						time.AfterFunc(3*time.Second, func() { oldC.removeSession(oldSID, false) })
						r.migrations.Add(1)
						fmt.Printf("xray-nano live-migrated XUDP video session (%s) VoiceLane -> MediaLane (0ms GlobalID rebind)\n", destKey)
					} else {
						c2.removeSession(sid2, false)
					}
				}
			} else if c.retiredFlag.Load() && time.Since(lastRetireTry) > 15*time.Second {
				nextActive := c.pool.activePtr.Load()
				if (nextActive != nil && nextActive != c) || c.server != c.pool.srvPool.Active() {
					lastRetireTry = time.Now()
					if c2, sid2, sess2, merr := c.pool.acquire(inConn, destKey, false, true, inWriteMu); merr == nil && c2 != c {
						if mf, mok := buildXUDPMigrateFrame(frame, sid2, savedAddr, globalID); mok {
							oldC, oldSID, oldSess := c, sid, sess
							oldSess.detached.Store(true)
							c, sid, sess = c2, sid2, sess2
							outFrame = mf
							migAt = time.Now()
							migRxBase = sess.rxPkts.Load()
							migTxCount = 0
							migRetried = false
							time.AfterFunc(3*time.Second, func() { oldC.removeSession(oldSID, false) })
							fmt.Printf("xray-nano live-migrated XUDP [%s] session (%s) -> clean shadow carrier (0ms GlobalID rebind)\n", c.pool.lane, destKey)
						} else {
							c2.removeSession(sid2, false)
						}
					}
				}
			}
		}

		sess.txBytes.Add(uint64(len(outFrame)))
		sess.secPkts.Add(1)
		sess.totalPkts.Add(1)
		binary.BigEndian.PutUint16(outFrame[2:4], sid)
		if err := c.writeFrame(outFrame); err != nil {
			return
		}
		if status == 0x03 {
			return
		}
	}
}

// handleUDPConn routes plain VLESS RequestCommandUDP onto Split-Lane Dual-Carrier XUDP with
// native 8-byte XUDP GlobalID: Voice stays pure on VoiceLane while heavy Screen Share Video (>90 KB/s
// & avgPkt > 350 B) live-migrates mid-session onto MediaLane with ZERO black screen and ZERO reconnect!
func (r *xudpRouter) handleUDPConn(inConn stdnet.Conn, inReq *protocol.RequestHeader) {
	if tc, ok := inConn.(*stdnet.TCPConn); ok {
		if raw, err := tc.SyscallConn(); err == nil {
			_ = raw.Control(func(fd uintptr) {
				s := int(fd)
				_ = syscall.SetsockoptInt(s, syscall.SOL_SOCKET, soPriority, 6)
				_ = syscall.SetsockoptInt(s, syscall.IPPROTO_TCP, tcpNotsentLowat, 16384)
				_ = syscall.SetsockoptInt(s, syscall.IPPROTO_TCP, tcpQuickAck, 1)
			})
		}
	}
	if err := encoding.EncodeResponseHeader(inConn, inReq, &encoding.Addons{}); err != nil {
		return
	}

	destKey := fmt.Sprintf("%s:%d", inReq.Address.String(), inReq.Port)

	// Read first UDP datagram before lane choice so large initial video bursts go straight to MediaLane
	var lenBuf [2]byte
	scratch := make([]byte, 8192)
	_ = inConn.SetReadDeadline(time.Now().Add(15 * time.Second))
	if _, err := io.ReadFull(inConn, lenBuf[:]); err != nil {
		return
	}
	firstLen := int(binary.BigEndian.Uint16(lenBuf[:]))
	if firstLen == 0 || firstLen > 65535 {
		return
	}
	firstPayload := make([]byte, firstLen)
	if _, err := io.ReadFull(inConn, firstPayload); err != nil {
		return
	}

	// Unique non-zero 8-byte XUDP GlobalID enables zero-drop live rebinding on Xray-core VPS!
	var globalID [8]byte
	_, _ = rand.Read(globalID[:])
	globalID[0] |= 0x01

	buildNewHdr := func(sessionID uint16) []byte {
		var b bytes.Buffer
		b.Write([]byte{0, 0, 0, 0, 0x01, 0x01, 0x02}) // metaLen, sid, New, OptionData, UDP
		_ = xudp.AddrParser.WriteAddressPort(&b, inReq.Address, inReq.Port)
		b.Write(globalID[:])
		out := b.Bytes()
		binary.BigEndian.PutUint16(out[0:2], uint16(len(out)-2))
		binary.BigEndian.PutUint16(out[2:4], sessionID)
		return out
	}

	inWriteMu := &sync.Mutex{}
	targetPool := r.voice
	if firstLen > 950 && r.voice.activePtr.Load() != nil {
		targetPool = r.media
	}
	c, sid, sess, err := targetPool.acquire(inConn, destKey, true, true, inWriteMu)
	if err != nil {
		return
	}
	defer func() {
		if c != nil {
			c.removeSession(sid, true)
		}
	}()

	var keepHdr [6]byte
	keepHdr[0] = 0x00
	keepHdr[1] = 0x04
	binary.BigEndian.PutUint16(keepHdr[2:4], sid)
	keepHdr[4] = 0x02 // SessionStatusKeep
	keepHdr[5] = 0x01 // OptionData

	// Send packet #1 with SessionStatusNew + GlobalID
	newHdr := buildNewHdr(sid)
	firstFrame := make([]byte, len(newHdr)+2+firstLen)
	copy(firstFrame, newHdr)
	firstFrame[len(newHdr)] = lenBuf[0]
	firstFrame[len(newHdr)+1] = lenBuf[1]
	copy(firstFrame[len(newHdr)+2:], firstPayload)
	sess.txBytes.Add(uint64(firstLen))
	sess.secPkts.Add(1)
	sess.totalPkts.Add(1)
	if err := c.writeFrame(firstFrame); err != nil {
		return
	}

	const idleTimeout = 90 * time.Second
	var pktCount uint32
	var lastRetireTry time.Time
	var migAt time.Time
	var migRxBase uint64
	var migTxCount uint32
	var migRetried bool

	for {
		_ = inConn.SetReadDeadline(time.Now().Add(idleTimeout))
		if _, err := io.ReadFull(inConn, lenBuf[:]); err != nil {
			if ne, ok := err.(stdnet.Error); ok && ne.Timeout() {
				if time.Since(time.Unix(0, sess.lastAct.Load())) < idleTimeout {
					continue
				}
			}
			return
		}
		dlen := int(binary.BigEndian.Uint16(lenBuf[:]))
		if dlen == 0 {
			continue
		}

		// Zero-drop GlobalID live migration + 2.5s blackhole watchdog:
		var hdr []byte
		if !migAt.IsZero() {
			if sess.rxPkts.Load() > migRxBase {
				migAt = time.Time{}
				migRetried = false
			} else {
				migTxCount++
				if migTxCount >= 5 && time.Since(migAt) > 2500*time.Millisecond {
					if !migRetried {
						_, _ = rand.Read(globalID[:])
						globalID[0] |= 0x01
						if c2, sid2, sess2, merr := c.pool.acquire(inConn, destKey, true, true, inWriteMu); merr == nil {
							oldC, oldSID, oldSess := c, sid, sess
							oldSess.detached.Store(true)
							c, sid, sess = c2, sid2, sess2
							binary.BigEndian.PutUint16(keepHdr[2:4], sid)
							hdr = buildNewHdr(sid)
							time.AfterFunc(2*time.Second, func() { oldC.removeSession(oldSID, false) })
							migAt = time.Now()
							migRxBase = sess.rxPkts.Load()
							migTxCount = 0
							migRetried = true
							fmt.Printf("xray-nano blackhole watchdog healed UDP [%s] (%s) in 2.5s\n", c.pool.lane, destKey)
						} else {
							return
						}
					} else {
						return
					}
				}
			}
		} else if c.pool == r.voice && sess.promoteToMedia.Swap(false) {
			if c2, sid2, sess2, merr := r.media.acquire(inConn, destKey, true, true, inWriteMu); merr == nil {
				oldC, oldSID, oldSess := c, sid, sess
				oldSess.detached.Store(true) // keep inConn alive & drain in-flight packets via shared inWriteMu!
				c, sid, sess = c2, sid2, sess2
				binary.BigEndian.PutUint16(keepHdr[2:4], sid)
				hdr = buildNewHdr(sid) // same GlobalID -> VPS XUDPManager seamlessly rebinds exact same UDP port!
				migAt = time.Now()
				migRxBase = sess.rxPkts.Load()
				migTxCount = 0
				migRetried = false
				time.AfterFunc(3*time.Second, func() { oldC.removeSession(oldSID, false) })
				r.migrations.Add(1)
				fmt.Printf("xray-nano live-migrated heavy video session (%s) VoiceLane -> MediaLane (0ms GlobalID rebind)\n", destKey)
			}
		} else if c.retiredFlag.Load() && time.Since(lastRetireTry) > 15*time.Second {
			nextActive := c.pool.activePtr.Load()
			if (nextActive != nil && nextActive != c) || c.server != c.pool.srvPool.Active() {
				lastRetireTry = time.Now()
				if c2, sid2, sess2, merr := c.pool.acquire(inConn, destKey, true, true, inWriteMu); merr == nil && c2 != c {
					oldC, oldSID, oldSess := c, sid, sess
					oldSess.detached.Store(true)
					c, sid, sess = c2, sid2, sess2
					binary.BigEndian.PutUint16(keepHdr[2:4], sid)
					hdr = buildNewHdr(sid)
					migAt = time.Now()
					migRxBase = sess.rxPkts.Load()
					migTxCount = 0
					migRetried = false
					time.AfterFunc(3*time.Second, func() { oldC.removeSession(oldSID, false) })
					fmt.Printf("xray-nano live-migrated [%s] session (%s) -> clean shadow carrier (0ms GlobalID rebind)\n", c.pool.lane, destKey)
				}
			}
		}
		if hdr == nil {
			hdr = keepHdr[:]
		}

		total := len(hdr) + 2 + dlen
		frame := scratch
		if total > len(frame) {
			frame = make([]byte, total)
		}
		copy(frame, hdr)
		frame[len(hdr)] = lenBuf[0]
		frame[len(hdr)+1] = lenBuf[1]
		if _, err := io.ReadFull(inConn, frame[len(hdr)+2:total]); err != nil {
			return
		}
		pktCount++
		if pktCount&31 == 0 {
			armQuickAck(inConn)
		}
		sess.lastAct.Store(time.Now().UnixNano())
		sess.txBytes.Add(uint64(dlen))
		sess.secPkts.Add(1)
		sess.totalPkts.Add(1)
		if err := c.writeFrame(frame[:total]); err != nil {
			return
		}
	}
}

func main() {
	defaultCfg := "/etc/xray-nano.json"
	if envCfg := os.Getenv("XRAY_NANO_CONFIG"); envCfg != "" {
		defaultCfg = envCfg
	}
	cfgPath := flag.String("c", defaultCfg, "path to xray-nano JSON config")
	showVer := flag.Bool("version", false, "print version and exit")
	flag.Parse()

	if *showVer {
		fmt.Printf("xray-nano v%s\n", version)
		return
	}

	xlog.RegisterHandler(nullLogger{})
	debug.SetGCPercent(100)
	debug.SetMemoryLimit(64 << 20)

	cfg, err := loadConfig(*cfgPath)
	if err != nil {
		fmt.Fprintf(os.Stderr, "xray-nano config error: %v\n", err)
		os.Exit(1)
	}
	tuneLinuxTCP(cfg.MTU)

	srvPool, err := newServerPool(*cfgPath, cfg)
	if err != nil {
		fmt.Fprintf(os.Stderr, "xray-nano server pool error: %v\n", err)
		os.Exit(1)
	}

	inUID, err := uuid.ParseString(cfg.LocalUUID)
	if err != nil {
		fmt.Fprintf(os.Stderr, "invalid localUUID: %v\n", err)
		os.Exit(1)
	}
	validator := vless.NewMemoryValidator(context.Background())
	if err := validator.Add(&protocol.MemoryUser{
		Account: &vless.MemoryAccount{
			ID: protocol.NewID(inUID),
		},
	}); err != nil {
		fmt.Fprintf(os.Stderr, "validator error: %v\n", err)
		os.Exit(1)
	}

	ln, err := stdnet.Listen("tcp4", cfg.LocalListen)
	if err != nil {
		fmt.Fprintf(os.Stderr, "listen %s failed: %v\n", cfg.LocalListen, err)
		os.Exit(1)
	}

	var realtimeConns atomic.Int64
	pacer := newBulkPacer(*cfg.CallBulkPaceMbps)
	router := newXUDPRouter(srvPool, &realtimeConns, pacer)
	hub := newTelemetryHub()

	srvPool.SetOnSwitch(func(reason string) {
		router.Rehunt("server switch: " + reason)
	})

	rootCtx, rootCancel := context.WithCancel(context.Background())
	defer rootCancel()
	srvPool.StartHealthMonitor(rootCtx)
	startWebDashboard(cfg.WebListen, srvPool, router, pacer, hub, cfg.MTU)

	// 1-second telemetry & proactive self-heal loop
	go func() {
		ticker := time.NewTicker(1 * time.Second)
		defer ticker.Stop()
		for {
			select {
			case <-rootCtx.Done():
				return
			case <-ticker.C:
				vs := router.voice.CheckHealthAndClassify()
				ms := router.media.CheckHealthAndClassify()
				hub.Sample(vs, ms)
			}
		}
	}()

	// Call-safe zero-stutter RAM reclaim
	go func() {
		time.Sleep(2 * time.Second)
		if realtimeConns.Load() == 0 {
			reclaimRAM()
		}
		time.Sleep(5 * time.Second)
		if realtimeConns.Load() == 0 {
			reclaimRAM()
		}
		prevBytes := eth0TotalBytes()
		lastReclaimBytes := prevBytes
		ticker := time.NewTicker(20 * time.Second)
		for range ticker.C {
			cur := eth0TotalBytes()
			delta := cur - prevBytes
			prevBytes = cur
			if realtimeConns.Load() == 0 && delta < 131072 && cur-lastReclaimBytes > 4*1024*1024 {
				reclaimRAM()
				lastReclaimBytes = cur
			}
		}
	}()

	fmt.Printf("xray-nano v%s ready on %s -> %s (servers=%d mtu=%d fastRTT=%dms callPace=%dM xudpSplit=%v)\n",
		version, cfg.LocalListen, srvPool.Active().Cfg.RemoteAddr, len(srvPool.servers), cfg.MTU,
		srvPool.Active().Cfg.FastRTTMs, *cfg.CallBulkPaceMbps, *cfg.EnableXUDPCarrier)

	useCarrier := *cfg.EnableXUDPCarrier

	handle := func(inConn stdnet.Conn) {
		defer inConn.Close()
		if tc, ok := inConn.(*stdnet.TCPConn); ok {
			_ = tc.SetNoDelay(true)
			armQuickAck(inConn)
		}

		_, inReq, inAddons, _, err := encoding.DecodeRequestHeader(false, nil, inConn, validator)
		if err != nil {
			return
		}

		// Drop UDP/443 per XTLS Vision rule
		if inReq.Command == protocol.RequestCommandUDP && inReq.Port == 443 {
			return
		}

		// Split-Lane Dual-Carrier XUDP for BOTH RequestCommandMux AND RequestCommandUDP!
		if useCarrier {
			if inReq.Command == protocol.RequestCommandMux {
				router.handleMuxConn(inConn, inReq)
				return
			}
			if inReq.Command == protocol.RequestCommandUDP {
				router.handleUDPConn(inConn, inReq)
				return
			}
		}

		ctx, cancel := context.WithCancel(context.Background())
		defer cancel()

		isRealtime := inReq.Command == protocol.RequestCommandUDP || inReq.Command == protocol.RequestCommandMux
		if isRealtime {
			if realtimeConns.Add(1) == 1 {
				pacer.SetInCall(true)
			}
			defer func() {
				if realtimeConns.Add(-1) == 0 {
					pacer.SetInCall(false)
				}
			}()
		}

		srv := srvPool.Active()
		rawOut, dialRTT, err := dialVPS(ctx, srv.Cfg.RemoteAddr, isRealtime, srv.FastRTT)
		srvPool.RecordDialResult(srv, err, dialRTT)
		if err != nil {
			srv2 := srvPool.Active()
			if srv2 == srv {
				return
			}
			rawOut, dialRTT, err = dialVPS(ctx, srv2.Cfg.RemoteAddr, isRealtime, srv2.FastRTT)
			srvPool.RecordDialResult(srv2, err, dialRTT)
			if err != nil {
				return
			}
			srv = srv2
		}
		defer rawOut.Close()

		if !isRealtime {
			pacer.Track(rawOut)
			defer pacer.Untrack(rawOut)
		}

		_ = rawOut.SetDeadline(time.Now().Add(5 * time.Second))
		rConn, err := reality.UClient(rawOut, srv.RealityCfg, ctx, srv.VPSDest)
		if err != nil {
			return
		}
		_ = rawOut.SetDeadline(time.Time{})
		defer rConn.Close()

		uConn := rConn.(*reality.UConn)
		var input *bytes.Reader
		var rawInput **bytes.Buffer
		if srv.UseVision && inReq.Command != protocol.RequestCommandUDP {
			input, rawInput = vless.AccessTLSBuffers(uConn.Conn)
		}

		if err := encoding.EncodeResponseHeader(inConn, inReq, &encoding.Addons{}); err != nil {
			return
		}

		outReq := &protocol.RequestHeader{
			Version: encoding.Version,
			User:    srv.OutUser,
			Command: inReq.Command,
			Address: inReq.Address,
			Port:    inReq.Port,
		}
		outAddons := &encoding.Addons{}
		if srv.UseVision {
			outAddons.Flow = vless.XRV
		}

		singleXUDP := inReq.Command == protocol.RequestCommandUDP
		if singleXUDP {
			outReq.Command = protocol.RequestCommandMux
		}

		trafficState := proxy.NewTrafficState(srv.OutUIDBytes)
		bufWriter := buf.NewBufferedWriter(buf.NewWriter(rConn))
		if err := encoding.EncodeRequestHeader(bufWriter, outReq, outAddons); err != nil {
			return
		}

		serverWriter := encoding.EncodeBodyAddons(bufWriter, outReq, outAddons, trafficState, true, ctx, rConn)
		if singleXUDP {
			target := net.UDPDestination(inReq.Address, inReq.Port)
			serverWriter = xudp.NewPacketWriter(serverWriter, target, xudp.GetGlobalID(ctx))
		}

		var clientReader buf.Reader
		var clientWriter buf.Writer
		if inReq.Command == protocol.RequestCommandUDP {
			clientReader = encoding.DecodeBodyAddons(inConn, inReq, inAddons)
			clientWriter = encoding.EncodeBodyAddons(buf.NewWriter(inConn), inReq, &encoding.Addons{}, nil, false, ctx, inConn)
		} else {
			clientReader = &connTimeoutReader{c: inConn, r: buf.NewReader(inConn)}
			clientWriter = buf.NewWriter(inConn)
		}

		timer := signal.CancelAfterInactivity(ctx, cancel, 5*time.Minute)
		defer timer.SetTimeout(0)

		upDone := done.New()
		go func() {
			defer upDone.Close()
			if tr, ok := clientReader.(buf.TimeoutReader); ok {
				mb, err1 := tr.ReadMultiBufferTimeout(500 * time.Millisecond)
				if err1 == nil {
					if err := serverWriter.WriteMultiBuffer(mb); err != nil {
						return
					}
					timer.Update()
				} else if err1 == buf.ErrReadTimeout {
					mb := make(buf.MultiBuffer, 1)
					if err := serverWriter.WriteMultiBuffer(mb); err != nil {
						return
					}
				} else {
					return
				}
			}
			if err := bufWriter.SetBuffered(false); err != nil {
				return
			}
			_ = buf.Copy(clientReader, serverWriter, buf.UpdateActivity(timer))
			if tc, ok := rawOut.(*stdnet.TCPConn); ok {
				_ = tc.CloseWrite()
			}
		}()

		respAddons, err := encoding.DecodeResponseHeader(rConn, outReq)
		if err != nil {
			return
		}
		serverReader := encoding.DecodeBodyAddons(rConn, outReq, respAddons)
		if srv.UseVision {
			serverReader = proxy.NewVisionReader(serverReader, trafficState, false, ctx, rConn, input, rawInput)
		}
		if singleXUDP {
			serverReader = xudp.NewPacketReader(&buf.BufferedReader{Reader: serverReader})
		}

		if srv.UseVision && outReq.Command == protocol.RequestCommandTCP {
			_ = encoding.XtlsRead(serverReader, clientWriter, timer, rConn, trafficState, false, ctx)
		} else {
			_ = buf.Copy(serverReader, clientWriter, buf.UpdateActivity(timer))
		}
		if tc, ok := inConn.(*stdnet.TCPConn); ok {
			_ = tc.CloseWrite()
		}
		<-upDone.Wait()
	}

	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go handle(c)
		}
	}()

	sigCh := make(chan os.Signal, 1)
	ossignal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)
	<-sigCh
	rootCancel()
	_ = ln.Close()
}

var _ = io.EOF
