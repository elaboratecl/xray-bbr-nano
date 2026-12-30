package main

import (
	"bufio"
	"encoding/json"
	"fmt"
	stdnet "net"
	"net/http"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"
)

type CarrierStats struct {
	Active         bool    `json:"active"`
	Lane           string  `json:"lane"`
	ServerName     string  `json:"serverName"`
	RemoteAddr     string  `json:"remoteAddr"`
	LocalPort      int     `json:"localPort"`
	SRTTMs         float64 `json:"srttMs"`
	RTTVarMs       float64 `json:"rttVarMs"`
	MinRTTMs       float64 `json:"minRTTMs"`
	DialRTTMs      float64 `json:"dialRTTMs"`
	TotalRetrans   uint32  `json:"totalRetrans"`
	Sessions       int     `json:"sessions"`
	AgeSec         int64   `json:"ageSec"`
	Health         string  `json:"health"` // IDLE, FLAT, CLEAN, ELEVATED, DEGRADED
	BytesSentMB    float64 `json:"bytesSentMB"`
	BytesRecvMB    float64 `json:"bytesRecvMB"`
}

type HistoryPoint struct {
	Ts       int64   `json:"ts"`
	VoiceRTT float64 `json:"vRtt"`
	VoiceVar float64 `json:"vVar"`
	MediaRTT float64 `json:"mRtt"`
	RxMbps   float64 `json:"rxMbps"`
	TxMbps   float64 `json:"txMbps"`
}

type TelemetryHub struct {
	mu        sync.RWMutex
	startedAt time.Time
	history   []HistoryPoint
	maxPts    int
	lastRx    uint64
	lastTx    uint64
	lastAt    time.Time
	curRxMbps float64
	curTxMbps float64
}

func newTelemetryHub() *TelemetryHub {
	rx, tx := eth0RxTxBytes()
	return &TelemetryHub{
		startedAt: time.Now(),
		history:   make([]HistoryPoint, 0, 120),
		maxPts:    120,
		lastRx:    rx,
		lastTx:    tx,
		lastAt:    time.Now(),
	}
}

func eth0RxTxBytes() (uint64, uint64) {
	return readUint64File("/sys/class/net/eth0/statistics/rx_bytes"),
		readUint64File("/sys/class/net/eth0/statistics/tx_bytes")
}

func readLinuxMemMB() (usedMB, totalMB float64) {
	f, err := os.Open("/proc/meminfo")
	if err != nil {
		return 0, 0
	}
	defer f.Close()
	var totKB, availKB uint64
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		ln := sc.Text()
		if strings.HasPrefix(ln, "MemTotal:") {
			fields := strings.Fields(ln)
			if len(fields) >= 2 {
				totKB, _ = strconv.ParseUint(fields[1], 10, 64)
			}
		} else if strings.HasPrefix(ln, "MemAvailable:") {
			fields := strings.Fields(ln)
			if len(fields) >= 2 {
				availKB, _ = strconv.ParseUint(fields[1], 10, 64)
			}
		}
	}
	if totKB > 0 {
		totalMB = float64(totKB) / 1024.0
		if totKB >= availKB {
			usedMB = float64(totKB-availKB) / 1024.0
		}
	}
	return usedMB, totalMB
}

func (th *TelemetryHub) Sample(vStats, mStats CarrierStats) {
	rx, tx := eth0RxTxBytes()
	now := time.Now()
	th.mu.Lock()
	dt := now.Sub(th.lastAt).Seconds()
	if dt < 0.2 {
		dt = 1.0
	}
	var rxMbps, txMbps float64
	if rx >= th.lastRx {
		rxMbps = float64(rx-th.lastRx) * 8.0 / dt / 1e6
	}
	if tx >= th.lastTx {
		txMbps = float64(tx-th.lastTx) * 8.0 / dt / 1e6
	}
	th.lastRx = rx
	th.lastTx = tx
	th.lastAt = now
	th.curRxMbps = rxMbps
	th.curTxMbps = txMbps

	pt := HistoryPoint{
		Ts:       now.Unix(),
		VoiceRTT: round1(vStats.SRTTMs),
		VoiceVar: round1(vStats.RTTVarMs),
		MediaRTT: round1(mStats.SRTTMs),
		RxMbps:   round2(rxMbps),
		TxMbps:   round2(txMbps),
	}
	if len(th.history) >= th.maxPts {
		copy(th.history, th.history[1:])
		th.history[len(th.history)-1] = pt
	} else {
		th.history = append(th.history, pt)
	}
	th.mu.Unlock()
}

func round1(v float64) float64 { return float64(int(v*10+0.5)) / 10.0 }
func round2(v float64) float64 { return float64(int(v*100+0.5)) / 100.0 }

func isLoopbackHost(hostHdr string) bool {
	if hostHdr == "" {
		return true
	}
	h := hostHdr
	if nh, _, err := stdnet.SplitHostPort(hostHdr); err == nil {
		h = nh
	}
	h = strings.ToLower(strings.Trim(h, "[]"))
	return h == "127.0.0.1" || h == "localhost" || h == "::1" || strings.HasPrefix(h, "172.")
}

func startWebDashboard(listenAddr string, pool *ServerPool, router *xudpRouter, pacer *BulkPacer, hub *TelemetryHub, mtu int) {
	if listenAddr == "" || strings.EqualFold(listenAddr, "off") || strings.EqualFold(listenAddr, "none") {
		return
	}
	mux := http.NewServeMux()

	guard := func(w http.ResponseWriter, r *http.Request, postOnly bool) bool {
		if !isLoopbackHost(r.Host) {
			http.Error(w, "forbidden host", http.StatusForbidden)
			return false
		}
		if postOnly {
			if r.Method != http.MethodPost {
				http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
				return false
			}
			if r.Header.Get("X-Nano-CSRF") != "1" {
				http.Error(w, "missing CSRF header", http.StatusForbidden)
				return false
			}
		}
		return true
	}

	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		if !guard(w, r, false) {
			return
		}
		if r.URL.Path != "/" {
			http.NotFound(w, r)
			return
		}
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		w.Header().Set("Cache-Control", "no-store")
		_, _ = w.Write([]byte(dashboardHTML))
	})

	mux.HandleFunc("/api/status", func(w http.ResponseWriter, r *http.Request) {
		if !guard(w, r, false) {
			return
		}
		servers, activeIdx, pinned, failovers, reason, switchedAt := pool.Snapshots()
		vStats := router.voice.Stats()
		mStats := router.media.Stats()
		inCall, paceMbps, bulkCnt := pacer.Status()
		memUsed, memTotal := readLinuxMemMB()

		hub.mu.RLock()
		hist := make([]HistoryPoint, len(hub.history))
		copy(hist, hub.history)
		rxMbps := hub.curRxMbps
		txMbps := hub.curTxMbps
		upSec := int64(time.Since(hub.startedAt).Seconds())
		hub.mu.RUnlock()

		resp := map[string]any{
			"version":          version,
			"uptimeSec":        upSec,
			"mtu":              mtu,
			"memUsedMB":        round1(memUsed),
			"memTotalMB":       round1(memTotal),
			"rxMbps":           round2(rxMbps),
			"txMbps":           round2(txMbps),
			"inCall":           inCall,
			"callBulkPaceMbps": paceMbps,
			"bulkConns":        bulkCnt,
			"bulkFastHits":     bulkDirectFast.Load(),
			"bulkRacedEscapes": bulkRacedEscapes.Load(),
			"videoMigrations":  router.migrations.Load(),
			"shadowSwaps":      router.voice.shadowSwaps.Load() + router.media.shadowSwaps.Load(),
			"activeIndex":      activeIdx,
			"pinned":           pinned,
			"failoverCount":    failovers,
			"lastSwitchReason": reason,
			"lastSwitchAgoSec": int64(time.Since(switchedAt).Seconds()),
			"voice":            vStats,
			"media":            mStats,
			"servers":          servers,
			"history":          hist,
		}
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("Cache-Control", "no-store")
		_ = json.NewEncoder(w).Encode(resp)
	})

	mux.HandleFunc("/api/rehunt", func(w http.ResponseWriter, r *http.Request) {
		if !guard(w, r, true) {
			return
		}
		router.Rehunt("manual web rehunt")
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"ok":true}`))
	})

	mux.HandleFunc("/api/switch", func(w http.ResponseWriter, r *http.Request) {
		if !guard(w, r, true) {
			return
		}
		var req struct {
			Index int  `json:"index"`
			Pin   bool `json:"pin"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		if err := pool.SwitchTo(req.Index, req.Pin, "manual switch via web"); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"ok":true}`))
	})

	mux.HandleFunc("/api/mode", func(w http.ResponseWriter, r *http.Request) {
		if !guard(w, r, true) {
			return
		}
		var req struct {
			Pinned bool `json:"pinned"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		pool.SetPinned(req.Pinned)
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"ok":true}`))
	})

	mux.HandleFunc("/api/servers/add", func(w http.ResponseWriter, r *http.Request) {
		if !guard(w, r, true) {
			return
		}
		var req struct {
			Link      string `json:"link"`
			SwitchNow bool   `json:"switchNow"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		idx, err := pool.AddServerFromURI(req.Link, req.SwitchNow)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "index": idx})
	})

	mux.HandleFunc("/api/servers/remove", func(w http.ResponseWriter, r *http.Request) {
		if !guard(w, r, true) {
			return
		}
		var req struct {
			Index int `json:"index"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		if err := pool.RemoveBackup(req.Index); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"ok":true}`))
	})

	mux.HandleFunc("/api/reload", func(w http.ResponseWriter, r *http.Request) {
		if !guard(w, r, true) {
			return
		}
		if err := pool.ReloadFromDisk(); err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"ok":true}`))
	})

	ln, err := stdnet.Listen("tcp4", listenAddr)
	if err != nil {
		fmt.Fprintf(os.Stderr, "xray-nano web dashboard listen %s skipped: %v\n", listenAddr, err)
		return
	}
	fmt.Printf("xray-nano web dashboard ready at http://127.0.0.1:%d\n", ln.Addr().(*stdnet.TCPAddr).Port)
	srv := &http.Server{
		Handler:           mux,
		ReadHeaderTimeout: 5 * time.Second,
	}
	go func() { _ = srv.Serve(ln) }()
}

const dashboardHTML = `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>xray-bbr-nano Control Panel</title>
<style>
:root{--bg:#0b0f17;--card:#121926;--line:#1f2a3d;--txt:#e6edf7;--mut:#8b9bb4;--ok:#22c55e;--warn:#f59e0b;--bad:#ef4444;--acc:#38bdf8;--vio:#a78bfa}
*{box-sizing:border-box;margin:0;padding:0;font-family:system-ui,-apple-system,Segoe UI,Roboto,sans-serif}
body{background:var(--bg);color:var(--txt);padding:18px;max-width:1120px;margin:0 auto}
header{display:flex;flex-wrap:wrap;gap:12px;align-items:center;justify-content:space-between;margin-bottom:16px;padding-bottom:12px;border-bottom:1px solid var(--line)}
.brand{display:flex;align-items:center;gap:10px}
.brand h1{font-size:19px;font-weight:700;letter-spacing:.3px}
.pill{font-size:11px;padding:3px 9px;border-radius:999px;font-weight:600;border:1px solid var(--line);background:#172133;color:var(--acc)}
.pill.ok{color:var(--ok);border-color:rgba(34,197,94,.35);background:rgba(34,197,94,.1)}
.pill.warn{color:var(--warn);border-color:rgba(245,158,11,.35);background:rgba(245,158,11,.1)}
.pill.bad{color:var(--bad);border-color:rgba(239,68,68,.35);background:rgba(239,68,68,.1)}
.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(230px,1fr));gap:12px;margin-bottom:14px}
.card{background:var(--card);border:1px solid var(--line);border-radius:12px;padding:14px}
.k{font-size:11px;text-transform:uppercase;letter-spacing:.6px;color:var(--mut);margin-bottom:6px;display:flex;justify-content:space-between;align-items:center}
.v{font-size:24px;font-weight:700;font-variant-numeric:tabular-nums}
.sub{font-size:12px;color:var(--mut);margin-top:5px;font-variant-numeric:tabular-nums}
.charts{display:grid;grid-template-columns:1.35fr 1fr;gap:12px;margin-bottom:14px}
@media(max-width:820px){.charts{grid-template-columns:1fr}}
svg.plot{width:100%;height:150px;display:block;background:#0d131f;border-radius:8px;border:1px solid var(--line)}
.actions{display:flex;flex-wrap:wrap;gap:8px;margin-bottom:14px}
button{background:#1b263b;color:var(--txt);border:1px solid #2b3c5a;padding:8px 13px;border-radius:8px;cursor:pointer;font-size:13px;font-weight:600;transition:.15s}
button:hover{background:#253452;border-color:var(--acc)}
button.pri{background:rgba(56,189,248,.16);border-color:rgba(56,189,248,.5);color:var(--acc)}
button.dan{background:rgba(239,68,68,.12);border-color:rgba(239,68,68,.4);color:#fca5a5}
table{width:100%;border-collapse:collapse;font-size:13px}
th,td{text-align:left;padding:9px 8px;border-bottom:1px solid var(--line)}
th{font-size:11px;text-transform:uppercase;color:var(--mut);font-weight:600}
.addbox{display:flex;gap:8px;margin-top:12px;flex-wrap:wrap}
input[type=text]{flex:1;min-width:260px;background:#0d131f;border:1px solid var(--line);color:var(--txt);padding:8px 11px;border-radius:8px;font-size:13px}
.msg{font-size:12px;margin-top:8px;min-height:16px;color:var(--ok)}
.msg.err{color:var(--bad)}
</style>
</head>
<body>
<header>
  <div class="brand">
    <h1>xray-bbr-nano</h1>
    <span class="pill" id="ver">v1.2.0</span>
    <span class="pill ok" id="modePill">AUTO-FAILOVER</span>
  </div>
  <div style="font-size:12px;color:var(--mut)" id="metaLine">Connecting...</div>
</header>

<div class="grid">
  <div class="card">
    <div class="k"><span>Voice / Ping Carrier</span><span class="pill ok" id="vHealth">IDLE</span></div>
    <div class="v" id="vRtt">-- ms</div>
    <div class="sub" id="vSub">minRTT -- | retrans 0 | sessions 0</div>
  </div>
  <div class="card">
    <div class="k"><span>Media / Stream Carrier</span><span class="pill" id="mHealth">IDLE</span></div>
    <div class="v" id="mRtt">-- ms</div>
    <div class="sub" id="mSub">Isolated lane for 1080p/1440p60 video</div>
  </div>
  <div class="card">
    <div class="k"><span>Live Throughput</span><span class="pill" id="pacePill">UNLIMITED</span></div>
    <div class="v" id="spd">0.0 / 0.0 <span style="font-size:13px;color:var(--mut)">Mbps</span></div>
    <div class="sub" id="spdSub">Bulk TCP: 0 | MTU: 1460</div>
  </div>
  <div class="card">
    <div class="k"><span>Linux Nano RAM</span><span class="pill" id="foPill">0 failovers</span></div>
    <div class="v" id="ram">-- MB</div>
    <div class="sub" id="ramSub">Uptime: --</div>
  </div>
</div>

<div class="charts">
  <div class="card">
    <div class="k"><span>Voice RTT &amp; Jitter (last 120s)</span><span style="color:var(--acc)">Blue: Voice RTT &nbsp; <span style="color:var(--vio)">Purple: Media RTT</span></span></div>
    <svg class="plot" id="rttSvg" viewBox="0 0 600 150" preserveAspectRatio="none"></svg>
  </div>
  <div class="card">
    <div class="k"><span>Interface RX / TX (Mbps)</span><span style="color:var(--ok)">Green: RX &nbsp; <span style="color:var(--warn)">Amber: TX</span></span></div>
    <svg class="plot" id="spdSvg" viewBox="0 0 460 150" preserveAspectRatio="none"></svg>
  </div>
</div>

<div class="card">
  <div class="k"><span>Multi-VPS Smart Pool &amp; Failover</span><span id="swInfo"></span></div>
  <div class="actions">
    <button class="pri" onclick="post('/api/rehunt',{})">Re-hunt Clean ECMP Route</button>
    <button id="pinBtn" onclick="togglePin()">Unlock Auto-Failover</button>
    <button onclick="post('/api/reload',{})">Reload Disk Config</button>
  </div>
  <table>
    <thead><tr><th>#</th><th>Server</th><th>Endpoint</th><th>SNI</th><th>TCP RTT</th><th>Status</th><th>Action</th></tr></thead>
    <tbody id="srvBody"></tbody>
  </table>
  <div class="addbox">
    <input type="text" id="newLink" placeholder="Paste vless:// REALITY link to add backup server...">
    <button class="pri" onclick="addSrv(false)">+ Add Backup</button>
    <button onclick="addSrv(true)">+ Add &amp; Switch</button>
  </div>
  <div class="msg" id="msg"></div>
</div>

<script>
let state = { pinned: false };
const $ = id => document.getElementById(id);
function setMsg(t, isErr){ const el=$('msg'); el.textContent=t; el.className='msg'+(isErr?' err':''); }
async function post(url, body){
  try{
    const r = await fetch(url,{method:'POST',headers:{'Content-Type':'application/json','X-Nano-CSRF':'1'},body:JSON.stringify(body)});
    if(!r.ok){ setMsg(await r.text(), true); return; }
    setMsg('Done ('+url+')', false);
    tick();
  }catch(e){ setMsg(String(e), true); }
}
function togglePin(){ post('/api/mode',{pinned:!state.pinned}); }
function addSrv(sw){
  const v=$('newLink').value.trim(); if(!v) return;
  post('/api/servers/add',{link:v,switchNow:sw});
  $('newLink').value='';
}
function fmtUp(s){
  const h=Math.floor(s/3600), m=Math.floor((s%3600)/60), sc=s%60;
  return (h?h+'h ':'')+(m?m+'m ':'')+sc+'s';
}
function drawPlot(svg, W, H, series, maxFloor){
  let mx = maxFloor;
  series.forEach(s => s.vals.forEach(v => { if(v>mx) mx=v; }));
  mx *= 1.15;
  let html = '';
  for(let g=1; g<=3; g++){
    const y = (H - (g/4)*H).toFixed(1);
    html += '<line x1="0" y1="'+y+'" x2="'+W+'" y2="'+y+'" stroke="#1c2638" stroke-width="1"/>';
    html += '<text x="6" y="'+(parseFloat(y)-3)+'" fill="#64748b" font-size="10">'+(mx*g/4).toFixed(0)+'</text>';
  }
  series.forEach(s => {
    const n = s.vals.length; if(n<2) return;
    let pts = '';
    for(let i=0;i<n;i++){
      const x = (i/(n-1))*W;
      const y = H - Math.min(1, s.vals[i]/mx)*(H-10) - 5;
      pts += x.toFixed(1)+','+y.toFixed(1)+' ';
    }
    html += '<polyline fill="none" stroke="'+s.color+'" stroke-width="'+s.w+'" points="'+pts.trim()+'"/>';
  });
  svg.innerHTML = html;
}
function badgeClass(h){ return h==='FLAT'||h==='CLEAN'?'pill ok':h==='ELEVATED'?'pill warn':h==='DEGRADED'?'pill bad':'pill'; }
async function tick(){
  try{
    const d = await (await fetch('/api/status')).json();
    state.pinned = d.pinned;
    $('ver').textContent = 'v'+d.version;
    $('modePill').textContent = d.pinned ? 'PINNED MANUAL' : 'AUTO-FAILOVER';
    $('modePill').className = d.pinned ? 'pill warn' : 'pill ok';
    $('pinBtn').textContent = d.pinned ? 'Enable Auto-Failover' : 'Lock Current Server';
    $('metaLine').textContent = 'MTU '+d.mtu+' | Uptime '+fmtUp(d.uptimeSec)+' | Last switch: '+d.lastSwitchReason;

    const v = d.voice, m = d.media;
    $('vHealth').textContent = v.health; $('vHealth').className = badgeClass(v.health);
    $('vRtt').textContent = v.active ? (v.srttMs.toFixed(1)+' ms') : 'Idle';
    $('vSub').textContent = v.active ? ('var +/-'+v.rttVarMs.toFixed(1)+'ms | min '+v.minRTTMs.toFixed(1)+'ms | ret '+v.totalRetrans+' | sess '+v.sessions) : 'Ready for Discord Voice / Games';

    $('mHealth').textContent = m.health; $('mHealth').className = badgeClass(m.health);
    $('mRtt').textContent = m.active ? (m.srttMs.toFixed(1)+' ms') : 'Idle';
    $('mSub').textContent = m.active ? ('var +/-'+m.rttVarMs.toFixed(1)+'ms | rx '+m.bytesRecvMB.toFixed(1)+'MB | sess '+m.sessions+' | mig '+d.videoMigrations) : ('Isolated video lane | migrations: '+d.videoMigrations);

    $('spd').innerHTML = d.rxMbps.toFixed(1)+' / '+d.txMbps.toFixed(1)+' <span style="font-size:13px;color:var(--mut)">Mbps</span>';
    $('pacePill').textContent = (d.inCall && d.callBulkPaceMbps>0) ? ('CALL-SAFE '+d.callBulkPaceMbps+'M') : 'UNLIMITED';
    $('pacePill').className = (d.inCall && d.callBulkPaceMbps>0) ? 'pill ok' : 'pill';
    $('spdSub').textContent = 'Bulk: '+d.bulkConns+' | ECMP fast:'+d.bulkFastHits+' esc:'+d.bulkRacedEscapes+' | shadows:'+d.shadowSwaps;

    $('ram').textContent = d.memUsedMB.toFixed(1)+' / '+d.memTotalMB.toFixed(0)+' MB';
    $('foPill').textContent = d.failoverCount+' failovers';
    $('ramSub').textContent = 'Uptime: '+fmtUp(d.uptimeSec);

    drawPlot($('rttSvg'), 600, 150, [
      {vals: d.history.map(p=>p.mRtt), color:'#a78bfa', w:1.8},
      {vals: d.history.map(p=>p.vRtt), color:'#38bdf8', w:2.4}
    ], 80);
    drawPlot($('spdSvg'), 460, 150, [
      {vals: d.history.map(p=>p.rxMbps), color:'#22c55e', w:2.2},
      {vals: d.history.map(p=>p.txMbps), color:'#f59e0b', w:2.0}
    ], 10);

    $('swInfo').textContent = 'Active: '+(d.servers[d.activeIndex]?d.servers[d.activeIndex].name:'-');
    $('srvBody').innerHTML = d.servers.map(s => {
      const st = s.active ? '<span class="pill ok">ACTIVE</span>' : (s.alive ? '<span class="pill">STANDBY</span>' : '<span class="pill bad">DOWN</span>');
      const rtt = s.probeRTTMs > 0 ? s.probeRTTMs.toFixed(1)+' ms' : '--';
      const del = s.primary ? '' : ' <button class="dan" onclick="post(\'/api/servers/remove\',{index:'+s.index+'})">Del</button>';
      const sw = s.active ? '' : '<button class="pri" onclick="post(\'/api/switch\',{index:'+s.index+',pin:true})">Use</button>';
      return '<tr><td>'+s.index+'</td><td><b>'+s.name.replace(/</g,'&lt;')+'</b>'+(s.primary?' <span style="color:var(--mut);font-size:11px">(Primary)</span>':'')+'</td><td>'+s.remoteAddr+'</td><td>'+s.remoteSNI+'</td><td>'+rtt+'</td><td>'+st+'</td><td>'+sw+del+'</td></tr>';
    }).join('');
  }catch(e){}
}
tick(); setInterval(tick, 1000);
</script>
</body>
</html>`
