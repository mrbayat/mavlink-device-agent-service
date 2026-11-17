package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"math/rand"
	"os"
	"os/signal"
	"sync/atomic"
	"syscall"
	"time"

	srt "github.com/datarhei/gosrt"
)

const (
	tsPacketSize = 188
	maxWriteSize = 1316 // 7 * 188
)

func main() {
	addr := flag.String("addr", "127.0.0.1:8890", "SRT listener host:port")
	streamID := flag.String("streamid", "publish:dm/test/cam0", "SRT stream id (MediaMTX publish:<path>)")
	latencyMS := flag.Int("latency", 120, "SRT latency in milliseconds")
	flag.Parse()

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	cfg := srt.DefaultConfig()
	cfg.StreamId = *streamID
	lat := time.Duration(*latencyMS) * time.Millisecond
	cfg.Latency = lat
	cfg.ReceiverLatency = lat
	cfg.PeerLatency = lat

	var connected atomic.Bool
	var bytesSent atomic.Uint64
	var dropBytes atomic.Uint64

	chunks := make(chan []byte, 64)
	go readStdinTS(ctx, chunks, &dropBytes, &connected)

	backoff := time.Second
	for {
		if ctx.Err() != nil {
			return
		}
		conn, err := srt.Dial("srt", *addr, cfg)
		if err != nil {
			fmt.Fprintf(os.Stderr, "dial error: %v; retry in %s\n", err, backoff)
			if !sleepCtx(ctx, jitter(backoff)) {
				return
			}
			backoff = minDuration(backoff*2, 30*time.Second)
			continue
		}
		backoff = time.Second
		connected.Store(true)
		fmt.Fprintf(os.Stderr, "connected to srt://%s streamid=%s\n", *addr, *streamID)

		err = pump(ctx, conn, chunks, &bytesSent)
		connected.Store(false)
		_ = conn.Close()
		if ctx.Err() != nil {
			fmt.Fprintf(os.Stderr, "exit; bytes_sent=%d dropped_while_down=%d\n", bytesSent.Load(), dropBytes.Load())
			return
		}
		fmt.Fprintf(os.Stderr, "connection lost: %v; reconnecting\n", err)
		if !sleepCtx(ctx, jitter(backoff)) {
			return
		}
		backoff = minDuration(backoff*2, 30*time.Second)
	}
}

func readStdinTS(ctx context.Context, out chan<- []byte, drop *atomic.Uint64, connected *atomic.Bool) {
	defer close(out)
	buf := make([]byte, 0, maxWriteSize*2)
	tmp := make([]byte, 32*1024)
	for {
		if ctx.Err() != nil {
			return
		}
		n, err := os.Stdin.Read(tmp)
		if n > 0 {
			buf = append(buf, tmp[:n]...)
			for len(buf) >= tsPacketSize {
				// Align to 0x47 sync if needed.
				if buf[0] != 0x47 {
					if i := indexSync(buf); i >= 0 {
						drop.Add(uint64(i))
						buf = buf[i:]
					} else {
						drop.Add(uint64(len(buf)))
						buf = buf[:0]
						break
					}
					continue
				}
				nPkts := len(buf) / tsPacketSize
				if nPkts > 7 {
					nPkts = 7
				}
				size := nPkts * tsPacketSize
				chunk := make([]byte, size)
				copy(chunk, buf[:size])
				buf = buf[size:]
				if !connected.Load() {
					drop.Add(uint64(size))
					continue
				}
				select {
				case out <- chunk:
				default:
					// Do not buffer across outages / slow writes.
					drop.Add(uint64(size))
				}
			}
		}
		if err != nil {
			if errors.Is(err, io.EOF) {
				return
			}
			fmt.Fprintf(os.Stderr, "stdin read: %v\n", err)
			return
		}
	}
}

func pump(ctx context.Context, conn srt.Conn, chunks <-chan []byte, bytesSent *atomic.Uint64) error {
	statsTick := time.NewTicker(time.Second)
	defer statsTick.Stop()
	enc := json.NewEncoder(os.Stdout)
	// Reuse the same Statistics value: gosrt Stats() computes Interval as a delta
	// against the previous Accumulated / MsTimeStamp stored in this struct.
	// A fresh zero value each tick makes interval_* == accumulated (bug).
	var st srt.Statistics

	for {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-statsTick.C:
			conn.Stats(&st)
			_ = enc.Encode(map[string]any{
				"ts":                      time.Now().UTC().Format(time.RFC3339Nano),
				"ms_rtt":                  st.Instantaneous.MsRTT,
				"pkt_retrans":             st.Accumulated.PktRetrans,
				"pkt_send_loss":           st.Accumulated.PktSendLoss,
				"pkt_send_loss_rate":      st.Instantaneous.PktSendLossRate,
				"byte_send_buf":           st.Instantaneous.ByteSendBuf,
				"pkt_send_buf":            st.Instantaneous.PktSendBuf,
				"byte_avail_send_buf":     st.Instantaneous.ByteAvailSendBuf, // always 0 in gosrt v0.11 (hardcoded "unlimited")
				"mbps_link_capacity":      st.Instantaneous.MbpsLinkCapacity, // unreliable on caller/sender (recv-side estimate)
				"mbps_link_capacity_note": "unreliable",
				"mbps_sent_rate":          st.Instantaneous.MbpsSentRate,
				"byte_sent":               st.Accumulated.ByteSent,
				"bytes_sent_app":          bytesSent.Load(),
				"pkt_flight_size":         st.Instantaneous.PktFlightSize,
				"ms_send_buf":             st.Instantaneous.MsSendBuf,
				"interval_ms":             st.Interval.MsInterval,
				"interval_mbps_send_rate": st.Interval.MbpsSendRate,
				"interval_pkt_retrans":    st.Interval.PktRetrans,
				"interval_byte_sent":      st.Interval.ByteSent,
			})
		case chunk, ok := <-chunks:
			if !ok {
				return io.EOF
			}
			for len(chunk) > 0 {
				n, err := conn.Write(chunk)
				if n > 0 {
					bytesSent.Add(uint64(n))
					chunk = chunk[n:]
				}
				if err != nil {
					return err
				}
			}
		}
	}
}

func indexSync(b []byte) int {
	for i := 1; i < len(b); i++ {
		if b[i] == 0x47 {
			return i
		}
	}
	return -1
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

func jitter(d time.Duration) time.Duration {
	if d <= 0 {
		return d
	}
	j := time.Duration(rand.Int63n(int64(d)/2 + 1))
	return d/2 + j
}

func minDuration(a, b time.Duration) time.Duration {
	if a < b {
		return a
	}
	return b
}
