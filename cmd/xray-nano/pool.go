package main

import (
	"context"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"fmt"
	stdnet "net"
	"net/url"
	"os"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/xtls/xray-core/common/net"
	"github.com/xtls/xray-core/common/protocol"
	"github.com/xtls/xray-core/common/uuid"
	"github.com/xtls/xray-core/proxy/vless"
	"github.com/xtls/xray-core/transport/internet/reality"
)

const (
	soMaxPacingRate = 47 // Linux SO_MAX_PACING_RATE (bytes/sec, ^uint32(0) = unlimited)
)

type ServerConfig struct {
	Name         string `json:"name,omitempty"`
	RemoteAddr   string `json:"remoteAddr"`
	RemoteIP     string `json:"remoteIP,omitempty"`
	RemoteUUID   string `json:"remoteUUID"`
	RemoteSNI    string `json:"remoteSNI"`
	RemotePubK   string `json:"remotePubK"`
	RemoteSID    string `json:"remoteSID,omitempty"`
	RemoteSPX    string `json:"remoteSPX,omitempty"`
	Fingerprint  string `json:"fingerprint,omitempty"`
	Flow         string `json:"flow,omitempty"`
	FastRTTMs    int    `json:"fastRTTMs,omitempty"`
	DegradeRTTMs int    `json:"degradeRTTMs,omitempty"`
}

type ServerRuntime struct {
	Cfg          ServerConfig
	Name         string
	FastRTT      time.Duration
	DegradeRTTMs float64
	UseVision    bool
	RealityCfg   *reality.Config
	OutUser      *protocol.MemoryUser
	OutUIDBytes  []byte
	VPSDest      net.Destination

	mu             sync.Mutex
	Alive          bool
	ProbeRTTMs     float64
	LastProbeAt    time.Time
	ConsecFails    int
	ConsecClean    int
	ConsecDegraded int
	TotalFailovers int
}

type ServerSnapshot struct {
	Index       int     `json:"index"`
	Name        string  `json:"name"`
	RemoteAddr  string  `json:"remoteAddr"`
	RemoteIP    string  `json:"remoteIP"`
	RemoteSNI   string  `json:"remoteSNI"`
	Fingerprint string  `json:"fingerprint"`
	Flow        string  `json:"flow"`
	FastRTTMs   int     `json:"fastRTTMs"`
	Active      bool    `json:"active"`
	Primary     bool    `json:"primary"`
	Alive       bool    `json:"alive"`
	ProbeRTTMs  float64 `json:"probeRTTMs"`
	ConsecFails int     `json:"consecFails"`
}

func buildServerRuntime(sc ServerConfig, defaultFastRTT, defaultDegradeRTT int, fallbackName string) (*ServerRuntime, error) {
	sc.RemoteAddr = strings.TrimSpace(sc.RemoteAddr)
	sc.RemoteUUID = strings.TrimSpace(sc.RemoteUUID)
	sc.RemoteSNI = strings.TrimSpace(sc.RemoteSNI)
	sc.RemotePubK = strings.TrimSpace(sc.RemotePubK)
	sc.RemoteSID = strings.TrimSpace(sc.RemoteSID)
	if sc.RemoteSPX == "" {
		sc.RemoteSPX = "/"
	}
	if sc.Fingerprint == "" {
		sc.Fingerprint = "firefox"
	}
	if sc.Flow == "" {
		sc.Flow = vless.XRV
	}
	if sc.FastRTTMs <= 0 {
		sc.FastRTTMs = defaultFastRTT
	}
	if sc.DegradeRTTMs <= 0 {
		if defaultDegradeRTT > 0 {
			sc.DegradeRTTMs = defaultDegradeRTT
		} else if sc.FastRTTMs > 0 {
			d := sc.FastRTTMs + 35
			if scaled := sc.FastRTTMs * 16 / 10; scaled > d {
				d = scaled
			}
			sc.DegradeRTTMs = d
		} else {
			sc.DegradeRTTMs = 140
		}
	}
	if sc.RemoteAddr == "" || sc.RemoteUUID == "" || sc.RemoteSNI == "" || sc.RemotePubK == "" {
		return nil, fmt.Errorf("incomplete server config (requires remoteAddr, remoteUUID, remoteSNI, remotePubK)")
	}
	host, portStr, err := stdnet.SplitHostPort(sc.RemoteAddr)
	if err != nil {
		return nil, fmt.Errorf("invalid remoteAddr %q: %w", sc.RemoteAddr, err)
	}
	portNum, err := strconv.Atoi(portStr)
	if err != nil || portNum < 1 || portNum > 65535 {
		return nil, fmt.Errorf("invalid port %q", portStr)
	}
	if sc.RemoteIP == "" {
		if ip := stdnet.ParseIP(host); ip != nil {
			sc.RemoteIP = ip.String()
		} else {
			ips, err := stdnet.LookupIP(host)
			if err != nil || len(ips) == 0 {
				return nil, fmt.Errorf("resolve host %q: %w", host, err)
			}
			for _, ip := range ips {
				if ip4 := ip.To4(); ip4 != nil {
					sc.RemoteIP = ip4.String()
					break
				}
			}
			if sc.RemoteIP == "" {
				return nil, fmt.Errorf("host %q has no IPv4 record", host)
			}
		}
		sc.RemoteAddr = fmt.Sprintf("%s:%d", sc.RemoteIP, portNum)
	}

	pbkNorm := strings.NewReplacer("+", "-", "/", "_").Replace(strings.TrimRight(sc.RemotePubK, "="))
	pubKey, err := base64.RawURLEncoding.DecodeString(pbkNorm)
	if err != nil || len(pubKey) != 32 {
		return nil, fmt.Errorf("invalid remotePubK (expected 32-byte X25519 key)")
	}
	shortId := make([]byte, 8)
	if sc.RemoteSID != "" {
		if len(sc.RemoteSID) > 16 || len(sc.RemoteSID)%2 != 0 {
			return nil, fmt.Errorf("invalid remoteSID %q", sc.RemoteSID)
		}
		if _, err := hex.Decode(shortId, []byte(sc.RemoteSID)); err != nil {
			return nil, fmt.Errorf("invalid remoteSID %q: %w", sc.RemoteSID, err)
		}
	}
	outUID, err := uuid.ParseString(sc.RemoteUUID)
	if err != nil {
		return nil, fmt.Errorf("invalid remoteUUID %q: %w", sc.RemoteUUID, err)
	}
	useVision := strings.EqualFold(sc.Flow, vless.XRV)
	outFlow := ""
	if useVision {
		outFlow = vless.XRV
	}
	outUser := &protocol.MemoryUser{
		Account: &vless.MemoryAccount{
			ID:         protocol.NewID(outUID),
			Flow:       outFlow,
			Encryption: "none",
		},
	}
	realityCfg := &reality.Config{
		Fingerprint: sc.Fingerprint,
		ServerName:  sc.RemoteSNI,
		PublicKey:   pubKey,
		ShortId:     shortId,
		SpiderX:     sc.RemoteSPX,
		SpiderY:     make([]int64, 10),
	}
	name := strings.TrimSpace(sc.Name)
	if name == "" {
		name = fallbackName
	}
	return &ServerRuntime{
		Cfg:          sc,
		Name:         name,
		FastRTT:      time.Duration(sc.FastRTTMs) * time.Millisecond,
		DegradeRTTMs: float64(sc.DegradeRTTMs),
		UseVision:    useVision,
		RealityCfg:   realityCfg,
		OutUser:      outUser,
		OutUIDBytes:  outUID.Bytes(),
		VPSDest:      net.TCPDestination(net.ParseAddress(sc.RemoteIP), net.Port(portNum)),
		Alive:        true,
	}, nil
}

func parseVlessURI(raw string) (ServerConfig, error) {
	// Strip line breaks, invisible chat chars (ZWSP/BOM/NBSP), quotes
	clean := strings.Map(func(r rune) rune {
		switch r {
		case '\r', '\n', '\u200B', '\u200C', '\u200D', '\uFEFF', '\u00A0':
			return -1
		}
		return r
	}, raw)
	clean = strings.TrimSpace(clean)
	clean = strings.Trim(clean, `"'<>`)
	if !strings.HasPrefix(strings.ToLower(clean), "vless://") {
		if strings.Contains(clean, "@") && !strings.Contains(clean, "://") {
			clean = "vless://" + clean
		} else {
			return ServerConfig{}, fmt.Errorf("URI must start with vless://")
		}
	}
	remark := ""
	if idx := strings.IndexByte(clean, '#'); idx >= 0 {
		rawFrag := clean[idx+1:]
		clean = clean[:idx]
		if unesc, err := url.QueryUnescape(rawFrag); err == nil {
			remark = strings.TrimSpace(unesc)
		} else {
			remark = strings.TrimSpace(rawFrag)
		}
	}
	u, err := url.Parse(clean)
	if err != nil {
		return ServerConfig{}, fmt.Errorf("malformed vless:// URI: %w", err)
	}
	uid := ""
	if u.User != nil {
		uid = u.User.Username()
	}
	host := u.Hostname()
	port := u.Port()
	if port == "" {
		port = "443"
	}
	q := u.Query()
	getQ := func(k string) string {
		for qk, qv := range q {
			if strings.EqualFold(qk, k) && len(qv) > 0 {
				return qv[0]
			}
		}
		return ""
	}
	if !strings.EqualFold(getQ("security"), "reality") {
		return ServerConfig{}, fmt.Errorf("only security=reality is supported (got %q)", getQ("security"))
	}
	netType := strings.ToLower(getQ("type"))
	if netType != "" && netType != "tcp" && netType != "raw" {
		return ServerConfig{}, fmt.Errorf("only type=tcp/raw is supported (got %q)", netType)
	}
	sni := getQ("sni")
	pbk := getQ("pbk")
	sid := getQ("sid")
	spx := getQ("spx")
	if spx == "" {
		spx = "/"
	}
	fp := getQ("fp")
	if fp == "" {
		fp = "firefox"
	}
	flow := getQ("flow")
	if flow == "" {
		flow = vless.XRV
	}
	if uid == "" || host == "" || sni == "" || pbk == "" {
		return ServerConfig{}, fmt.Errorf("incomplete vless:// link (need id, host, sni, pbk)")
	}
	ipStr := ""
	if ip := stdnet.ParseIP(host); ip != nil {
		if ip.To4() == nil {
			return ServerConfig{}, fmt.Errorf("IPv6-only host %q not supported", host)
		}
		ipStr = ip.To4().String()
	} else {
		ips, err := stdnet.LookupIP(host)
		if err != nil || len(ips) == 0 {
			return ServerConfig{}, fmt.Errorf("DNS lookup failed for %q: %w", host, err)
		}
		for _, ip := range ips {
			if ip4 := ip.To4(); ip4 != nil {
				ipStr = ip4.String()
				break
			}
		}
		if ipStr == "" {
			return ServerConfig{}, fmt.Errorf("host %q has no IPv4 record", host)
		}
	}
	if remark == "" {
		remark = sni
	}
	return ServerConfig{
		Name:        remark,
		RemoteAddr:  fmt.Sprintf("%s:%s", ipStr, port),
		RemoteIP:    ipStr,
		RemoteUUID:  uid,
		RemoteSNI:   sni,
		RemotePubK:  pbk,
		RemoteSID:   sid,
		RemoteSPX:   spx,
		Fingerprint: fp,
		Flow:        flow,
		FastRTTMs:   60,
	}, nil
}

type ServerPool struct {
	mu               sync.RWMutex
	cfgPath          string
	cfg              NanoConfig
	servers          []*ServerRuntime
	activeIdx        int
	pinned           bool
	failoverCount    int
	lastSwitchReason string
	lastSwitchAt     time.Time
	onSwitch         func(reason string)
}

func newServerPool(cfgPath string, cfg NanoConfig) (*ServerPool, error) {
	primarySC := ServerConfig{
		Name:         cfg.Name,
		RemoteAddr:   cfg.RemoteAddr,
		RemoteIP:     cfg.RemoteIP,
		RemoteUUID:   cfg.RemoteUUID,
		RemoteSNI:    cfg.RemoteSNI,
		RemotePubK:   cfg.RemotePubK,
		RemoteSID:    cfg.RemoteSID,
		RemoteSPX:    cfg.RemoteSPX,
		Fingerprint:  cfg.Fingerprint,
		Flow:         cfg.Flow,
		FastRTTMs:    cfg.FastRTTMs,
		DegradeRTTMs: cfg.DegradeRTTMs,
	}
	primary, err := buildServerRuntime(primarySC, cfg.FastRTTMs, cfg.DegradeRTTMs, "Primary")
	if err != nil {
		return nil, fmt.Errorf("primary server: %w", err)
	}
	servers := []*ServerRuntime{primary}
	for i, b := range cfg.Backups {
		rt, err := buildServerRuntime(b, cfg.FastRTTMs, 0, fmt.Sprintf("Backup-%d", i+1))
		if err != nil {
			fmt.Fprintf(os.Stderr, "xray-nano: skipping invalid backup #%d: %v\n", i+1, err)
			continue
		}
		servers = append(servers, rt)
	}
	return &ServerPool{
		cfgPath:          cfgPath,
		cfg:              cfg,
		servers:          servers,
		activeIdx:        0,
		lastSwitchReason: "startup",
		lastSwitchAt:     time.Now(),
	}, nil
}

func (sp *ServerPool) Active() *ServerRuntime {
	sp.mu.RLock()
	defer sp.mu.RUnlock()
	if sp.activeIdx >= 0 && sp.activeIdx < len(sp.servers) {
		return sp.servers[sp.activeIdx]
	}
	return sp.servers[0]
}

func (sp *ServerPool) SetOnSwitch(fn func(reason string)) {
	sp.mu.Lock()
	sp.onSwitch = fn
	sp.mu.Unlock()
}

func (sp *ServerPool) Snapshots() ([]ServerSnapshot, int, bool, int, string, time.Time) {
	sp.mu.RLock()
	defer sp.mu.RUnlock()
	out := make([]ServerSnapshot, len(sp.servers))
	for i, s := range sp.servers {
		s.mu.Lock()
		out[i] = ServerSnapshot{
			Index:       i,
			Name:        s.Name,
			RemoteAddr:  s.Cfg.RemoteAddr,
			RemoteIP:    s.Cfg.RemoteIP,
			RemoteSNI:   s.Cfg.RemoteSNI,
			Fingerprint: s.Cfg.Fingerprint,
			Flow:        s.Cfg.Flow,
			FastRTTMs:   s.Cfg.FastRTTMs,
			Active:      i == sp.activeIdx,
			Primary:     i == 0,
			Alive:       s.Alive,
			ProbeRTTMs:  s.ProbeRTTMs,
			ConsecFails: s.ConsecFails,
		}
		s.mu.Unlock()
	}
	return out, sp.activeIdx, sp.pinned, sp.failoverCount, sp.lastSwitchReason, sp.lastSwitchAt
}

func (sp *ServerPool) RecordDialResult(s *ServerRuntime, err error, rtt time.Duration) {
	s.mu.Lock()
	if err == nil {
		s.ConsecFails = 0
		s.Alive = true
		if rtt > 0 {
			ms := float64(rtt.Microseconds()) / 1000.0
			if s.ProbeRTTMs == 0 || ms < s.ProbeRTTMs*1.5 {
				s.ProbeRTTMs = ms
			}
		}
		s.mu.Unlock()
		return
	}
	s.ConsecFails++
	fails := s.ConsecFails
	if fails >= 3 {
		s.Alive = false
	}
	s.mu.Unlock()

	if fails >= 3 {
		sp.TriggerFailover(s, fmt.Sprintf("dial failed %dx on %s", fails, s.Name))
	}
}

func (sp *ServerPool) TriggerFailover(failed *ServerRuntime, reason string) bool {
	sp.mu.Lock()
	if sp.pinned || len(sp.servers) < 2 {
		sp.mu.Unlock()
		return false
	}
	cur := sp.servers[sp.activeIdx]
	if failed != nil && cur != failed {
		sp.mu.Unlock()
		return false
	}
	// Pick lowest-RTT alive candidate != activeIdx
	type cand struct {
		idx int
		rtt float64
	}
	var cands []cand
	for i, s := range sp.servers {
		if i == sp.activeIdx {
			continue
		}
		s.mu.Lock()
		alive := s.Alive
		rtt := s.ProbeRTTMs
		s.mu.Unlock()
		if alive {
			if rtt <= 0 {
				rtt = 999.0
			}
			cands = append(cands, cand{idx: i, rtt: rtt})
		}
	}
	if len(cands) == 0 {
		sp.mu.Unlock()
		return false
	}
	sort.Slice(cands, func(i, j int) bool { return cands[i].rtt < cands[j].rtt })
	nextIdx := cands[0].idx
	sp.activeIdx = nextIdx
	sp.failoverCount++
	sp.lastSwitchReason = reason
	sp.lastSwitchAt = time.Now()
	cb := sp.onSwitch
	nextName := sp.servers[nextIdx].Name
	sp.mu.Unlock()

	fmt.Printf("xray-nano failover -> [%d] %s (%s)\n", nextIdx, nextName, reason)
	if cb != nil {
		go cb(reason)
	}
	return true
}

func (sp *ServerPool) SwitchTo(idx int, pin bool, reason string) error {
	sp.mu.Lock()
	if idx < 0 || idx >= len(sp.servers) {
		sp.mu.Unlock()
		return fmt.Errorf("invalid server index %d", idx)
	}
	changed := sp.activeIdx != idx
	sp.activeIdx = idx
	sp.pinned = pin
	if changed || reason != "" {
		sp.lastSwitchReason = reason
		sp.lastSwitchAt = time.Now()
	}
	cb := sp.onSwitch
	name := sp.servers[idx].Name
	sp.mu.Unlock()

	if changed {
		fmt.Printf("xray-nano switch -> [%d] %s (pinned=%v, %s)\n", idx, name, pin, reason)
		if cb != nil {
			go cb(reason)
		}
	}
	return nil
}

func (sp *ServerPool) SetPinned(pin bool) {
	sp.mu.Lock()
	sp.pinned = pin
	sp.mu.Unlock()
}

func (sp *ServerPool) persistLocked() error {
	if sp.cfgPath == "" {
		return nil
	}
	if len(sp.servers) > 0 {
		p := sp.servers[0].Cfg
		sp.cfg.Name = p.Name
		sp.cfg.RemoteAddr = p.RemoteAddr
		sp.cfg.RemoteIP = p.RemoteIP
		sp.cfg.RemoteUUID = p.RemoteUUID
		sp.cfg.RemoteSNI = p.RemoteSNI
		sp.cfg.RemotePubK = p.RemotePubK
		sp.cfg.RemoteSID = p.RemoteSID
		sp.cfg.RemoteSPX = p.RemoteSPX
		sp.cfg.Fingerprint = p.Fingerprint
		sp.cfg.Flow = p.Flow
		sp.cfg.FastRTTMs = p.FastRTTMs
	}
	sp.cfg.Backups = nil
	for i := 1; i < len(sp.servers); i++ {
		sp.cfg.Backups = append(sp.cfg.Backups, sp.servers[i].Cfg)
	}
	b, err := json.MarshalIndent(sp.cfg, "", "  ")
	if err != nil {
		return err
	}
	tmp := sp.cfgPath + ".tmp"
	if err := os.WriteFile(tmp, append(b, '\n'), 0644); err != nil {
		return err
	}
	return os.Rename(tmp, sp.cfgPath)
}

func (sp *ServerPool) AddServerFromURI(raw string, switchNow bool) (int, error) {
	sc, err := parseVlessURI(raw)
	if err != nil {
		return -1, err
	}
	// Quick TCP RTT probe to calibrate fastRTTMs
	if rtt, perr := probeServerTCP(sc.RemoteAddr, 1800*time.Millisecond); perr == nil && rtt > 3*time.Millisecond {
		ms := int(rtt.Milliseconds()) + 8
		if ms < 25 {
			ms = 25
		}
		sc.FastRTTMs = ms
	}
	sp.mu.Lock()
	rt, err := buildServerRuntime(sc, sp.cfg.FastRTTMs, 0, fmt.Sprintf("Backup-%d", len(sp.servers)))
	if err != nil {
		sp.mu.Unlock()
		return -1, err
	}
	idx := len(sp.servers)
	sp.servers = append(sp.servers, rt)
	_ = sp.persistLocked()
	sp.mu.Unlock()

	if switchNow {
		_ = sp.SwitchTo(idx, true, "added & selected via web")
	}
	return idx, nil
}

func (sp *ServerPool) RemoveBackup(idx int) error {
	sp.mu.Lock()
	if idx <= 0 || idx >= len(sp.servers) {
		sp.mu.Unlock()
		return fmt.Errorf("cannot remove index %d (primary #0 cannot be deleted)", idx)
	}
	sp.servers = append(sp.servers[:idx], sp.servers[idx+1:]...)
	needSwitch := false
	if sp.activeIdx == idx {
		sp.activeIdx = 0
		sp.pinned = false
		sp.lastSwitchReason = "active backup removed"
		sp.lastSwitchAt = time.Now()
		needSwitch = true
	} else if sp.activeIdx > idx {
		sp.activeIdx--
	}
	_ = sp.persistLocked()
	cb := sp.onSwitch
	sp.mu.Unlock()

	if needSwitch && cb != nil {
		go cb("active backup removed")
	}
	return nil
}

func (sp *ServerPool) ReloadFromDisk() error {
	cfg, err := loadConfig(sp.cfgPath)
	if err != nil {
		return err
	}
	nextPool, err := newServerPool(sp.cfgPath, cfg)
	if err != nil {
		return err
	}
	sp.mu.Lock()
	sp.cfg = cfg
	sp.servers = nextPool.servers
	if sp.activeIdx >= len(sp.servers) {
		sp.activeIdx = 0
		sp.pinned = false
	}
	sp.lastSwitchReason = "config reloaded"
	sp.lastSwitchAt = time.Now()
	cb := sp.onSwitch
	sp.mu.Unlock()

	if cb != nil {
		go cb("config reloaded")
	}
	return nil
}

func probeServerTCP(addr string, timeout time.Duration) (time.Duration, error) {
	t0 := time.Now()
	c, err := stdnet.DialTimeout("tcp4", addr, timeout)
	if err != nil {
		return 0, err
	}
	rtt := time.Since(t0)
	_ = c.Close()
	return rtt, nil
}

func (sp *ServerPool) StartHealthMonitor(ctx context.Context) {
	go func() {
		// Initial probe shortly after boot so Web UI shows live RTTs right away
		select {
		case <-time.After(3 * time.Second):
		case <-ctx.Done():
			return
		}
		sp.probeAllOnce()

		ticker := time.NewTicker(25 * time.Second)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
				sp.probeAllOnce()
			}
		}
	}()
}

func (sp *ServerPool) probeAllOnce() {
	sp.mu.RLock()
	list := make([]*ServerRuntime, len(sp.servers))
	copy(list, sp.servers)
	activeIdx := sp.activeIdx
	pinned := sp.pinned
	sp.mu.RUnlock()

	var wg sync.WaitGroup
	for idx, s := range list {
		wg.Add(1)
		go func(i int, srv *ServerRuntime) {
			defer wg.Done()
			// Probe up to 3 ephemeral ports (early exit if clean) so single congested ECMP hash doesn't skew UI/recovery!
			bestRTT, err := probeServerTCP(srv.Cfg.RemoteAddr, 1800*time.Millisecond)
			if err == nil && srv.FastRTT > 0 && bestRTT > srv.FastRTT+15*time.Millisecond {
				for k := 0; k < 2; k++ {
					if r2, e2 := probeServerTCP(srv.Cfg.RemoteAddr, 1200*time.Millisecond); e2 == nil && r2 < bestRTT {
						bestRTT = r2
						if bestRTT <= srv.FastRTT {
							break
						}
					}
				}
			}
			rtt := bestRTT
			srv.mu.Lock()
			srv.LastProbeAt = time.Now()
			if err == nil {
				ms := float64(rtt.Microseconds()) / 1000.0
				srv.ProbeRTTMs = ms
				srv.Alive = true
				srv.ConsecFails = 0
				if srv.FastRTT == 0 || ms <= float64(srv.Cfg.FastRTTMs)+25.0 {
					srv.ConsecClean++
					srv.ConsecDegraded = 0
				} else {
					srv.ConsecClean = 0
					if srv.FastRTT > 0 && ms > float64(srv.Cfg.FastRTTMs)+65.0 {
						srv.ConsecDegraded++
					} else {
						srv.ConsecDegraded = 0
					}
				}
			} else {
				srv.ConsecClean = 0
				srv.ConsecDegraded++
				srv.ConsecFails++
				if srv.ConsecFails >= 2 {
					srv.Alive = false
				}
			}
			srv.mu.Unlock()
		}(idx, s)
	}
	wg.Wait()

	// Quality-based failover: if Primary stays severely degraded (>=3 consecutive checks ~75s)
	// AND a standby backup is at least 35ms faster, switch seamlessly to the cleaner backup!
	if !pinned && activeIdx == 0 && len(list) > 1 {
		p := list[0]
		p.mu.Lock()
		pDeg := p.ConsecDegraded
		pRTT := p.ProbeRTTMs
		p.mu.Unlock()
		if pDeg >= 3 {
			bestIdx := -1
			bestRTT := pRTT - 35.0
			for i := 1; i < len(list); i++ {
				list[i].mu.Lock()
				if list[i].Alive && list[i].ProbeRTTMs > 0 && list[i].ProbeRTTMs < bestRTT {
					bestRTT = list[i].ProbeRTTMs
					bestIdx = i
				}
				list[i].mu.Unlock()
			}
			if bestIdx > 0 {
				_ = sp.SwitchTo(bestIdx, false, fmt.Sprintf("quality failover: primary %.1fms -> backup %.1fms", pRTT, bestRTT))
			}
		}
	}

	// Hysteresis auto-recovery back to Primary (#0) when on backup & not manually pinned
	if !pinned && activeIdx != 0 && len(list) > 0 {
		p := list[0]
		p.mu.Lock()
		recovered := p.Alive && p.ConsecClean >= 3
		pRTT := p.ProbeRTTMs
		p.mu.Unlock()
		if recovered {
			_ = sp.SwitchTo(0, false, fmt.Sprintf("primary recovered (%.1f ms)", pRTT))
		}
	}
}

// BulkPacer dynamically paces bulk TCP sockets while a real-time Discord/Game call is active,
// preventing 100+ Mbps bulk upload microbursts from filling hv_netvsc/WinNAT/router buffers
// and causing +15..30ms spikes on the voice carrier. Restores unlimited 450+ Mbps when idle!
type BulkPacer struct {
	mu           sync.Mutex
	inCall       atomic.Bool
	limitBytesPS uint32 // 0 = disabled
	conns        map[*stdnet.TCPConn]struct{}
}

func newBulkPacer(callPaceMbps int) *BulkPacer {
	var bps uint32
	if callPaceMbps > 0 {
		bps = uint32(callPaceMbps) * 125000 // Mbps -> bytes/sec
	}
	return &BulkPacer{
		limitBytesPS: bps,
		conns:        make(map[*stdnet.TCPConn]struct{}, 32),
	}
}

func setSocketBulkPace(tc *stdnet.TCPConn, bytesPS uint32, lowat int) {
	if tc == nil {
		return
	}
	raw, err := tc.SyscallConn()
	if err != nil {
		return
	}
	_ = raw.Control(func(fd uintptr) {
		s := int(fd)
		_ = syscall.SetsockoptInt(s, syscall.SOL_SOCKET, soMaxPacingRate, int(bytesPS))
		if lowat > 0 {
			_ = syscall.SetsockoptInt(s, syscall.IPPROTO_TCP, tcpNotsentLowat, lowat)
		}
	})
}

func (bp *BulkPacer) Track(c stdnet.Conn) {
	if bp.limitBytesPS == 0 {
		return
	}
	tc, ok := c.(*stdnet.TCPConn)
	if !ok {
		return
	}
	bp.mu.Lock()
	bp.conns[tc] = struct{}{}
	active := bp.inCall.Load()
	bp.mu.Unlock()
	if active {
		setSocketBulkPace(tc, bp.limitBytesPS, 32768)
	}
}

func (bp *BulkPacer) Untrack(c stdnet.Conn) {
	if bp.limitBytesPS == 0 {
		return
	}
	tc, ok := c.(*stdnet.TCPConn)
	if !ok {
		return
	}
	bp.mu.Lock()
	delete(bp.conns, tc)
	bp.mu.Unlock()
}

func (bp *BulkPacer) SetInCall(inCall bool) {
	if bp.limitBytesPS == 0 {
		bp.inCall.Store(inCall)
		return
	}
	prev := bp.inCall.Swap(inCall)
	if prev == inCall {
		return
	}
	bp.mu.Lock()
	list := make([]*stdnet.TCPConn, 0, len(bp.conns))
	for tc := range bp.conns {
		list = append(list, tc)
	}
	bp.mu.Unlock()

	rate := ^uint32(0) // unlimited
	lowat := 131072
	if inCall {
		rate = bp.limitBytesPS
		lowat = 32768
	}
	for _, tc := range list {
		setSocketBulkPace(tc, rate, lowat)
	}
}

func (bp *BulkPacer) Status() (bool, int, int) {
	bp.mu.Lock()
	cnt := len(bp.conns)
	bp.mu.Unlock()
	mbps := int(bp.limitBytesPS / 125000)
	return bp.inCall.Load(), mbps, cnt
}

// parseXUDPNewDest extracts target "addr:port" from an XUDP SessionStatusNew frame header
// Wire layout of frame:
// [0..1] metaLen (uint16 BE)
// [2..3] sessionID
// [4]    status (0x01 = New)
// [5]    opt
// [6]    network (0x01=TCP, 0x02=UDP)
// [7..8] port (uint16 BE)
// [9]    addrType (0x01=IPv4(4B), 0x02=Domain(1B len + N), 0x03=IPv6(16B))
func parseXUDPNewDest(frame []byte) string {
	if len(frame) < 10 {
		return ""
	}
	metaLen := int(binary.BigEndian.Uint16(frame[:2]))
	if metaLen < 8 || 2+metaLen > len(frame) {
		return ""
	}
	if frame[4] != 0x01 { // SessionStatusNew
		return ""
	}
	port := binary.BigEndian.Uint16(frame[7:9])
	atyp := frame[9]
	switch atyp {
	case 0x01: // IPv4
		if 10+4 <= 2+metaLen {
			ip := stdnet.IP(frame[10:14])
			return fmt.Sprintf("%s:%d", ip.String(), port)
		}
	case 0x02: // Domain
		if 11 <= 2+metaLen {
			dlen := int(frame[10])
			if 11+dlen <= 2+metaLen {
				return fmt.Sprintf("%s:%d", string(frame[11:11+dlen]), port)
			}
		}
	case 0x03: // IPv6
		if 10+16 <= 2+metaLen {
			ip := stdnet.IP(frame[10:26])
			return fmt.Sprintf("[%s]:%d", ip.String(), port)
		}
	}
	return ""
}
