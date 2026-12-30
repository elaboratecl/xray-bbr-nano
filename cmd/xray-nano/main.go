package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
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

var version = "1.1.0"

type nullLogger struct{}

func (nullLogger) Handle(xlog.Message) {}
func (nullLogger) Severity() xlog.Severity {
	return xlog.Severity_Unknown
}

type NanoConfig struct {
	LocalListen       string `json:"localListen"`
	LocalUUID         string `json:"localUUID"`
	RemoteAddr        string `json:"remoteAddr"`
	RemoteIP          string `json:"remoteIP,omitempty"`
	RemoteUUID        string `json:"remoteUUID"`
	RemoteSNI         string `json:"remoteSNI"`
	RemotePubK        string `json:"remotePubK"`
	RemoteSID         string `json:"remoteSID,omitempty"`
	RemoteSPX         string `json:"remoteSPX,omitempty"`
	Fingerprint       string `json:"fingerprint,omitempty"`
	MTU               int    `json:"mtu,omitempty"`
	FastRTTMs         int    `json:"fastRTTMs,omitempty"`
	DegradeRTTMs      int    `json:"degradeRTTMs,omitempty"`
	EnableXUDPCarrier *bool  `json:"enableXUDPCarrier,omitempty"`
}

func loadConfig(path string) (NanoConfig, error) {
	b, err := os.ReadFile(path)
	if err != nil {
		return NanoConfig{}, fmt.Errorf("read config %s: %w", path, err)
	}
	// Strip UTF-8 BOM if present
	b = bytes.TrimPrefix(b, []byte{0xEF, 0xBB, 0xBF})

	var cfg NanoConfig
	if err := json.Unmarshal(b, &cfg); err != nil {
		return NanoConfig{}, fmt.Errorf("parse config %s: %w", path, err)
	}
	if cfg.LocalListen == "" {
		cfg.LocalListen = "0.0.0.0:10810"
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

	// Validate required credentials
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

	// Derive RemoteIP from RemoteAddr if omitted
	if cfg.RemoteIP == "" {
		host, _, err := stdnet.SplitHostPort(cfg.RemoteAddr)
		if err != nil {
			return NanoConfig{}, fmt.Errorf("invalid remoteAddr %q: %w", cfg.RemoteAddr, err)
		}
		if ip := stdnet.ParseIP(host); ip != nil {
			cfg.RemoteIP = ip.String()
		} else {
			ips, err := stdnet.LookupIP(host)
			if err != nil || len(ips) == 0 {
				return NanoConfig{}, fmt.Errorf("resolve remoteAddr host %q: %w", host, err)
			}
			for _, ip := range ips {
				if ip4 := ip.To4(); ip4 != nil {
					cfg.RemoteIP = ip4.String()
					break
				}
			}
			if cfg.RemoteIP == "" {
				cfg.RemoteIP = ips[0].String()
			}
		}
	}

	// Auto-compute carrier degradation threshold relative to user's baseline RTT
	if cfg.DegradeRTTMs <= 0 {
		if cfg.FastRTTMs > 0 {
			d := cfg.FastRTTMs + 35
			if scaled := cfg.FastRTTMs * 16 / 10; scaled > d {
				d = scaled
			}
			cfg.DegradeRTTMs = d
		} else {
			cfg.DegradeRTTMs = 140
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
	// Override Linux auto-scaled tcp_mem for 128 MB VM so BBR never hits sndbuf_limited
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
					// Strict Band 0 priority in tc fq + DSCP EF + 16 KB unsent cap + fast keepalive
					_ = syscall.SetsockoptInt(s, syscall.SOL_SOCKET, soPriority, 6)
					_ = syscall.SetsockoptInt(s, syscall.IPPROTO_IP, syscall.IP_TOS, dscpEF)
					_ = syscall.SetsockoptInt(s, syscall.IPPROTO_TCP, tcpNotsentLowat, 16384)
					_ = syscall.SetsockoptInt(s, syscall.IPPROTO_TCP, tcpKeepIdle, 10)
					_ = syscall.SetsockoptInt(s, syscall.IPPROTO_TCP, tcpKeepIntvl, 3)
					_ = syscall.SetsockoptInt(s, syscall.IPPROTO_TCP, tcpKeepCnt, 4)
					_ = syscall.SetsockoptInt(s, syscall.IPPROTO_TCP, tcpUserTimeout, 15000)
				} else {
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

// Fast-exit ECMP/ISP-path hunter for real-time Discord/Game UDP/XUDP sockets:
// 1. If fastRTT <= 0, dials once with zero extra probes.
// 2. Otherwise dials once: if SYN-ACK <= fastRTT, returns immediately with 0 extra sockets.
// 3. If > fastRTT (congested ISP ECMP hash), races up to 3 ephemeral ports with a tight
//    deadline and returns IMMEDIATELY the instant ANY candidate beats fastRTT!
func dialVPS(ctx context.Context, remoteAddr string, isRealtime bool, fastRTT time.Duration) (stdnet.Conn, time.Duration, error) {
	if !isRealtime || fastRTT <= 0 {
		return dialOnce(ctx, remoteAddr, isRealtime, 8*time.Second)
	}

	bestConn, bestRTT, err := dialOnce(ctx, remoteAddr, true, 1200*time.Millisecond)
	if err == nil && bestRTT <= fastRTT {
		return bestConn, bestRTT, nil
	}

	const probes = 3
	type dialRes struct {
		c   stdnet.Conn
		rtt time.Duration
		err error
	}
	ch := make(chan dialRes, probes)
	waitLimit := fastRTT * 4
	if waitLimit < 240*time.Millisecond {
		waitLimit = 240 * time.Millisecond
	}
	if waitLimit > 600*time.Millisecond {
		waitLimit = 600 * time.Millisecond
	}
	if bestConn == nil {
		waitLimit = 1200 * time.Millisecond
	}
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
				return bestConn, bestRTT, nil
			}
		} else {
			_ = r.c.Close()
		}
	}
	cancel()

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

// readXUDPFrame reads one complete XUDP/Mux frame into scratch (reused to avoid GC allocs).
// Wire format: [2B metaLen][metaLen B meta]([2B dataLen][dataLen B payload] if opt&1 != 0)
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
	inConn  stdnet.Conn
	writeMu sync.Mutex
	lastAct atomic.Int64
	closed  atomic.Bool
}

func (s *muxSession) writeDownlink(frame []byte) error {
	s.lastAct.Store(time.Now().UnixNano())
	s.writeMu.Lock()
	defer s.writeMu.Unlock()
	if s.closed.Load() {
		return io.ErrClosedPipe
	}
	_ = s.inConn.SetWriteDeadline(time.Now().Add(2 * time.Second))
	_, err := s.inConn.Write(frame)
	return err
}

func (s *muxSession) closeLocal() {
	if s.closed.Swap(true) {
		return
	}
	_ = s.inConn.Close()
}

// xudpCarrier multiplexes all real-time Discord/Game XUDP streams over ONE verified-clean
// VLESS + REALITY + xtls-rprx-vision + RequestCommandMux TCP connection, eliminating
// Discord's 60-second UDP port-rotation ECMP re-rolls and handshake latency spikes.
type xudpCarrier struct {
	pool         *xudpPool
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

	createdAt   time.Time
	dialRTT     time.Duration
	lastRetrans uint32

	writeMu sync.Mutex
	flushed bool

	mu        sync.Mutex
	sessions  map[uint16]*muxSession
	nextSID   uint16
	totalUsed uint32
	retired   bool
	closed    bool
	idleTimer *time.Timer
}

type xudpPool struct {
	cfg          NanoConfig
	fastRTT      time.Duration
	degradeRTTMs float64
	realityCfg   *reality.Config
	outUser      *protocol.MemoryUser
	outUIDBytes  []byte
	vpsDest      net.Destination
	realtimeCnt  *atomic.Int64

	dialMu sync.Mutex
	active *xudpCarrier
}

func (c *xudpCarrier) isHealthyForNewSession() bool {
	c.mu.Lock()
	if c.closed || c.retired || c.totalUsed >= 60000 || time.Since(c.createdAt) > 4*time.Hour {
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
		if srttMs > c.pool.degradeRTTMs || deltaRet >= 4 {
			return false
		}
	}
	return true
}

func (c *xudpCarrier) addSession(inConn stdnet.Conn) (uint16, *muxSession, bool) {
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
	sess := &muxSession{inConn: inConn}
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
	serverReader = proxy.NewVisionReader(serverReader, c.trafficState, false, c.ctx, c.rConn, c.input, c.rawInput)
	br := &buf.BufferedReader{Reader: serverReader}

	scratch := make([]byte, 8192)
	for {
		frame, sid, status, err := readXUDPFrame(br, scratch)
		if err != nil {
			return
		}
		if status == 0x04 { // SessionStatusKeepAlive
			continue
		}
		c.mu.Lock()
		sess := c.sessions[sid]
		if status == 0x03 && sess != nil {
			delete(c.sessions, sid)
		}
		c.mu.Unlock()
		if sess == nil {
			continue
		}
		if status == 0x03 { // SessionStatusEnd
			sess.closeLocal()
			continue
		}
		frame[2], frame[3] = 0, 0
		if err := sess.writeDownlink(frame); err != nil {
			c.removeSession(sid, true)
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
	c.pool.realtimeCnt.Add(-1)
}

func (p *xudpPool) acquire(inConn stdnet.Conn) (*xudpCarrier, uint16, *muxSession, error) {
	p.dialMu.Lock()
	defer p.dialMu.Unlock()

	if p.active != nil {
		if p.active.isHealthyForNewSession() {
			if sid, sess, ok := p.active.addSession(inConn); ok {
				return p.active, sid, sess, nil
			}
		} else {
			old := p.active
			p.active = nil
			old.mu.Lock()
			old.retired = true
			noSessions := len(old.sessions) == 0
			old.mu.Unlock()
			if noSessions {
				go old.closeAll()
			}
		}
	}

	c, err := p.dialCarrier()
	if err != nil {
		return nil, 0, nil, err
	}
	sid, sess, ok := c.addSession(inConn)
	if !ok {
		c.closeAll()
		return nil, 0, nil, io.ErrClosedPipe
	}
	p.active = c
	return c, sid, sess, nil
}

func (p *xudpPool) dialCarrier() (*xudpCarrier, error) {
	ctx, cancel := context.WithCancel(context.Background())
	rawOut, dialRTT, err := dialVPS(ctx, p.cfg.RemoteAddr, true, p.fastRTT)
	if err != nil {
		cancel()
		return nil, err
	}
	rConn, err := reality.UClient(rawOut, p.realityCfg, ctx, p.vpsDest)
	if err != nil {
		_ = rawOut.Close()
		cancel()
		return nil, err
	}
	uConn := rConn.(*reality.UConn)
	input, rawInput := vless.AccessTLSBuffers(uConn.Conn)

	outReq := &protocol.RequestHeader{
		Version: encoding.Version,
		User:    p.outUser,
		Command: protocol.RequestCommandMux,
	}
	outAddons := &encoding.Addons{Flow: vless.XRV}
	trafficState := proxy.NewTrafficState(p.outUIDBytes)
	bufWriter := buf.NewBufferedWriter(buf.NewWriter(rConn))
	if err := encoding.EncodeRequestHeader(bufWriter, outReq, outAddons); err != nil {
		_ = rConn.Close()
		_ = rawOut.Close()
		cancel()
		return nil, err
	}
	serverWriter := encoding.EncodeBodyAddons(bufWriter, outReq, outAddons, trafficState, true, ctx, rConn)

	p.realtimeCnt.Add(1)
	c := &xudpCarrier{
		pool:         p,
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

func (p *xudpPool) handleMuxConn(inConn stdnet.Conn, inReq *protocol.RequestHeader) {
	if err := encoding.EncodeResponseHeader(inConn, inReq, &encoding.Addons{}); err != nil {
		return
	}
	c, sid, sess, err := p.acquire(inConn)
	if err != nil {
		return
	}
	defer c.removeSession(sid, true)

	scratch := make([]byte, 8192)
	const idleTimeout = 90 * time.Second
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
		sess.lastAct.Store(time.Now().UnixNano())
		if status == 0x04 {
			continue
		}
		binary.BigEndian.PutUint16(frame[2:4], sid)
		if err := c.writeFrame(frame); err != nil {
			return
		}
		if status == 0x03 {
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

	fastRTT := time.Duration(cfg.FastRTTMs) * time.Millisecond

	pbkNorm := strings.NewReplacer("+", "-", "/", "_").Replace(strings.TrimRight(strings.TrimSpace(cfg.RemotePubK), "="))
	pubKey, err := base64.RawURLEncoding.DecodeString(pbkNorm)
	if err != nil {
		fmt.Fprintf(os.Stderr, "invalid remotePubK: %v\n", err)
		os.Exit(1)
	}
	shortId := make([]byte, 8)
	if cfg.RemoteSID != "" {
		if len(cfg.RemoteSID) > 16 || len(cfg.RemoteSID)%2 != 0 {
			fmt.Fprintf(os.Stderr, "invalid remoteSID %q: expected even-length hex up to 16 chars\n", cfg.RemoteSID)
			os.Exit(1)
		}
		if _, err := hex.Decode(shortId, []byte(cfg.RemoteSID)); err != nil {
			fmt.Fprintf(os.Stderr, "invalid remoteSID: %v\n", err)
			os.Exit(1)
		}
	}
	realityCfg := &reality.Config{
		Fingerprint: cfg.Fingerprint,
		ServerName:  cfg.RemoteSNI,
		PublicKey:   pubKey,
		ShortId:     shortId,
		SpiderX:     cfg.RemoteSPX,
		SpiderY:     make([]int64, 10),
	}

	inUID, err := uuid.ParseString(cfg.LocalUUID)
	if err != nil {
		fmt.Fprintf(os.Stderr, "invalid localUUID: %v\n", err)
		os.Exit(1)
	}
	outUID, err := uuid.ParseString(cfg.RemoteUUID)
	if err != nil {
		fmt.Fprintf(os.Stderr, "invalid remoteUUID: %v\n", err)
		os.Exit(1)
	}
	outUser := &protocol.MemoryUser{
		Account: &vless.MemoryAccount{
			ID:         protocol.NewID(outUID),
			Flow:       vless.XRV,
			Encryption: "none",
		},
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

	_, remotePortStr, err := stdnet.SplitHostPort(cfg.RemoteAddr)
	if err != nil {
		fmt.Fprintf(os.Stderr, "invalid remoteAddr port: %v\n", err)
		os.Exit(1)
	}
	remotePort, err := strconv.Atoi(remotePortStr)
	if err != nil || remotePort < 1 || remotePort > 65535 {
		fmt.Fprintf(os.Stderr, "invalid remoteAddr port: %q\n", remotePortStr)
		os.Exit(1)
	}
	vpsDest := net.TCPDestination(net.ParseAddress(cfg.RemoteIP), net.Port(remotePort))

	ln, err := stdnet.Listen("tcp4", cfg.LocalListen)
	if err != nil {
		fmt.Fprintf(os.Stderr, "listen %s failed: %v\n", cfg.LocalListen, err)
		os.Exit(1)
	}
	fmt.Printf("xray-nano v%s ready on %s -> %s (mtu=%d fastRTT=%dms xudpCarrier=%v)\n",
		version, cfg.LocalListen, cfg.RemoteAddr, cfg.MTU, cfg.FastRTTMs, *cfg.EnableXUDPCarrier)

	var realtimeConns atomic.Int64

	muxPool := &xudpPool{
		cfg:          cfg,
		fastRTT:      fastRTT,
		degradeRTTMs: float64(cfg.DegradeRTTMs),
		realityCfg:   realityCfg,
		outUser:      outUser,
		outUIDBytes:  outUID.Bytes(),
		vpsDest:      vpsDest,
		realtimeCnt:  &realtimeConns,
	}

	// Call-safe zero-stutter RAM reclaim:
	// - Runs 2s & 7s after boot so cold boot immediately settles < 50 MB
	// - NEVER runs FreeOSMemory/drop_caches while ANY Discord/Game UDP/XUDP carrier is open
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

	useCarrier := *cfg.EnableXUDPCarrier

	handle := func(inConn stdnet.Conn) {
		defer inConn.Close()
		if tc, ok := inConn.(*stdnet.TCPConn); ok {
			_ = tc.SetNoDelay(true)
			if raw, err := tc.SyscallConn(); err == nil {
				_ = raw.Control(func(fd uintptr) {
					_ = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_TCP, tcpQuickAck, 1)
				})
			}
		}

		_, inReq, inAddons, _, err := encoding.DecodeRequestHeader(false, nil, inConn, validator)
		if err != nil {
			return
		}

		// Drop UDP/443 per XTLS Vision rule
		if inReq.Command == protocol.RequestCommandUDP && inReq.Port == 443 {
			return
		}

		// Fast-path Golden XUDP Carrier for Discord Voice / Screen Share / Games
		if useCarrier && inReq.Command == protocol.RequestCommandMux {
			muxPool.handleMuxConn(inConn, inReq)
			return
		}

		ctx, cancel := context.WithCancel(context.Background())
		defer cancel()

		isRealtime := inReq.Command == protocol.RequestCommandUDP || inReq.Command == protocol.RequestCommandMux
		if isRealtime {
			realtimeConns.Add(1)
			defer realtimeConns.Add(-1)
		}

		rawOut, _, err := dialVPS(ctx, cfg.RemoteAddr, isRealtime, fastRTT)
		if err != nil {
			return
		}
		defer rawOut.Close()

		rConn, err := reality.UClient(rawOut, realityCfg, ctx, vpsDest)
		if err != nil {
			return
		}
		defer rConn.Close()

		uConn := rConn.(*reality.UConn)
		var input *bytes.Reader
		var rawInput **bytes.Buffer
		if inReq.Command != protocol.RequestCommandUDP {
			input, rawInput = vless.AccessTLSBuffers(uConn.Conn)
		}

		if err := encoding.EncodeResponseHeader(inConn, inReq, &encoding.Addons{}); err != nil {
			return
		}

		outReq := &protocol.RequestHeader{
			Version: encoding.Version,
			User:    outUser,
			Command: inReq.Command,
			Address: inReq.Address,
			Port:    inReq.Port,
		}
		outAddons := &encoding.Addons{Flow: vless.XRV}

		singleXUDP := inReq.Command == protocol.RequestCommandUDP
		if singleXUDP {
			outReq.Command = protocol.RequestCommandMux
		}

		trafficState := proxy.NewTrafficState(outUID.Bytes())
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
		serverReader = proxy.NewVisionReader(serverReader, trafficState, false, ctx, rConn, input, rawInput)
		if singleXUDP {
			serverReader = xudp.NewPacketReader(&buf.BufferedReader{Reader: serverReader})
		}

		if outReq.Command == protocol.RequestCommandTCP {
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
	_ = ln.Close()
}

var _ = io.EOF
