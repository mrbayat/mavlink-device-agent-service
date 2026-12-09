package video

import (
	"bytes"
	"context"
	"io"
	"net/http"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	srt "github.com/datarhei/gosrt"
)

func TestSRTTokenDialAndReconnect(t *testing.T) {
	const addr = "127.0.0.1:19093"
	const bare = "publish:dm/test/cam0"
	const secretA = "tokAAA1111111111111111111111111111111111"
	const secretB = "tokBBB2222222222222222222222222222222222"

	ca := newTestCA(t)
	var n atomic.Int32
	_, authCfg := startTokenTLSServer(t, ca, func(w http.ResponseWriter, r *http.Request) {
		switch n.Add(1) {
		case 1:
			_, _ = w.Write([]byte(`{"token":"` + secretA + `","expires_at":"2026-01-01T00:00:00Z"}`))
		default:
			_, _ = w.Write([]byte(`{"token":"` + secretB + `","expires_at":"2026-01-01T00:00:00Z"}`))
		}
	})

	var (
		mu       sync.Mutex
		streamIDs []string
	)
	accept := func(ln srt.Listener, done *sync.WaitGroup) {
		done.Add(1)
		go func() {
			defer done.Done()
			conn, _, err := ln.Accept(func(req srt.ConnRequest) srt.ConnType {
				mu.Lock()
				streamIDs = append(streamIDs, req.StreamId())
				mu.Unlock()
				return srt.PUBLISH
			})
			if err != nil {
				return
			}
			defer conn.Close()
			buf := make([]byte, 2048)
			for {
				if _, err := conn.Read(buf); err != nil {
					return
				}
			}
		}()
	}

	ln1, err := srt.Listen("srt", addr, srt.DefaultConfig())
	if err != nil {
		t.Fatal(err)
	}
	var wg sync.WaitGroup
	accept(ln1, &wg)

	var logBuf bytes.Buffer
	log := newLogger(io.MultiWriter(&logBuf, io.Discard))
	tokens := newTokenClient(authCfg, log)
	client := newSRTClient(addr, bare, "", 120*time.Millisecond, 5*time.Second, tokens, log)
	q := NewDropOldestQueue(32)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	var connects atomic.Uint64
	go client.Run(ctx, q.Chan(), func() { connects.Add(1) })

	deadline := time.Now().Add(8 * time.Second)
	for time.Now().Before(deadline) && connects.Load() < 1 {
		q.Push(bytes.Repeat([]byte{0x47}, 1316))
		time.Sleep(20 * time.Millisecond)
	}
	if connects.Load() < 1 {
		t.Fatal("no first connect")
	}
	ln1.Close()
	wg.Wait()

	ln2, err := srt.Listen("srt", addr, srt.DefaultConfig())
	if err != nil {
		t.Fatal(err)
	}
	defer ln2.Close()
	accept(ln2, &wg)
	deadline = time.Now().Add(10 * time.Second)
	for time.Now().Before(deadline) && connects.Load() < 2 {
		q.Push(bytes.Repeat([]byte{0x47}, 1316))
		time.Sleep(20 * time.Millisecond)
	}
	cancel()
	wg.Wait()

	mu.Lock()
	got := append([]string(nil), streamIDs...)
	mu.Unlock()
	if len(got) < 2 {
		t.Fatalf("streamids=%v", got)
	}
	wantA := "publish:dm/test/cam0:token:" + secretA
	wantB := "publish:dm/test/cam0:token:" + secretB
	if got[0] != wantA || got[1] != wantB {
		t.Fatalf("got %v want %s then %s", got, wantA, wantB)
	}
	logged := logBuf.String()
	if strings.Contains(logged, secretA) || strings.Contains(logged, secretB) {
		t.Fatalf("token leaked: %s", logged)
	}
	if !strings.Contains(logged, "streamid=publish:dm/test/cam0") {
		t.Fatalf("missing redacted streamid: %s", logged)
	}
}

func TestSRTNoDialOnTokenDenied(t *testing.T) {
	const addr = "127.0.0.1:19094"
	ca := newTestCA(t)
	_, authCfg := startTokenTLSServer(t, ca, func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusForbidden)
		_, _ = w.Write([]byte(`{"error":"denied"}`))
	})
	dialed := atomic.Bool{}
	ln, err := srt.Listen("srt", addr, srt.DefaultConfig())
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	go func() {
		conn, _, err := ln.Accept(func(req srt.ConnRequest) srt.ConnType {
			dialed.Store(true)
			return srt.PUBLISH
		})
		if err == nil {
			_ = conn.Close()
		}
	}()

	log := newLogger(io.Discard)
	tokens := newTokenClient(authCfg, log)
	client := newSRTClient(addr, "publish:dm/test/cam0", "", 120*time.Millisecond, 5*time.Second, tokens, log)
	q := NewDropOldestQueue(16)
	ctx, cancel := context.WithTimeout(context.Background(), 1500*time.Millisecond)
	defer cancel()
	go client.Run(ctx, q.Chan(), nil)
	for i := 0; i < 40; i++ {
		q.Push(bytes.Repeat([]byte{0x47}, 188))
		time.Sleep(20 * time.Millisecond)
	}
	<-ctx.Done()
	if dialed.Load() {
		t.Fatal("SRT dial must not happen after token 403")
	}
	if tokens.Errors() == 0 {
		t.Fatal("expected token_errors")
	}
	_ = q.Dropped() // queue stays bounded via drop-oldest while token fetch fails
}

func TestSRTModeNoneBareStreamID(t *testing.T) {
	const addr = "127.0.0.1:19095"
	const bare = "publish:dm/test/cam0"
	ln, err := srt.Listen("srt", addr, srt.DefaultConfig())
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	var got atomic.Value
	go func() {
		conn, _, err := ln.Accept(func(req srt.ConnRequest) srt.ConnType {
			got.Store(req.StreamId())
			return srt.PUBLISH
		})
		if err == nil {
			_ = conn.Close()
		}
	}()
	client := newSRTClient(addr, bare, "", 120*time.Millisecond, 5*time.Second, nil, newLogger(io.Discard))
	q := NewDropOldestQueue(8)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	go client.Run(ctx, q.Chan(), nil)
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		q.Push(bytes.Repeat([]byte{0x47}, 188))
		if v, ok := got.Load().(string); ok && v == bare {
			return
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatalf("got=%v", got.Load())
}
