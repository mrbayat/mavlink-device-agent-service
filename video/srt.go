package video

import (
	"context"
	"fmt"
	"sync"
	"sync/atomic"
	"time"

	srt "github.com/datarhei/gosrt"
)

// SRTClient dials MediaMTX as caller and pumps TS chunks.
type SRTClient struct {
	addr       string
	streamID   string
	latency    time.Duration
	passphrase string
	log        *logger

	mu        sync.Mutex
	conn      srt.Conn
	connected atomic.Bool
	reconnect atomic.Uint64
	bytesSent atomic.Uint64

	statsMu sync.Mutex
	stats   srt.Statistics // reused for true interval deltas
}

func newSRTClient(addr, streamID, passphrase string, latency time.Duration, log *logger) *SRTClient {
	return &SRTClient{
		addr:       addr,
		streamID:   streamID,
		latency:    latency,
		passphrase: passphrase,
		log:        log,
	}
}

func (c *SRTClient) Connected() bool { return c.connected.Load() }
func (c *SRTClient) Reconnects() uint64 { return c.reconnect.Load() }
func (c *SRTClient) BytesSent() uint64 { return c.bytesSent.Load() }
func (c *SRTClient) SwapBytesSent() uint64 { return c.bytesSent.Swap(0) }

func (c *SRTClient) dialConfig() srt.Config {
	cfg := srt.DefaultConfig()
	cfg.StreamId = c.streamID
	cfg.Latency = c.latency
	cfg.ReceiverLatency = c.latency
	cfg.PeerLatency = c.latency
	if c.passphrase != "" {
		cfg.Passphrase = c.passphrase
	}
	return cfg
}

// Run reconnects forever until ctx cancelled. onConnect is called after each successful dial.
func (c *SRTClient) Run(ctx context.Context, chunks <-chan []byte, onConnect func()) {
	attempt := 0
	for {
		if ctx.Err() != nil {
			return
		}
		conn, err := srt.Dial("srt", c.addr, c.dialConfig())
		if err != nil {
			c.log.event("event", "srt_dial_error", "err", err.Error(), "backoff", backoffDelay(attempt, randUnit()).String())
			if !sleepCtx(ctx, backoffDelay(attempt, randUnit())) {
				return
			}
			attempt++
			continue
		}
		attempt = 0
		c.mu.Lock()
		c.conn = conn
		c.mu.Unlock()
		c.connected.Store(true)
		c.reconnect.Add(1)
		c.log.event("event", "srt_connected", "addr", c.addr, "streamid", c.streamID)
		if onConnect != nil {
			onConnect()
		}
		err = c.pump(ctx, conn, chunks)
		c.connected.Store(false)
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

func (c *SRTClient) SnapshotStats() (rtt float64, retrans, loss, byteBuf uint64, sendRate float64, ok bool) {
	c.mu.Lock()
	conn := c.conn
	c.mu.Unlock()
	if conn == nil {
		return 0, 0, 0, 0, 0, false
	}
	c.statsMu.Lock()
	defer c.statsMu.Unlock()
	conn.Stats(&c.stats)
	return c.stats.Instantaneous.MsRTT,
		uint64(c.stats.Interval.PktRetrans),
		uint64(c.stats.Interval.PktSendLoss),
		uint64(c.stats.Instantaneous.ByteSendBuf),
		c.stats.Interval.MbpsSendRate,
		true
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
