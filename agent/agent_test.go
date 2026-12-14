package agent

import (
	"bytes"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"mavlink-device-router-service/devcert"
	"mavlink-device-router-service/mtls"
	"mavlink-device-router-service/router"
	"mavlink-device-router-service/tunnel"
)

const (
	serverDNS      = "router.local"
	heartbeatV1Hex = "fe09000101000000000002038104030525"
	heartbeatV2Hex = "fd0900000001010000000000000002038104039fe6"
)

type idRec struct{ id, role string }

type env struct {
	ca     *devcert.CA
	pool   *x509.CertPool
	cert   tls.Certificate
	dir    string
	caFile string
	crt    string
	key    string
	fps    map[string]string
	certs  map[string]tls.Certificate
	roles  map[string]string
}

func setupEnv(t *testing.T, ids ...idRec) *env {
	t.Helper()
	dir := t.TempDir()
	ca, err := devcert.InitCA(filepath.Join(dir, "ca"))
	if err != nil {
		t.Fatal(err)
	}
	srv := filepath.Join(dir, "server")
	if err := ca.IssueServer(srv, serverDNS, devcert.LeafValidity()); err != nil {
		t.Fatal(err)
	}
	cert, err := tls.LoadX509KeyPair(filepath.Join(srv, "server.pem"), filepath.Join(srv, "server.key"))
	if err != nil {
		t.Fatal(err)
	}
	pem, err := os.ReadFile(filepath.Join(dir, "ca", "ca.pem"))
	if err != nil {
		t.Fatal(err)
	}
	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM(pem) {
		t.Fatal("ca")
	}
	e := &env{
		ca: ca, pool: pool, cert: cert, dir: dir,
		caFile: filepath.Join(dir, "ca", "ca.pem"),
		crt:    filepath.Join(srv, "server.pem"),
		key:    filepath.Join(srv, "server.key"),
		fps:    map[string]string{},
		certs:  map[string]tls.Certificate{},
		roles:  map[string]string{},
	}
	for _, rec := range ids {
		out := filepath.Join(dir, rec.id)
		fp, err := ca.IssueClient(out, rec.id, rec.role, devcert.LeafValidity())
		if err != nil {
			t.Fatal(err)
		}
		c, err := tls.LoadX509KeyPair(filepath.Join(out, "client.pem"), filepath.Join(out, "client.key"))
		if err != nil {
			t.Fatal(err)
		}
		e.fps[rec.id] = fp
		e.certs[rec.id] = c
		e.roles[rec.id] = rec.role
	}
	return e
}

func (e *env) startRouter(t *testing.T, grants [][2]string) *router.Router {
	t.Helper()
	r := router.New(e.cert, e.pool)
	if err := r.Listen("127.0.0.1:0"); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = r.Close() })
	r.Apply(e.routerFile(t, grants))
	return r
}

func (e *env) routerFile(t *testing.T, grants [][2]string) *router.File {
	t.Helper()
	dir := t.TempDir()
	var idents string
	idents += "identities:\n"
	for id, fp := range e.fps {
		idents += fmt.Sprintf("  - id: %s\n    role: %s\n    fingerprint: %s\n", id, e.roles[id], fp)
	}
	var gbody string
	gbody += "grants:\n"
	if len(grants) == 0 {
		gbody += "  []\n"
	}
	for _, g := range grants {
		gbody += fmt.Sprintf("  - dm_link: %s\n    gcs: %s\n    mode: full-duplex\n", g[0], g[1])
	}
	identPath := filepath.Join(dir, "identities.yaml")
	grantPath := filepath.Join(dir, "grants.yaml")
	if err := os.WriteFile(identPath, []byte(idents), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(grantPath, []byte(gbody), 0o644); err != nil {
		t.Fatal(err)
	}
	f, err := router.LoadFiles(identPath, grantPath)
	if err != nil {
		t.Fatal(err)
	}
	return f
}

func (e *env) deviceTLS(id string) *tls.Config {
	return &tls.Config{
		MinVersion:   tls.VersionTLS12,
		Certificates: []tls.Certificate{e.certs[id]},
		RootCAs:      e.pool,
		ServerName:   serverDNS,
	}
}

func (e *env) agentFile(routerAddr string) File {
	return File{
		Router:     routerAddr,
		ServerName: serverDNS,
		CAFile:     e.caFile,
		CertFile:   filepath.Join(e.dir, "device-a", "client.pem"),
		KeyFile:    filepath.Join(e.dir, "device-a", "client.key"),
		ID:         "device-a",
		Link:       LinkConfig{Mode: modeUDP, UDPMode: udpClient, Address: "127.0.0.1:14550"},
	}
}

type gcsClient struct {
	conn net.Conn
	rd   *tunnel.Reader
}

func dialGCS(t *testing.T, r *router.Router, e *env, id string) *gcsClient {
	t.Helper()
	c, err := tls.Dial("tcp", r.Addr().String(), &tls.Config{
		MinVersion:   tls.VersionTLS12,
		Certificates: []tls.Certificate{e.certs[id]},
		RootCAs:      e.pool,
		ServerName:   serverDNS,
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = c.Close() })
	writeTunnel(t, c, tunnel.Hello{Role: tunnel.RoleGCS, ID: id})
	cl := &gcsClient{conn: c, rd: tunnel.NewReader(c)}
	waitRouter(t, r, id)
	return cl
}

func writeTunnel(t *testing.T, c net.Conn, msg tunnel.Message) {
	t.Helper()
	wire, err := tunnel.Encode(msg)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := c.Write(wire); err != nil {
		t.Fatal(err)
	}
}

func (c *gcsClient) write(t *testing.T, msg tunnel.Message) {
	t.Helper()
	writeTunnel(t, c.conn, msg)
}

func (c *gcsClient) read(t *testing.T) tunnel.Message {
	t.Helper()
	_ = c.conn.SetReadDeadline(time.Now().Add(2 * time.Second))
	msg, err := c.rd.ReadMessage()
	if err != nil {
		t.Fatal(err)
	}
	return msg
}

func (c *gcsClient) readNone(t *testing.T, d time.Duration) {
	t.Helper()
	_ = c.conn.SetReadDeadline(time.Now().Add(d))
	n, err := c.conn.Read(make([]byte, 1))
	_ = c.conn.SetReadDeadline(time.Time{})
	if n > 0 {
		t.Fatal("unexpected bytes")
	}
	var netErr net.Error
	if errors.As(err, &netErr) && netErr.Timeout() {
		return
	}
	t.Fatalf("read: %v", err)
}

func openOK(t *testing.T, gcs *gcsClient, deviceID string) uint32 {
	t.Helper()
	gcs.write(t, tunnel.OpenSession{DMLinkID: deviceID})
	msg := gcs.read(t)
	ok, good := msg.(tunnel.SessionOK)
	if !good || ok.Session == 0 || ok.DMLinkID != deviceID {
		t.Fatalf("SESSION_OK = %#v", msg)
	}
	return ok.Session
}

func waitRouter(t *testing.T, r *router.Router, id string) {
	t.Helper()
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if r.Connected(id) {
			return
		}
		time.Sleep(time.Millisecond)
	}
	t.Fatalf("%s not connected", id)
}

func waitDisconnected(t *testing.T, r *router.Router, id string) {
	t.Helper()
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if !r.Connected(id) {
			return
		}
		time.Sleep(time.Millisecond)
	}
	t.Fatalf("%s still connected", id)
}

func heartbeat(t *testing.T) []byte {
	t.Helper()
	return mustHex(t, heartbeatV1Hex)
}

// largeMAVLinkFrame is one v1 frame, msgid 0, CRC_EXTRA 50, longer than a 256-byte Read.
func largeMAVLinkFrame(t *testing.T) []byte {
	t.Helper()
	const payloadLen = 250 // 8 + 250 = 258
	payload := make([]byte, payloadLen)
	buf := []byte{0xfe, byte(payloadLen), 0, 1, 1, 0}
	buf = append(buf, payload...)
	crc := crc16MCRF4XX(buf[1:], 50)
	return append(buf, byte(crc), byte(crc>>8))
}

func crc16MCRF4XX(data []byte, extra byte) uint16 {
	crc := uint16(0xffff)
	for _, b := range data {
		tmp := b ^ byte(crc&0xff)
		tmp ^= tmp << 4
		crc = crc>>8 ^ uint16(tmp)<<8 ^ uint16(tmp)<<3 ^ uint16(tmp)>>4
	}
	tmp := extra ^ byte(crc&0xff)
	tmp ^= tmp << 4
	return crc>>8 ^ uint16(tmp)<<8 ^ uint16(tmp)<<3 ^ uint16(tmp)>>4
}

func mustHex(t *testing.T, s string) []byte {
	t.Helper()
	b, err := hex.DecodeString(s)
	if err != nil {
		t.Fatal(err)
	}
	return b
}

type pipeLink struct {
	r *io.PipeReader
	w *io.PipeWriter
}

func (p *pipeLink) Read(b []byte) (int, error)  { return p.r.Read(b) }
func (p *pipeLink) Write(b []byte) (int, error) { return p.w.Write(b) }
func (p *pipeLink) Close() error {
	_ = p.r.Close()
	return p.w.Close()
}

func newPipes() (link *pipeLink, toAgent *io.PipeWriter, fromAgent *io.PipeReader) {
	fcR, fcW := io.Pipe()
	agR, agW := io.Pipe()
	return &pipeLink{r: fcR, w: agW}, fcW, agR
}

type backoffHold struct {
	started chan struct{}
	release chan struct{}
}

func newBackoffHold(t *testing.T) *backoffHold {
	t.Helper()
	h := &backoffHold{
		started: make(chan struct{}, 1),
		release: make(chan struct{}),
	}
	t.Cleanup(h.allowDial)
	return h
}

func (h *backoffHold) Sleep(time.Duration) {
	select {
	case h.started <- struct{}{}:
	default:
	}
	<-h.release
}

func (h *backoffHold) waitStarted(t *testing.T) {
	t.Helper()
	select {
	case <-h.started:
	case <-time.After(2 * time.Second):
		t.Fatal("backoff sleeper not entered")
	}
}

func (h *backoffHold) allowDial() {
	select {
	case <-h.release:
	default:
		close(h.release)
	}
}

func startAgent(t *testing.T, cfg File, tlsCfg *tls.Config, opts ...Option) *Agent {
	t.Helper()
	a := New(cfg, tlsCfg, opts...)
	if err := a.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = a.Close() })
	return a
}

func startProxy(t *testing.T, dest string) *cutProxy {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	p := &cutProxy{ln: ln, dest: dest}
	go p.serve()
	t.Cleanup(func() { _ = p.Close() })
	return p
}

type cutProxy struct {
	ln   net.Listener
	dest string
	mu   sync.Mutex
	cur  []net.Conn
}

func (p *cutProxy) Addr() string { return p.ln.Addr().String() }

func (p *cutProxy) serve() {
	for {
		c, err := p.ln.Accept()
		if err != nil {
			return
		}
		d, err := net.Dial("tcp", p.dest)
		if err != nil {
			_ = c.Close()
			continue
		}
		p.mu.Lock()
		p.cur = append(p.cur, c, d)
		p.mu.Unlock()
		go func() { _, _ = io.Copy(d, c); _ = d.Close(); _ = c.Close() }()
		go func() { _, _ = io.Copy(c, d); _ = c.Close(); _ = d.Close() }()
	}
}

func (p *cutProxy) cut() {
	p.mu.Lock()
	conns := p.cur
	p.cur = nil
	p.mu.Unlock()
	for _, c := range conns {
		_ = c.Close()
	}
}

func (p *cutProxy) Close() error {
	p.cut()
	return p.ln.Close()
}

func TestLocalFrameRoundTrip(t *testing.T) {
	e := setupEnv(t, idRec{"device-a", mtls.RoleDMLink}, idRec{"gcs-a", mtls.RoleGCS})
	r := e.startRouter(t, [][2]string{{"device-a", "gcs-a"}})
	gcs := dialGCS(t, r, e, "gcs-a")

	link, toAgent, fromAgent := newPipes()
	startAgent(t, e.agentFile(r.Addr().String()), e.deviceTLS("device-a"), WithLink(link))

	waitRouter(t, r, "device-a")
	sid := openOK(t, gcs, "device-a")

	frame := heartbeat(t)
	if _, err := toAgent.Write(frame); err != nil {
		t.Fatal(err)
	}
	got := gcs.read(t).(tunnel.Data)
	if got.Session != sid || !bytes.Equal(got.Payload, frame) {
		t.Fatalf("down = sess %d payload %x", got.Session, got.Payload)
	}

	back := []byte{0xfd, 0xaa, 0xbb, 0x01}
	gcs.write(t, tunnel.Data{Session: sid, Payload: back})
	buf := make([]byte, len(back))
	if _, err := io.ReadFull(fromAgent, buf); err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(buf, back) {
		t.Fatalf("up = %x", buf)
	}
}

func TestReconnectDropsOfflineFrames(t *testing.T) {
	e := setupEnv(t, idRec{"device-a", mtls.RoleDMLink}, idRec{"gcs-a", mtls.RoleGCS})
	r := e.startRouter(t, [][2]string{{"device-a", "gcs-a"}})
	proxy := startProxy(t, r.Addr().String())
	gcs := dialGCS(t, r, e, "gcs-a")

	link, toAgent, _ := newPipes()
	hold := newBackoffHold(t)
	startAgent(t, e.agentFile(proxy.Addr()), e.deviceTLS("device-a"), WithLink(link), WithSleeper(hold.Sleep))

	waitRouter(t, r, "device-a")
	sid := openOK(t, gcs, "device-a")
	frame1 := heartbeat(t)
	if _, err := toAgent.Write(frame1); err != nil {
		t.Fatal(err)
	}
	if got := gcs.read(t).(tunnel.Data); !bytes.Equal(got.Payload, frame1) || got.Session != sid {
		t.Fatalf("first = %#v", got)
	}

	proxy.cut()
	hold.waitStarted(t)
	waitDisconnected(t, r, "device-a")
	msg := gcs.read(t)
	closed, ok := msg.(tunnel.Close)
	if !ok || closed.Reason != tunnel.CloseNormal {
		t.Fatalf("close = %#v", msg)
	}

	dropped := mustHex(t, heartbeatV2Hex)
	if _, err := toAgent.Write(dropped); err != nil {
		t.Fatal(err)
	}

	hold.allowDial()
	waitRouter(t, r, "device-a")
	sid2 := openOK(t, gcs, "device-a")

	gcs.readNone(t, 40*time.Millisecond)

	if _, err := toAgent.Write(frame1); err != nil {
		t.Fatal(err)
	}
	got := gcs.read(t).(tunnel.Data)
	if got.Session != sid2 || !bytes.Equal(got.Payload, frame1) {
		t.Fatalf("after hello = %#v", got)
	}
}

func TestForeignCANotRegistered(t *testing.T) {
	e := setupEnv(t, idRec{"device-a", mtls.RoleDMLink}, idRec{"gcs-a", mtls.RoleGCS})
	r := e.startRouter(t, [][2]string{{"device-a", "gcs-a"}})

	otherDir := filepath.Join(e.dir, "other-ca")
	other, err := devcert.InitCA(otherDir)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := other.IssueClient(filepath.Join(e.dir, "foreign"), "device-a", mtls.RoleDMLink, devcert.LeafValidity()); err != nil {
		t.Fatal(err)
	}
	foreign, err := tls.LoadX509KeyPair(
		filepath.Join(e.dir, "foreign", "client.pem"),
		filepath.Join(e.dir, "foreign", "client.key"),
	)
	if err != nil {
		t.Fatal(err)
	}

	link, _, _ := newPipes()
	tlsCfg := &tls.Config{
		MinVersion:   tls.VersionTLS12,
		Certificates: []tls.Certificate{foreign},
		RootCAs:      e.pool,
		ServerName:   serverDNS,
	}
	startAgent(t, e.agentFile(r.Addr().String()), tlsCfg, WithLink(link), WithSleeper(func(time.Duration) {}))

	deadline := time.Now().Add(400 * time.Millisecond)
	for time.Now().Before(deadline) {
		if r.Connected("device-a") {
			t.Fatal("foreign CA registered")
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func TestUDPDatagramReachesRouter(t *testing.T) {
	e := setupEnv(t, idRec{"device-a", mtls.RoleDMLink}, idRec{"gcs-a", mtls.RoleGCS})
	r := e.startRouter(t, [][2]string{{"device-a", "gcs-a"}})
	gcs := dialGCS(t, r, e, "gcs-a")

	cfg := e.agentFile(r.Addr().String())
	cfg.Link = LinkConfig{Mode: modeUDP, UDPMode: udpServer, Address: "127.0.0.1:0"}
	a := startAgent(t, cfg, e.deviceTLS("device-a"))

	waitRouter(t, r, "device-a")
	sid := openOK(t, gcs, "device-a")

	addr, ok := a.LocalAddr().(*net.UDPAddr)
	if !ok {
		t.Fatalf("link addr %v", a.LocalAddr())
	}
	pc, err := net.DialUDP("udp", nil, addr)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = pc.Close() })
	frame := largeMAVLinkFrame(t)
	if len(frame) <= 256 || len(frame) > 280 {
		t.Fatalf("frame len %d", len(frame))
	}
	if _, err := pc.Write(frame); err != nil {
		t.Fatal(err)
	}
	got := gcs.read(t).(tunnel.Data)
	if got.Session != sid || !bytes.Equal(got.Payload, frame) {
		t.Fatalf("udp = sess %d len %d", got.Session, len(got.Payload))
	}
}

func TestSerialFakeStream(t *testing.T) {
	e := setupEnv(t, idRec{"device-a", mtls.RoleDMLink}, idRec{"gcs-a", mtls.RoleGCS})
	r := e.startRouter(t, [][2]string{{"device-a", "gcs-a"}})
	gcs := dialGCS(t, r, e, "gcs-a")

	link, toAgent, _ := newPipes()
	cfg := e.agentFile(r.Addr().String())
	cfg.Link = LinkConfig{Mode: modeSerial, Device: "/dev/fake", Baud: 57600}
	startAgent(t, cfg, e.deviceTLS("device-a"), WithSerialOpen(func(string, int) (io.ReadWriteCloser, error) {
		return link, nil
	}))

	waitRouter(t, r, "device-a")
	sid := openOK(t, gcs, "device-a")
	frame := heartbeat(t)
	if _, err := toAgent.Write(frame); err != nil {
		t.Fatal(err)
	}
	got := gcs.read(t).(tunnel.Data)
	if got.Session != sid || !bytes.Equal(got.Payload, frame) {
		t.Fatalf("serial = %#v", got)
	}
}

type lockedBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *lockedBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}

func (b *lockedBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}

func TestSerialReopensAfterLinkError(t *testing.T) {
	e := setupEnv(t, idRec{"device-a", mtls.RoleDMLink}, idRec{"gcs-a", mtls.RoleGCS})
	r := e.startRouter(t, [][2]string{{"device-a", "gcs-a"}})
	gcs := dialGCS(t, r, e, "gcs-a")

	first, firstIn, _ := newPipes()
	second, secondIn, _ := newPipes()
	links := make(chan io.ReadWriteCloser, 2)
	links <- first
	links <- second
	var opens sync.WaitGroup
	opens.Add(2)
	logs := &lockedBuffer{}

	cfg := e.agentFile(r.Addr().String())
	cfg.Link = LinkConfig{Mode: modeSerial, Device: "/dev/fake", Baud: 115200}
	startAgent(t, cfg, e.deviceTLS("device-a"), WithLog(logs), WithSleeper(func(time.Duration) {}),
		WithSerialOpen(func(string, int) (io.ReadWriteCloser, error) {
			select {
			case l := <-links:
				opens.Done()
				return l, nil
			default:
				return nil, errors.New("no more links")
			}
		}))

	waitRouter(t, r, "device-a")
	sid := openOK(t, gcs, "device-a")
	frame := heartbeat(t)
	if _, err := firstIn.Write(frame); err != nil {
		t.Fatal(err)
	}
	if got := gcs.read(t).(tunnel.Data); got.Session != sid || !bytes.Equal(got.Payload, frame) {
		t.Fatalf("first link = %#v", got)
	}

	_ = firstIn.Close()
	opens.Wait()
	if _, err := secondIn.Write(frame); err != nil {
		t.Fatal(err)
	}
	if got := gcs.read(t).(tunnel.Data); got.Session != sid || !bytes.Equal(got.Payload, frame) {
		t.Fatalf("reopened link = %#v", got)
	}
	if !r.Connected("device-a") {
		t.Fatal("router session dropped during link reopen")
	}
	for _, want := range []string{"event=link_error", "event=link_opened"} {
		if !bytes.Contains([]byte(logs.String()), []byte(want)) {
			t.Fatalf("log missing %q:\n%s", want, logs.String())
		}
	}
}

// The flight controller may be powered after the Pi. The agent must not exit:
// it keeps the Router session and starts forwarding once the device appears.
func TestSerialMissingAtStartIsOpenedLater(t *testing.T) {
	e := setupEnv(t, idRec{"device-a", mtls.RoleDMLink}, idRec{"gcs-a", mtls.RoleGCS})
	r := e.startRouter(t, [][2]string{{"device-a", "gcs-a"}})
	gcs := dialGCS(t, r, e, "gcs-a")

	link, toAgent, _ := newPipes()
	plugged := make(chan struct{})
	opened := make(chan struct{})
	logs := &lockedBuffer{}

	cfg := e.agentFile(r.Addr().String())
	cfg.Link = LinkConfig{Mode: modeSerial, Device: "/dev/fake", Baud: 115200}
	startAgent(t, cfg, e.deviceTLS("device-a"), WithLog(logs), WithSleeper(func(time.Duration) { time.Sleep(time.Millisecond) }),
		WithSerialOpen(func(string, int) (io.ReadWriteCloser, error) {
			select {
			case <-plugged:
				close(opened)
				return link, nil
			default:
				return nil, errors.New("no such file or directory")
			}
		}))

	waitRouter(t, r, "device-a")
	sid := openOK(t, gcs, "device-a")
	deadline := time.Now().Add(2 * time.Second)
	for !bytes.Contains([]byte(logs.String()), []byte("event=link_open_failed")) {
		if time.Now().After(deadline) {
			t.Fatalf("log missing link_open_failed:\n%s", logs.String())
		}
		time.Sleep(5 * time.Millisecond)
	}

	close(plugged)
	<-opened
	frame := heartbeat(t)
	if _, err := toAgent.Write(frame); err != nil {
		t.Fatal(err)
	}
	if got := gcs.read(t).(tunnel.Data); got.Session != sid || !bytes.Equal(got.Payload, frame) {
		t.Fatalf("late link = %#v", got)
	}
	if !bytes.Contains([]byte(logs.String()), []byte("event=link_opened")) {
		t.Fatalf("log missing link_opened:\n%s", logs.String())
	}
}

// A UDP link that cannot be opened is a configuration problem and stays fatal.
func TestUDPOpenFailureStaysFatal(t *testing.T) {
	busy, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer busy.Close()

	cfg := File{ID: "device-a", Router: "127.0.0.1:1"}
	cfg.Link = LinkConfig{Mode: modeUDP, UDPMode: udpServer, Address: busy.LocalAddr().String()}
	a := New(cfg, &tls.Config{MinVersion: tls.VersionTLS12})
	if err := a.Start(); err == nil {
		_ = a.Close()
		t.Fatal("Start succeeded on a busy UDP address")
	}
}

func TestBackoffSequenceUsesSleeper(t *testing.T) {
	var mu sync.Mutex
	var got []time.Duration
	sleep := func(d time.Duration) {
		mu.Lock()
		got = append(got, d)
		mu.Unlock()
	}
	units := []float64{0, 0.5, 1, 0.25, 0.75, 0.1, 0.9, 0.4}
	i := 0
	unit := func() float64 {
		u := units[i%len(units)]
		i++
		return u
	}

	link, _, _ := newPipes()
	cfg := File{
		Router:     "127.0.0.1:1",
		ServerName: serverDNS,
		ID:         "device-a",
		Link:       LinkConfig{Mode: modeUDP, UDPMode: udpClient, Address: "127.0.0.1:14550"},
	}
	startAgent(t, cfg, &tls.Config{MinVersion: tls.VersionTLS12, ServerName: serverDNS},
		WithLink(link), WithSleeper(sleep), WithRandUnit(unit))

	deadline := time.Now().Add(2 * time.Second)
	for {
		mu.Lock()
		n := len(got)
		mu.Unlock()
		if n >= 8 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("only %d delays", n)
		}
		time.Sleep(time.Millisecond)
	}

	mu.Lock()
	delays := append([]time.Duration(nil), got[:8]...)
	mu.Unlock()
	for attempt, d := range delays {
		base := backoffBase(attempt)
		if base > backoffMax {
			t.Fatalf("base %v > 30s", base)
		}
		lo := time.Duration(float64(base) * (1 - backoffJitter))
		hi := time.Duration(float64(base) * (1 + backoffJitter))
		if d < lo || d > hi {
			t.Fatalf("attempt %d delay %v not in [%v, %v] (base %v)", attempt, d, lo, hi, base)
		}
		if d > backoffMax+time.Duration(float64(backoffMax)*backoffJitter) {
			t.Fatalf("delay %v exceeds 30s + jitter", d)
		}
	}
	if backoffBase(5) != backoffMax || backoffBase(7) != backoffMax {
		t.Fatalf("cap = %v %v", backoffBase(5), backoffBase(7))
	}
}

func TestLoadTLSLeavesVerifyOn(t *testing.T) {
	e := setupEnv(t, idRec{"device-a", mtls.RoleDMLink})
	cfg, err := LoadTLS(&File{
		CAFile:     e.caFile,
		CertFile:   filepath.Join(e.dir, "device-a", "client.pem"),
		KeyFile:    filepath.Join(e.dir, "device-a", "client.key"),
		ServerName: serverDNS,
	})
	if err != nil {
		t.Fatal(err)
	}
	if cfg.InsecureSkipVerify || cfg.MinVersion < tls.VersionTLS12 || cfg.ServerName != serverDNS {
		t.Fatalf("tls = %+v", cfg)
	}
}
