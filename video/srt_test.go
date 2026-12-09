package video

import (
	"context"
	"encoding/binary"
	"io"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	srt "github.com/datarhei/gosrt"
)

func stampChunk(tsNano int64) []byte {
	pkt := make([]byte, 1316)
	pkt[0] = 0x47
	binary.BigEndian.PutUint64(pkt[1:9], uint64(tsNano))
	return pkt
}

func readStamp(b []byte) int64 {
	if len(b) < 9 || b[0] != 0x47 {
		return 0
	}
	return int64(binary.BigEndian.Uint64(b[1:9]))
}

func TestSRTReconnectFlushForceIDRFreshData(t *testing.T) {
	const addr = "127.0.0.1:19092"

	acceptOnce := func(ln srt.Listener, gotFirst *atomic.Int64, wg *sync.WaitGroup) {
		wg.Add(1)
		go func() {
			defer wg.Done()
			conn, _, err := ln.Accept(func(req srt.ConnRequest) srt.ConnType {
				return srt.PUBLISH
			})
			if err != nil {
				return
			}
			defer conn.Close()
			buf := make([]byte, 4096)
			for {
				n, err := conn.Read(buf)
				if n >= 9 && gotFirst.Load() == 0 {
					gotFirst.Store(readStamp(buf[:n]))
				}
				if err != nil {
					return
				}
			}
		}()
	}

	ln1, err := srt.Listen("srt", addr, srt.DefaultConfig())
	if err != nil {
		t.Fatal(err)
	}
	var firstPhase atomic.Int64
	var wg sync.WaitGroup
	acceptOnce(ln1, &firstPhase, &wg)

	log := newLogger(io.Discard)
	client := newSRTClient(addr, "publish:dm/test/cam0", "", 120*time.Millisecond, 5*time.Second, nil, log)
	q := NewDropOldestQueue(64)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	var (
		connects   atomic.Uint64
		forceIDR   atomic.Uint64
		flushBytes atomic.Uint64
	)
	go client.Run(ctx, q.Chan(), func() {
		n := q.Flush()
		flushBytes.Add(n)
		forceIDR.Add(1)
		connects.Add(1)
	})

	// Phase 1: connect and deliver at least one stamped chunk.
	deadline := time.Now().Add(8 * time.Second)
	for time.Now().Before(deadline) && firstPhase.Load() == 0 {
		q.Push(stampChunk(time.Now().UnixNano()))
		time.Sleep(20 * time.Millisecond)
	}
	if firstPhase.Load() == 0 || connects.Load() == 0 {
		t.Fatalf("initial connect failed first=%d connects=%d", firstPhase.Load(), connects.Load())
	}
	flushAfterFirst := flushBytes.Load()

	// Outage: kill listener; fill queue with OLD stamps.
	ln1.Close()
	wg.Wait()
	outageStart := time.Now().UnixNano()
	time.Sleep(150 * time.Millisecond) // let dialer notice disconnect
	for i := 0; i < 200; i++ {
		q.Push(stampChunk(outageStart - int64(i+1)*int64(time.Millisecond)))
	}

	// Restart listener; expect reconnect → flush → force_idr → only new data.
	ln2, err := srt.Listen("srt", addr, srt.DefaultConfig())
	if err != nil {
		t.Fatal(err)
	}
	defer ln2.Close()
	var secondPhase atomic.Int64
	acceptOnce(ln2, &secondPhase, &wg)

	deadline = time.Now().Add(12 * time.Second)
	for time.Now().Before(deadline) && connects.Load() < 2 {
		time.Sleep(50 * time.Millisecond)
	}
	if connects.Load() < 2 {
		t.Fatalf("no reconnect connects=%d", connects.Load())
	}
	if forceIDR.Load() < 2 {
		t.Fatalf("force_idr count=%d", forceIDR.Load())
	}
	if flushBytes.Load() <= flushAfterFirst {
		t.Fatalf("expected flush on reconnect: before=%d after=%d", flushAfterFirst, flushBytes.Load())
	}

	// Push ONLY post-reconnect fresh data and assert first received stamp is new.
	fresh := time.Now().UnixNano()
	for time.Now().UnixNano()-fresh < int64(8*time.Second) && secondPhase.Load() == 0 {
		q.Push(stampChunk(time.Now().UnixNano()))
		time.Sleep(20 * time.Millisecond)
	}
	got := secondPhase.Load()
	if got == 0 {
		t.Fatal("no data after reconnect")
	}
	if got < outageStart {
		t.Fatalf("stale data after reconnect: got=%d outageStart=%d", got, outageStart)
	}
	cancel()
	ln2.Close()
	wg.Wait()
}
