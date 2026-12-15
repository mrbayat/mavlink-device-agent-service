package video

import (
	"context"
	"errors"
	"fmt"
	"sync"
	"sync/atomic"
	"time"

	srt "github.com/datarhei/gosrt"
)

const statsPollInterval = 500 * time.Millisecond

// SRTClient dials MediaMTX as caller and pumps TS chunks.
type SRTClient struct {
	addr            string
	streamID        string // bare publish:<path>
	latency         time.Duration
	peerIdleTimeout time.Duration
	passphrase      string
	tokens          *TokenClient
	log             *logger

	mu        sync.Mutex
	conn      srt.Conn
	connected atomic.Bool
	reconnect atomic.Uint64
	bytesSent atomic.Uint64

	tracker statsTracker
	live    atomic.Pointer[abrSample] // latest reading of the current connection
}

func newSRTClient(addr, streamID, passphrase string, latency, peerIdleTimeout time.Duration, tokens *TokenClient, log *logger) *SRTClient {
	if peerIdleTimeout <= 0 {
		peerIdleTimeout = 5 * time.Second
	}
	return &SRTClient{
		addr:            addr,
		streamID:        streamID,
		latency:         latency,
		peerIdleTimeout: peerIdleTimeout,
		passphrase:      passphrase,
		tokens:          tokens,
		log:             log,
	}
}

func (c *SRTClient) Connected() bool { return c.connected.Load() }

// LiveStats returns the latest reading for the bitrate controller. It never
// blocks and does not touch the interval counters of SnapshotStats.
func (c *SRTClient) LiveStats() abrSample {
	s := abrSample{Connected: c.connected.Load()}
	if live := c.live.Load(); live != nil && s.Connected {
		s = *live
		s.Connected = true
	}
	return s
}

func (c *SRTClient) Reconnects() uint64    { return c.reconnect.Load() }
func (c *SRTClient) BytesSent() uint64     { return c.bytesSent.Load() }
func (c *SRTClient) SwapBytesSent() uint64 { return c.bytesSent.Swap(0) }

func (c *SRTClient) dialConfig(streamID string) srt.Config {
	cfg := srt.DefaultConfig()
	cfg.StreamId = streamID
	cfg.Latency = c.latency
	cfg.ReceiverLatency = c.latency
	cfg.PeerLatency = c.latency
	cfg.PeerIdleTimeout = c.peerIdleTimeout
	if c.passphrase != "" {
		cfg.Passphrase = c.passphrase
	}
	return cfg
}

func (c *SRTClient) resolveStreamID(ctx context.Context) (string, error) {
	if c.tokens == nil || c.tokens.Mode() != AuthModeToken {
		return c.streamID, nil
	}
	path, err := StreamPath(c.streamID)
	if err != nil {
		return "", err
	}
	tok, err := c.tokens.Fetch(ctx, tokenActionPublish, path)
	if err != nil {
		return "", err
	}
	return StreamIDWithToken(c.streamID, tok)
}

// Run reconnects forever until ctx cancelled. onConnect is called after each successful dial.
func (c *SRTClient) Run(ctx context.Context, chunks <-chan []byte, onConnect func()) {
	attempt := 0
	for {
		if ctx.Err() != nil {
			return
		}
		streamID, err := c.resolveStreamID(ctx)
		if err != nil {
			c.log.event("event", "srt_skip_dial", "err", tokenErrLabel(err), "streamid", RedactStreamID(c.streamID),
				"backoff", backoffDelay(attempt, randUnit()).String())
			if !sleepCtx(ctx, backoffDelay(attempt, randUnit())) {
				return
			}
			attempt++
			continue
		}
		conn, err := srt.Dial("srt", c.addr, c.dialConfig(streamID))
		if err != nil {
			c.log.event("event", "srt_dial_error", "err", err.Error(), "streamid", RedactStreamID(c.streamID),
				"backoff", backoffDelay(attempt, randUnit()).String())
			if !sleepCtx(ctx, backoffDelay(attempt, randUnit())) {
				return
			}
			attempt++
			continue
		}
		attempt = 0
		c.tracker.Reset()
		c.live.Store(nil)
		c.mu.Lock()
		c.conn = conn
		c.mu.Unlock()
		c.connected.Store(true)
		c.reconnect.Add(1)
		c.log.event("event", "srt_connected", "addr", c.addr, "streamid", RedactStreamID(c.streamID))
		if onConnect != nil {
			onConnect()
		}
		connCtx, connCancel := context.WithCancel(ctx)
		go c.pollStats(connCtx, conn)
		err = c.pump(ctx, conn, chunks)
		connCancel()
		c.connected.Store(false)
		c.tracker.Reset()
		c.live.Store(nil)
		c.mu.Lock()
		c.conn = nil
		c.mu.Unlock()
		_ = conn.Close()
		if ctx.Err() != nil {
			return
		}
		c.log.event("event", "srt_lost", "err", fmt.Sprint(err))
		if !sleepCtx(ctx, backoffDelay(attempt, randUnit())) {
			return
		}
		attempt++
	}
}

func tokenErrLabel(err error) string {
	switch {
	case errors.Is(err, ErrTokenDenied):
		return "token_denied"
	case errors.Is(err, ErrTokenUnavailable):
		return "token_unavailable"
	default:
		return "token_error"
	}
}

func (c *SRTClient) pump(ctx context.Context, conn srt.Conn, chunks <-chan []byte) error {
	for {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case chunk, ok := <-chunks:
			if !ok {
				return nil
			}
			for len(chunk) > 0 {
				n, err := conn.Write(chunk)
				if n > 0 {
					c.bytesSent.Add(uint64(n))
					chunk = chunk[n:]
				}
				if err != nil {
					return err
				}
			}
		}
	}
}

func (c *SRTClient) pollStats(ctx context.Context, conn srt.Conn) {
	c.pullStats(conn)
	t := time.NewTicker(statsPollInterval)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			c.pullStats(conn)
		}
	}
}

func (c *SRTClient) pullStats(conn srt.Conn) {
	var s srt.Statistics
	conn.Stats(&s)
	c.tracker.Observe(
		s.Instantaneous.MsRTT,
		uint64(s.Instantaneous.ByteSendBuf),
		s.Accumulated.PktRetrans,
		s.Accumulated.PktSendLoss,
		s.Accumulated.ByteSent,
		time.Now(),
	)
	c.live.Store(&abrSample{
		OK:      true,
		RTTms:   s.Instantaneous.MsRTT,
		BufMS:   s.Instantaneous.MsSendBuf,
		PktSent: s.Accumulated.PktSent,
		PktLoss: s.Accumulated.PktSendLoss,
	})
}

// SnapshotStats returns cached interval deltas. Never calls into gosrt or blocks on I/O.
func (c *SRTClient) SnapshotStats() (rtt float64, retrans, loss, byteBuf uint64, sendRate float64, ok bool) {
	return c.tracker.Snapshot()
}

func (c *SRTClient) Close() {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.conn != nil {
		_ = c.conn.Close()
		c.conn = nil
	}
}

func sleepCtx(ctx context.Context, d time.Duration) bool {
	t := time.NewTimer(d)
	defer t.Stop()
	select {
	case <-ctx.Done():
		return false
	case <-t.C:
		return true
	}
}
