//go:build e2e_secured

package video

import (
	"bytes"
	"context"
	"io"
	"os"
	"path/filepath"
	"testing"
	"time"
)

// TestE2ESecuredPublish publishes synthetic TS to the Phase 6a secured stack
// using the Agent token client + SRT dialer and the dm_link bench certificate.
//
// Setup (mavlink-device-video-service):
//
//	DEV_SERVER_NAMES=localhost,127.0.0.1 make dev-bench-identities
//	rm -rf deploy/certs && mkdir -p deploy/certs
//	cp -a deploy/bench/ca deploy/certs/ca && cp -a deploy/bench/server deploy/certs/server
//	make up && make dev-policy-grant
//
// Run:
//
//	VIDEO_BENCH_ROOT=../mavlink-device-video-service/deploy/bench \
//	  go test -tags e2e_secured ./video -run TestE2ESecuredPublish -count=1 -v
func TestE2ESecuredPublish(t *testing.T) {
	root := os.Getenv("VIDEO_BENCH_ROOT")
	if root == "" {
		t.Skip("VIDEO_BENCH_ROOT not set")
	}
	dmDir := filepath.Join(root, "dm_link")
	const path = "dm/11111111-1111-4111-8111-111111111111/cam0"
	auth := AuthConfig{
		Mode:       AuthModeToken,
		TokenURL:   envOr("VIDEO_TOKEN_URL", "https://localhost:8443/v1/token"),
		ServerName: envOr("VIDEO_TOKEN_SERVER_NAME", "localhost"),
		CAFile:     filepath.Join(dmDir, "ca.pem"),
		CertFile:   filepath.Join(dmDir, "client.pem"),
		KeyFile:    filepath.Join(dmDir, "client.key"),
		Timeout:    5 * time.Second,
	}
	var logBuf bytes.Buffer
	tokens := newTokenClient(auth, newLogger(&logBuf))
	client := newSRTClient(
		envOr("VIDEO_SRT_ADDR", "127.0.0.1:8890"),
		"publish:"+path,
		"",
		120*time.Millisecond,
		5*time.Second,
		tokens,
		newLogger(io.MultiWriter(&logBuf, io.Discard)),
	)
	q := NewDropOldestQueue(64)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	var connected int
	go client.Run(ctx, q.Chan(), func() { connected++ })

	deadline := time.Now().Add(25 * time.Second)
	for time.Now().Before(deadline) {
		q.Push(bytes.Repeat([]byte{0x47}, 1316))
		if connected >= 1 {
			// Keep pushing briefly so MediaMTX sees the caller; synthetic TS may not
			// produce a ready path, but token+SRT auth already succeeded.
			time.Sleep(500 * time.Millisecond)
			cancel()
			logged := logBuf.String()
			if !bytes.Contains([]byte(logged), []byte("event=token_ok")) {
				t.Fatalf("missing token_ok: %s", logged)
			}
			if !bytes.Contains([]byte(logged), []byte("event=srt_connected")) {
				t.Fatalf("missing srt_connected: %s", logged)
			}
			if bytes.Contains([]byte(logged), []byte(":token:")) {
				t.Fatalf("credentialed streamid logged: %s", logged)
			}
			return
		}
		time.Sleep(400 * time.Millisecond)
	}
	t.Fatalf("SRT never connected; log=%s", logBuf.String())
}

func envOr(k, def string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return def
}
