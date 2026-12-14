// Package agent reads local MAVLink frames and forwards them to a Phase 5 router.
package agent

import (
	"context"
	"crypto/tls"
	"errors"
	"io"
	"net"
	"sync"
	"sync/atomic"
	"time"

	"mavlink-device-agent-service/mavframe"
	"mavlink-device-router-service/tunnel"
)

const (
	healthInterval = 2 * time.Second
	deadAfter      = 7 * time.Second
)

var (
	errStale   = errors.New("agent: router connection stale")
	errStopped = errors.New("agent: stopped")
)

// Agent connects a local MAVLink link to one configured router.
type Agent struct {
	cfg    File
	tlsCfg *tls.Config
	extra  mavframe.CRCExtra

	linkMu     sync.Mutex
	link       io.ReadWriteCloser
	ownsLink   bool
	lastFrame  atomic.Int64
	serialOpen func(string, int) (io.ReadWriteCloser, error)
	sleep      func(time.Duration)
	unit       func() float64

	stop chan struct{}
	once sync.Once

	log logger

	sent       atomic.Uint64
	dropped    atomic.Uint64
	reconnects atomic.Uint64

	mu   sync.Mutex
	sess *session
}

type session struct {
	conn  net.Conn
	wmu   sync.Mutex
	alive chan struct{}
}

// Option configures an Agent.
type Option func(*Agent)

// WithLink supplies an already-open local link.
func WithLink(l io.ReadWriteCloser) Option {
	return func(a *Agent) { a.link = l }
}

// WithCRCExtra replaces the default mavframe.Common table.
func WithCRCExtra(extra mavframe.CRCExtra) Option {
	return func(a *Agent) { a.extra = extra }
}

// WithSleeper replaces time.Sleep for reconnect backoff tests.
func WithSleeper(sleep func(time.Duration)) Option {
	return func(a *Agent) { a.sleep = sleep }
}

// WithRandUnit injects the [0,1] jitter source.
func WithRandUnit(unit func() float64) Option {
	return func(a *Agent) { a.unit = unit }
}

// WithSerialOpen replaces the real serial device opener.
func WithSerialOpen(open func(string, int) (io.ReadWriteCloser, error)) Option {
	return func(a *Agent) { a.serialOpen = open }
}

// New builds an agent. Start opens the link (unless supplied) and begins reconnects.
func New(cfg File, tlsCfg *tls.Config, opts ...Option) *Agent {
	a := &Agent{
		cfg:        cfg,
		tlsCfg:     tlsCfg,
		extra:      mavframe.Common(),
		serialOpen: openSerialDevice,
		unit:       randUnit,
		stop:       make(chan struct{}),
	}
	for _, opt := range opts {
		opt(a)
	}
	if a.extra == nil {
		a.extra = mavframe.Common()
	}
	return a
}

// Start opens the local link if needed and begins reading and reconnecting.
// A serial device that is not there yet is not an error: the flight controller
// may be powered after the Pi, so localLoop keeps trying to open it.
func (a *Agent) Start() error {
	if a.link == nil {
		a.ownsLink = true
		if a.cfg.Link.Mode != modeSerial {
			l, err := openLink(a.cfg.Link, a.serialOpen)
			if err != nil {
				return err
			}
			a.link = l
		}
	}
	a.markFrame()
	go a.localLoop()
	go a.silenceLoop()
	go a.connectLoop()
	return nil
}

// LocalAddr is the bound local link address, if the link exposes one.
func (a *Agent) LocalAddr() net.Addr {
	if l, ok := a.currentLink().(interface{ LocalAddr() net.Addr }); ok {
		return l.LocalAddr()
	}
	return nil
}

// Close stops reconnects and closes the local link and router socket.
func (a *Agent) Close() error {
	a.once.Do(func() { close(a.stop) })
	if sess := a.currentSession(); sess != nil {
		_ = sess.conn.Close()
	}
	return a.closeLink()
}

func (a *Agent) currentSession() *session {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.sess
}

func (a *Agent) stopped() bool {
	select {
	case <-a.stop:
		return true
	default:
		return false
	}
}

func (a *Agent) sendOrDrop(frame []byte) {
	sess := a.currentSession()
	if sess == nil {
		a.addDrop()
		return
	}
	if err := sess.write(tunnel.Data{Session: 0, Payload: frame}); err != nil {
		a.addDrop()
		return
	}
	a.addSent()
}

func (a *Agent) connectLoop() {
	attempt := 0
	prev := false
	for {
		if a.stopped() {
			return
		}
		if prev {
			a.addReconnect()
		}
		ok := a.runSession()
		if a.stopped() {
			return
		}
		prev = ok
		if ok {
			attempt = 0
		}
		a.sleepBackoff(backoffDelay(attempt, a.unit()))
		if !ok {
			attempt++
		}
	}
}

func (a *Agent) sleepBackoff(d time.Duration) {
	if a.sleep != nil {
		a.sleep(d)
		return
	}
	t := time.NewTimer(d)
	defer t.Stop()
	select {
	case <-t.C:
	case <-a.stop:
	}
}

func (a *Agent) runSession() bool {
	conn, err := tls.Dial("tcp", a.cfg.Router, a.tlsCfg)
	if err != nil {
		a.log.event("event", "connect_failed", "router", a.cfg.Router, "err", quoteErr(err))
		return false
	}
	defer conn.Close()

	hello, err := tunnel.Encode(tunnel.Hello{Role: tunnel.RoleDMLink, ID: a.cfg.ID})
	if err != nil {
		a.log.event("event", "connect_failed", "router", a.cfg.Router, "err", quoteErr(err))
		return false
	}
	if err := writeFull(conn, hello); err != nil {
		a.log.event("event", "connect_failed", "router", a.cfg.Router, "err", quoteErr(err))
		return false
	}
	a.log.event("event", "connected", "id", a.cfg.ID)

	sess := &session{conn: conn, alive: make(chan struct{}, 1)}
	a.mu.Lock()
	a.sess = sess
	a.mu.Unlock()
	var cause error
	defer func() {
		a.mu.Lock()
		if a.sess == sess {
			a.sess = nil
		}
		a.mu.Unlock()
		a.log.event("event", "disconnected", "id", a.cfg.ID, "reason", quoteErr(cause))
	}()

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	errc := make(chan error, 3)
	go func() { errc <- a.readRouter(sess) }()
	go func() { errc <- a.healthLoop(ctx, sess) }()
	go func() { errc <- a.watchDead(ctx, sess) }()

	select {
	case cause = <-errc:
	case <-a.stop:
		cause = errStopped
	}
	cancel()
	_ = conn.Close()
	return true
}

func (a *Agent) readRouter(sess *session) error {
	rd := tunnel.NewReader(sess.conn)
	for {
		msg, err := rd.ReadMessage()
		if err != nil {
			return err
		}
		switch m := msg.(type) {
		case tunnel.Data:
			sess.touch()
			if err := a.writeLocal(m.Payload); err != nil {
				a.addDrop()
			}
		case tunnel.Health:
			sess.touch()
		}
	}
}

func (a *Agent) healthLoop(ctx context.Context, sess *session) error {
	t := time.NewTicker(healthInterval)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-t.C:
			if err := sess.write(tunnel.Health{}); err != nil {
				return err
			}
		}
	}
}

func (a *Agent) watchDead(ctx context.Context, sess *session) error {
	timer := time.NewTimer(deadAfter)
	defer timer.Stop()
	for {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-sess.alive:
			if !timer.Stop() {
				select {
				case <-timer.C:
				default:
				}
			}
			timer.Reset(deadAfter)
		case <-timer.C:
			return errStale
		}
	}
}

func (s *session) touch() {
	select {
	case s.alive <- struct{}{}:
	default:
	}
}

func (s *session) write(msg tunnel.Message) error {
	wire, err := tunnel.Encode(msg)
	if err != nil {
		return err
	}
	s.wmu.Lock()
	defer s.wmu.Unlock()
	return writeFull(s.conn, wire)
}

func writeFull(c net.Conn, wire []byte) error {
	for len(wire) > 0 {
		n, err := c.Write(wire)
		if err != nil {
			return err
		}
		wire = wire[n:]
	}
	return nil
}
