package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"sort"
	"strings"
	"sync"
	"time"

	"tailscale.com/client/local"
	"tailscale.com/ipn/ipnstate"
	"tailscale.com/tsnet"
)

const tsnetBridgeVersion = "1.1.0-tsnet-userspace-android-netmon"

type PeerInfo struct {
	ID           string   `json:"id"`
	Hostname     string   `json:"hostname"`
	DNSName      string   `json:"dnsName"`
	TailscaleIPs []string `json:"tailscaleIps"`
	Online       bool     `json:"online"`
	OS           string   `json:"os"`
	IsPureRead   bool     `json:"isPureRead"`
	IsRecording  bool     `json:"isRecording"`
}

type NodeStatusSnapshot struct {
	Running         bool       `json:"running"`
	BackendState    string     `json:"backendState"`
	AuthURL         string     `json:"authUrl"`
	Hostname        string     `json:"hostname"`
	StateDir        string     `json:"stateDir"`
	TailscaleIPs    []string   `json:"tailscaleIps"`
	SelfDNSName     string     `json:"selfDnsName"`
	Peers           []PeerInfo `json:"peers"`
	ActiveForwards  []int      `json:"activeForwards"`
	ActiveProxies   []int      `json:"activeProxies"`
	RecentLogs      []string   `json:"recentLogs"`
	Error           string     `json:"error"`
	BridgeVersion   string     `json:"bridgeVersion"`
	UserspaceNoVpn  bool       `json:"userspaceNoVpn"`
}

type forwardServerEntry struct {
	tsPort      int
	localTarget string
	listener    net.Listener
	cancel      context.CancelFunc
}

type localProxyEntry struct {
	localPort  int
	remoteAddr string
	listener   net.Listener
	cancel     context.CancelFunc
}

type bridgeManager struct {
	mu             sync.Mutex
	server         *tsnet.Server
	localClient    *local.Client
	ctx            context.Context
	cancel         context.CancelFunc
	hostname       string
	stateDir       string
	backendState   string
	authURL        string
	lastError      string
	tailscaleIPs   []string
	selfDNSName    string
	peers          []PeerInfo
	logs           []string
	forwards       map[int]*forwardServerEntry
	proxies        map[int]*localProxyEntry
	proxiesByAddr  map[string]int
}

var globalBridge = newBridgeManager()

func newBridgeManager() *bridgeManager {
	return &bridgeManager{
		backendState:  "Stopped",
		forwards:      make(map[int]*forwardServerEntry),
		proxies:       make(map[int]*localProxyEntry),
		proxiesByAddr: make(map[string]int),
	}
}

func (m *bridgeManager) appendLog(format string, args ...any) {
	line := strings.TrimSpace(fmt.Sprintf(format, args...))
	if line == "" {
		return
	}
	// Never retain auth keys if accidentally echoed.
	if strings.Contains(line, "tskey-") {
		line = "[redacted authkey log]"
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if strings.Contains(line, "https://login.tailscale.com/") {
		for _, tok := range strings.Fields(line) {
			if strings.HasPrefix(tok, "https://login.tailscale.com/") {
				m.authURL = strings.TrimRight(tok, ".,);]")
				break
			}
		}
	}
	const maxLogs = 40
	m.logs = append(m.logs, line)
	if len(m.logs) > maxLogs {
		m.logs = m.logs[len(m.logs)-maxLogs:]
	}
}

func (m *bridgeManager) startNode(stateDir, hostname, authKey string) map[string]any {
	stateDir = strings.TrimSpace(stateDir)
	hostname = sanitizeHostname(hostname)
	authKey = strings.TrimSpace(authKey)

	if stateDir == "" {
		return map[string]any{"ok": false, "error": "stateDir is required"}
	}
	if err := os.MkdirAll(stateDir, 0o700); err != nil {
		return map[string]any{"ok": false, "error": fmt.Sprintf("mkdir stateDir: %v", err)}
	}

	m.mu.Lock()
	if m.server != nil && m.stateDir == stateDir && m.hostname == hostname {
		m.mu.Unlock()
		return map[string]any{
			"ok":           true,
			"alreadyAlive": true,
			"hostname":     hostname,
			"stateDir":     stateDir,
			"status":       m.getStatusSnapshot(),
		}
	}
	m.mu.Unlock()

	// Tear down any previous node before bringing up a new one.
	m.stopNode()

	// Android 11+: register a netlink-free interface getter before netmon starts.
	installPlatformHooks(stateDir)

	ctx, cancel := context.WithCancel(context.Background())
	srv := &tsnet.Server{
		Dir:      stateDir,
		Hostname: hostname,
		AuthKey:  authKey,
		Logf:     m.appendLog,
		UserLogf: m.appendLog,
	}

	if err := srv.Start(); err != nil {
		cancel()
		_ = srv.Close()
		m.mu.Lock()
		m.lastError = err.Error()
		m.backendState = "Stopped"
		m.mu.Unlock()
		return map[string]any{"ok": false, "error": fmt.Sprintf("tsnet start: %v", err)}
	}

	lc, err := srv.LocalClient()
	if err != nil {
		cancel()
		_ = srv.Close()
		m.mu.Lock()
		m.lastError = err.Error()
		m.backendState = "Stopped"
		m.mu.Unlock()
		return map[string]any{"ok": false, "error": fmt.Sprintf("tsnet local client: %v", err)}
	}

	m.mu.Lock()
	m.server = srv
	m.localClient = lc
	m.ctx = ctx
	m.cancel = cancel
	m.hostname = hostname
	m.stateDir = stateDir
	m.backendState = "Starting"
	m.authURL = ""
	m.lastError = ""
	m.tailscaleIPs = nil
	m.selfDNSName = ""
	m.peers = nil
	m.mu.Unlock()

	go m.bringUpAndMonitor(ctx, srv, lc)

	return map[string]any{
		"ok":       true,
		"hostname": hostname,
		"stateDir": stateDir,
		"status":   m.getStatusSnapshot(),
	}
}

func (m *bridgeManager) bringUpAndMonitor(ctx context.Context, srv *tsnet.Server, lc *local.Client) {
	// Trigger Up in background so control-plane login / interactive AuthURL begins immediately.
	go func() {
		upCtx, upCancel := context.WithTimeout(ctx, 10*time.Minute)
		defer upCancel()
		st, err := srv.Up(upCtx)
		if err != nil && !errors.Is(err, context.Canceled) {
			m.mu.Lock()
			if m.server == srv {
				m.lastError = err.Error()
			}
			m.mu.Unlock()
			return
		}
		if st != nil {
			m.applyStatus(srv, st)
		}
	}()

	ticker := time.NewTicker(1500 * time.Millisecond)
	defer ticker.Stop()
	for {
		m.refreshStatusOnce(ctx, srv, lc)
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
	}
}

func (m *bridgeManager) refreshStatusOnce(ctx context.Context, srv *tsnet.Server, lc *local.Client) {
	if srv == nil || lc == nil {
		return
	}
	callCtx, cancel := context.WithTimeout(ctx, 900*time.Millisecond)
	defer cancel()
	st, err := lc.Status(callCtx)
	if err != nil || st == nil {
		return
	}
	m.applyStatus(srv, st)
}

func (m *bridgeManager) applyStatus(srv *tsnet.Server, st *ipnstate.Status) {
	ips := make([]string, 0, len(st.TailscaleIPs))
	for _, addr := range st.TailscaleIPs {
		if addr.IsValid() {
			ips = append(ips, addr.String())
		}
	}
	selfDNS := ""
	if st.Self != nil {
		selfDNS = strings.TrimSuffix(st.Self.DNSName, ".")
		if len(ips) == 0 {
			for _, addr := range st.Self.TailscaleIPs {
				if addr.IsValid() {
					ips = append(ips, addr.String())
				}
			}
		}
	}

	peers := make([]PeerInfo, 0, len(st.Peer))
	for _, peer := range st.Peer {
		if peer == nil {
			continue
		}
		pIPs := make([]string, 0, len(peer.TailscaleIPs))
		for _, addr := range peer.TailscaleIPs {
			if addr.IsValid() {
				pIPs = append(pIPs, addr.String())
			}
		}
		host := strings.TrimSpace(peer.HostName)
		lowerHost := strings.ToLower(host)
		peers = append(peers, PeerInfo{
			ID:           string(peer.ID),
			Hostname:     host,
			DNSName:      strings.TrimSuffix(peer.DNSName, "."),
			TailscaleIPs: pIPs,
			Online:       peer.Online,
			OS:           peer.OS,
			IsPureRead:   strings.Contains(lowerHost, "pureread"),
			IsRecording:  strings.Contains(lowerHost, "recording"),
		})
	}
	sort.Slice(peers, func(i, j int) bool {
		if peers[i].Online != peers[j].Online {
			return peers[i].Online
		}
		return strings.ToLower(peers[i].Hostname) < strings.ToLower(peers[j].Hostname)
	})

	m.mu.Lock()
	defer m.mu.Unlock()
	if m.server != srv {
		return
	}
	if st.BackendState != "" {
		m.backendState = st.BackendState
	}
	if st.AuthURL != "" {
		m.authURL = st.AuthURL
	} else if st.BackendState == "Running" {
		m.authURL = ""
	}
	m.tailscaleIPs = ips
	m.selfDNSName = selfDNS
	m.peers = peers
	if st.BackendState == "Running" {
		m.lastError = ""
	}
}

func (m *bridgeManager) stopNode() map[string]any {
	m.mu.Lock()
	cancel := m.cancel
	srv := m.server
	forwards := m.forwards
	proxies := m.proxies

	m.server = nil
	m.localClient = nil
	m.ctx = nil
	m.cancel = nil
	m.backendState = "Stopped"
	m.authURL = ""
	m.tailscaleIPs = nil
	m.selfDNSName = ""
	m.peers = nil
	m.forwards = make(map[int]*forwardServerEntry)
	m.proxies = make(map[int]*localProxyEntry)
	m.proxiesByAddr = make(map[string]int)
	m.mu.Unlock()

	for _, f := range forwards {
		f.cancel()
		_ = f.listener.Close()
	}
	for _, p := range proxies {
		p.cancel()
		_ = p.listener.Close()
	}
	if cancel != nil {
		cancel()
	}
	if srv != nil {
		_ = srv.Close()
	}
	return map[string]any{"ok": true, "stopped": true}
}

func (m *bridgeManager) getStatusSnapshot() NodeStatusSnapshot {
	m.mu.Lock()
	srv := m.server
	lc := m.localClient
	ctx := m.ctx
	m.mu.Unlock()

	if srv != nil && lc != nil && ctx != nil {
		m.refreshStatusOnce(ctx, srv, lc)
	}

	m.mu.Lock()
	defer m.mu.Unlock()

	fwPorts := make([]int, 0, len(m.forwards))
	for port := range m.forwards {
		fwPorts = append(fwPorts, port)
	}
	sort.Ints(fwPorts)

	prPorts := make([]int, 0, len(m.proxies))
	for port := range m.proxies {
		prPorts = append(prPorts, port)
	}
	sort.Ints(prPorts)

	ips := append([]string(nil), m.tailscaleIPs...)
	if ips == nil {
		ips = []string{}
	}
	peers := append([]PeerInfo(nil), m.peers...)
	if peers == nil {
		peers = []PeerInfo{}
	}
	logs := append([]string(nil), m.logs...)
	if logs == nil {
		logs = []string{}
	}

	return NodeStatusSnapshot{
		Running:        m.server != nil,
		BackendState:   m.backendState,
		AuthURL:        m.authURL,
		Hostname:       m.hostname,
		StateDir:       m.stateDir,
		TailscaleIPs:   ips,
		SelfDNSName:    m.selfDNSName,
		Peers:          peers,
		ActiveForwards: fwPorts,
		ActiveProxies:  prPorts,
		RecentLogs:     logs,
		Error:          m.lastError,
		BridgeVersion:  tsnetBridgeVersion,
		UserspaceNoVpn: true,
	}
}

func (m *bridgeManager) startForwardServer(tsPort int, localTarget string) map[string]any {
	if tsPort <= 0 || tsPort > 65535 {
		return map[string]any{"ok": false, "error": "invalid tsPort"}
	}
	localTarget = strings.TrimSpace(localTarget)
	if localTarget == "" {
		return map[string]any{"ok": false, "error": "localTarget is required"}
	}

	m.mu.Lock()
	srv := m.server
	parentCtx := m.ctx
	if srv == nil || parentCtx == nil {
		m.mu.Unlock()
		return map[string]any{"ok": false, "error": "tsnet node is not started"}
	}
	if old, exists := m.forwards[tsPort]; exists {
		old.cancel()
		_ = old.listener.Close()
		delete(m.forwards, tsPort)
	}
	m.mu.Unlock()

	ln, err := srv.Listen("tcp", fmt.Sprintf(":%d", tsPort))
	if err != nil {
		return map[string]any{"ok": false, "error": fmt.Sprintf("tsnet listen :%d failed: %v", tsPort, err)}
	}

	fCtx, fCancel := context.WithCancel(parentCtx)
	entry := &forwardServerEntry{
		tsPort:      tsPort,
		localTarget: localTarget,
		listener:    ln,
		cancel:      fCancel,
	}

	m.mu.Lock()
	if m.server != srv {
		m.mu.Unlock()
		fCancel()
		_ = ln.Close()
		return map[string]any{"ok": false, "error": "tsnet node restarted"}
	}
	m.forwards[tsPort] = entry
	m.mu.Unlock()

	go acceptAndPipe(fCtx, ln, func(dialCtx context.Context) (net.Conn, error) {
		var d net.Dialer
		return d.DialContext(dialCtx, "tcp", localTarget)
	})

	return map[string]any{
		"ok":          true,
		"tsPort":      tsPort,
		"localTarget": localTarget,
	}
}

func (m *bridgeManager) stopForwardServer(tsPort int) map[string]any {
	m.mu.Lock()
	entry, ok := m.forwards[tsPort]
	if ok {
		delete(m.forwards, tsPort)
	}
	m.mu.Unlock()
	if ok {
		entry.cancel()
		_ = entry.listener.Close()
	}
	return map[string]any{"ok": true, "stopped": ok, "tsPort": tsPort}
}

func (m *bridgeManager) startLocalProxy(remoteAddr string) map[string]any {
	remoteAddr = strings.TrimSpace(remoteAddr)
	if remoteAddr == "" {
		return map[string]any{"ok": false, "error": "remoteAddr is required"}
	}

	m.mu.Lock()
	srv := m.server
	parentCtx := m.ctx
	if srv == nil || parentCtx == nil {
		m.mu.Unlock()
		return map[string]any{"ok": false, "error": "tsnet node is not started"}
	}
	if existingPort, ok := m.proxiesByAddr[remoteAddr]; ok {
		if _, alive := m.proxies[existingPort]; alive {
			m.mu.Unlock()
			return map[string]any{
				"ok":         true,
				"localPort":  existingPort,
				"localUrl":   fmt.Sprintf("http://127.0.0.1:%d", existingPort),
				"remoteAddr": remoteAddr,
				"reused":     true,
			}
		}
	}
	m.mu.Unlock()

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return map[string]any{"ok": false, "error": fmt.Sprintf("listen loopback failed: %v", err)}
	}
	tcpAddr, ok := ln.Addr().(*net.TCPAddr)
	if !ok {
		_ = ln.Close()
		return map[string]any{"ok": false, "error": "unexpected loopback listener address"}
	}
	localPort := tcpAddr.Port
	pCtx, pCancel := context.WithCancel(parentCtx)
	entry := &localProxyEntry{
		localPort:  localPort,
		remoteAddr: remoteAddr,
		listener:   ln,
		cancel:     pCancel,
	}

	m.mu.Lock()
	if m.server != srv {
		m.mu.Unlock()
		pCancel()
		_ = ln.Close()
		return map[string]any{"ok": false, "error": "tsnet node restarted"}
	}
	m.proxies[localPort] = entry
	m.proxiesByAddr[remoteAddr] = localPort
	m.mu.Unlock()

	go acceptAndPipe(pCtx, ln, func(dialCtx context.Context) (net.Conn, error) {
		return srv.Dial(dialCtx, "tcp", remoteAddr)
	})

	return map[string]any{
		"ok":         true,
		"localPort":  localPort,
		"localUrl":   fmt.Sprintf("http://127.0.0.1:%d", localPort),
		"remoteAddr": remoteAddr,
		"reused":     false,
	}
}

func (m *bridgeManager) stopLocalProxy(localPort int) map[string]any {
	m.mu.Lock()
	entry, ok := m.proxies[localPort]
	if ok {
		delete(m.proxies, localPort)
		if mapped, exists := m.proxiesByAddr[entry.remoteAddr]; exists && mapped == localPort {
			delete(m.proxiesByAddr, entry.remoteAddr)
		}
	}
	m.mu.Unlock()
	if ok {
		entry.cancel()
		_ = entry.listener.Close()
	}
	return map[string]any{"ok": true, "stopped": ok, "localPort": localPort}
}

func (m *bridgeManager) dialCheck(remoteAddr string, timeoutMs int) map[string]any {
	remoteAddr = strings.TrimSpace(remoteAddr)
	if remoteAddr == "" {
		return map[string]any{"ok": false, "reachable": false, "error": "remoteAddr is required"}
	}
	if timeoutMs <= 0 {
		timeoutMs = 5000
	}
	if timeoutMs > 30000 {
		timeoutMs = 30000
	}
	m.mu.Lock()
	srv := m.server
	parentCtx := m.ctx
	m.mu.Unlock()
	if srv == nil || parentCtx == nil {
		return map[string]any{"ok": false, "reachable": false, "error": "tsnet node is not started"}
	}

	ctx, cancel := context.WithTimeout(parentCtx, time.Duration(timeoutMs)*time.Millisecond)
	defer cancel()
	started := time.Now()
	conn, err := srv.Dial(ctx, "tcp", remoteAddr)
	if err != nil {
		return map[string]any{
			"ok":        true,
			"reachable": false,
			"rttMs":     time.Since(started).Milliseconds(),
			"error":     err.Error(),
		}
	}
	_ = conn.Close()
	return map[string]any{
		"ok":        true,
		"reachable": true,
		"rttMs":     time.Since(started).Milliseconds(),
	}
}

func acceptAndPipe(ctx context.Context, ln net.Listener, dialFn func(context.Context) (net.Conn, error)) {
	for {
		inConn, err := ln.Accept()
		if err != nil {
			if ctx.Err() != nil || errors.Is(err, net.ErrClosed) {
				return
			}
			continue
		}
		go func(src net.Conn) {
			defer src.Close()
			dialCtx, cancel := context.WithTimeout(ctx, 15*time.Second)
			dst, err := dialFn(dialCtx)
			cancel()
			if err != nil {
				return
			}
			defer dst.Close()
			pipeConns(src, dst)
		}(inConn)
	}
}

func pipeConns(a, b net.Conn) {
	var wg sync.WaitGroup
	wg.Add(2)
	copyOne := func(dst, src net.Conn) {
		defer wg.Done()
		buf := make([]byte, 64*1024)
		_, _ = io.CopyBuffer(dst, src, buf)
		if tc, ok := dst.(interface{ CloseWrite() error }); ok {
			_ = tc.CloseWrite()
		}
	}
	go copyOne(a, b)
	go copyOne(b, a)
	wg.Wait()
}

func sanitizeHostname(raw string) string {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return "pureread-node"
	}
	var b strings.Builder
	for _, r := range trimmed {
		switch {
		case (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '-':
			b.WriteRune(r)
		case r == '_' || r == ' ':
			b.WriteRune('-')
		}
		if b.Len() >= 48 {
			break
		}
	}
	clean := strings.Trim(b.String(), "-")
	if clean == "" {
		return "pureread-node"
	}
	return clean
}

func marshalJSON(v any) string {
	data, err := json.Marshal(v)
	if err != nil {
		return fmt.Sprintf(`{"ok":false,"error":%q}`, err.Error())
	}
	return string(data)
}
