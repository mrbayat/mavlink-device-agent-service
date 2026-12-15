package video

import (
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestValidateStreamID(t *testing.T) {
	if err := ValidateStreamID("publish:dm/pi01/cam0"); err != nil {
		t.Fatal(err)
	}
	for _, bad := range []string{"", "dm/pi01/cam0", "publish:foo/bar", "publish:dm//cam0", "read:dm/a/cam0"} {
		if err := ValidateStreamID(bad); err == nil {
			t.Fatalf("expected error for %q", bad)
		}
	}
	if err := ValidateBareStreamID("publish:dm/pi01/cam0:token:secret"); err == nil {
		t.Fatal("credentials in streamid must be rejected in token mode")
	}
	if err := ValidateBareStreamID("publish:dm/pi01/cam0"); err != nil {
		t.Fatal(err)
	}
}

func TestAuthTokenModeRequiresHTTPS(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "video.yaml")
	_ = os.WriteFile(path, []byte(`
video:
  srt:
    address: "127.0.0.1:8890"
    streamid: "publish:dm/pi01/cam0"
  auth:
    mode: token
    token_url: "http://localhost:8443/v1/token"
`), 0o644)
	if _, err := Load(path); err == nil {
		t.Fatal("non-https token_url must fail")
	}
}

func TestAuthDefaultIsToken(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "video.yaml")
	_ = os.WriteFile(path, []byte(`
video:
  srt:
    address: "127.0.0.1:8890"
    streamid: "publish:dm/pi01/cam0"
`), 0o644)
	if _, err := Load(path); err == nil {
		t.Fatal("default token mode without token_url must fail")
	}
}

func TestLoadDefaults(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "video.yaml")
	content := []byte(`
video:
  auth:
    mode: none
  srt:
    address: "192.168.1.10:8890"
    streamid: "publish:dm/pi01/cam0"
`)
	if err := os.WriteFile(path, content, 0o644); err != nil {
		t.Fatal(err)
	}
	f, err := Load(path)
	if err != nil {
		t.Fatal(err)
	}
	if !f.Enabled || f.Width != 1280 || f.BitrateBPS != 2500000 || f.GOP != 20 {
		t.Fatalf("%+v", f)
	}
	if f.Latency != 120*time.Millisecond || f.StallTimeout != 3*time.Second {
		t.Fatalf("timeouts %+v", f)
	}
	if f.PeerIdleTimeout != 5*time.Second || f.StartupTimeout != 10*time.Second {
		t.Fatalf("peer/startup %+v", f)
	}
	if f.CameraDevice != "auto" || f.IDRMethod != "control" {
		t.Fatalf("%+v", f)
	}
	if f.QueueMS != 500 {
		t.Fatalf("queue_ms=%d", f.QueueMS)
	}
	if f.Auth.Mode != AuthModeNone {
		t.Fatalf("auth.mode=%s", f.Auth.Mode)
	}
	cap := f.QueueCap()
	if cap < 64 || cap != QueueCapChunks(2500000, 500) {
		t.Fatalf("queue cap=%d", cap)
	}
}

func TestQueueCapChunks(t *testing.T) {
	if QueueCapChunks(2500000, 500) < 64 {
		t.Fatal("min 64")
	}
	// tiny bitrate still floors at 64
	if QueueCapChunks(1000, 500) != 64 {
		t.Fatal(QueueCapChunks(1000, 500))
	}
}

func TestLoadRejectsBadAddress(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "video.yaml")
	_ = os.WriteFile(path, []byte("video:\n  srt:\n    address: bad\n    streamid: publish:dm/a/cam0\n"), 0o644)
	if _, err := Load(path); err == nil {
		t.Fatal("expected error")
	}
}

func TestLoadPeerIdleTimeout(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "video.yaml")
	_ = os.WriteFile(path, []byte(`
video:
  auth:
    mode: none
  srt:
    address: "127.0.0.1:8890"
    streamid: "publish:dm/pi01/cam0"
    peer_idle_timeout: 8s
`), 0o644)
	f, err := Load(path)
	if err != nil {
		t.Fatal(err)
	}
	if f.PeerIdleTimeout != 8*time.Second {
		t.Fatalf("got %v", f.PeerIdleTimeout)
	}
}

func TestLoadRejectsShortPeerIdleTimeout(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "video.yaml")
	_ = os.WriteFile(path, []byte(`
video:
  auth:
    mode: none
  srt:
    address: "127.0.0.1:8890"
    streamid: "publish:dm/pi01/cam0"
    peer_idle_timeout: 500ms
`), 0o644)
	if _, err := Load(path); err == nil {
		t.Fatal("expected error")
	}
}

func TestAdaptiveBitrateConfig(t *testing.T) {
	const head = "video:\n  srt:\n    address: \"127.0.0.1:8890\"\n    streamid: \"publish:dm/x/cam0\"\n  auth:\n    mode: none\n  encoder:\n    bitrate_bps: 2000000\n"
	for _, tc := range []struct {
		name     string
		extra    string
		adaptive bool
		min      int
		bad      bool
	}{
		{name: "absent: fixed bitrate, as before", extra: "", adaptive: false, min: 300_000},
		{name: "on with default floor", extra: "    adaptive: true\n", adaptive: true, min: 300_000},
		{name: "on with a floor", extra: "    adaptive: true\n    min_bitrate_bps: 500000\n", adaptive: true, min: 500_000},
		{name: "floor above the ceiling is the ceiling", extra: "    adaptive: true\n    min_bitrate_bps: 9000000\n", adaptive: true, min: 2_000_000},
		{name: "negative floor", extra: "    adaptive: true\n    min_bitrate_bps: -1\n", bad: true},
	} {
		f, err := parse([]byte(head + tc.extra))
		if tc.bad {
			if err == nil {
				t.Fatalf("%s: accepted", tc.name)
			}
			continue
		}
		if err != nil {
			t.Fatalf("%s: %v", tc.name, err)
		}
		if f.Adaptive != tc.adaptive || f.MinBitrateBPS != tc.min || f.BitrateBPS != 2_000_000 {
			t.Fatalf("%s: adaptive=%v min=%d bitrate=%d", tc.name, f.Adaptive, f.MinBitrateBPS, f.BitrateBPS)
		}
	}
}
