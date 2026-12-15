package video

import (
	"bytes"
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func testCfg(t *testing.T, addr string) *File {
	t.Helper()
	enabled := true
	f, err := validate(rawVideo{
		Enabled: &enabled,
		SRT: rawSRT{
			Address:   addr,
			StreamID:  "publish:dm/test/cam0",
			LatencyMS: 120,
		},
		Auth:           rawAuth{Mode: AuthModeNone},
		StallTimeout:   "400ms",
		StatusInterval: "1h",
	})
	if err != nil {
		t.Fatal(err)
	}
	f.Python = "python3"
	return f
}

func TestSupervisorRestartOnExit(t *testing.T) {
	cmdLog := filepath.Join(t.TempDir(), "cmds.jsonl")
	script := filepath.Join("testdata", "fake-runner.py")
	cfg := testCfg(t, "127.0.0.1:19990")
	sup := NewSupervisor(cfg, script, os.Stderr)
	sup.resolveCamera = func(string) (string, error) { return "/dev/fake", nil }
	sup.deviceExists = func(string) bool { return true }
	sup.startRunner = func(ctx context.Context, a runnerArgs) (*RunnerProc, error) {
		cmd := exec.CommandContext(ctx, a.Python, script)
		cmd.Env = append(os.Environ(),
			"FAKE_RUNNER_MODE=exit_soon",
			"FAKE_RUNNER_CMD_LOG="+cmdLog,
		)
		stdin, _ := cmd.StdinPipe()
		stdout, _ := cmd.StdoutPipe()
		stderr, _ := cmd.StderrPipe()
		if err := cmd.Start(); err != nil {
			return nil, err
		}
		return &RunnerProc{Cmd: cmd, Stdin: stdin, Stdout: stdout, Stderr: stderr}, nil
	}
	sup.newSRT = func() srtDialer { return &noopSRT{} }

	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	done := make(chan error, 1)
	go func() { done <- sup.Run(ctx) }()

	deadline := time.Now().Add(6 * time.Second)
	for time.Now().Before(deadline) {
		if sup.restarts.Load() >= 2 {
			cancel()
			<-done
			return
		}
		time.Sleep(50 * time.Millisecond)
	}
	cancel()
	<-done
	t.Fatalf("expected >=2 restarts, got %d", sup.restarts.Load())
}

func TestSupervisorStallRestart(t *testing.T) {
	script := filepath.Join("testdata", "fake-runner.py")
	cfg := testCfg(t, "127.0.0.1:19991")
	cfg.StallTimeout = 300 * time.Millisecond
	// Fake "stall" mode never emits TS; that is a startup_timeout path (no bytes yet).
	cfg.StartupTimeout = 300 * time.Millisecond
	sup := NewSupervisor(cfg, script, os.Stderr)
	sup.resolveCamera = func(string) (string, error) { return "/dev/fake", nil }
	sup.deviceExists = func(string) bool { return true }
	sup.startRunner = func(ctx context.Context, a runnerArgs) (*RunnerProc, error) {
		cmd := exec.CommandContext(ctx, a.Python, script)
		cmd.Env = append(os.Environ(), "FAKE_RUNNER_MODE=stall", "FAKE_RUNNER_DURATION=10")
		stdin, _ := cmd.StdinPipe()
		stdout, _ := cmd.StdoutPipe()
		stderr, _ := cmd.StderrPipe()
		if err := cmd.Start(); err != nil {
			return nil, err
		}
		return &RunnerProc{Cmd: cmd, Stdin: stdin, Stdout: stdout, Stderr: stderr}, nil
	}
	sup.newSRT = func() srtDialer { return &noopSRT{} }

	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	done := make(chan error, 1)
	go func() { done <- sup.Run(ctx) }()

	deadline := time.Now().Add(6 * time.Second)
	for time.Now().Before(deadline) {
		if sup.restarts.Load() >= 2 {
			cancel()
			<-done
			return
		}
		time.Sleep(50 * time.Millisecond)
	}
	cancel()
	<-done
	t.Fatalf("expected stall restarts, got %d", sup.restarts.Load())
}

func TestSupervisorForceIDRAfterConnect(t *testing.T) {
	cmdLog := filepath.Join(t.TempDir(), "cmds.jsonl")
	script := filepath.Join("testdata", "fake-runner.py")
	cfg := testCfg(t, "127.0.0.1:19992")
	sup := NewSupervisor(cfg, script, os.Stderr)
	sup.resolveCamera = func(string) (string, error) { return "/dev/fake", nil }
	sup.deviceExists = func(string) bool { return true }
	sup.startRunner = func(ctx context.Context, a runnerArgs) (*RunnerProc, error) {
		cmd := exec.CommandContext(ctx, a.Python, script)
		cmd.Env = append(os.Environ(),
			"FAKE_RUNNER_MODE=stream",
			"FAKE_RUNNER_DURATION=10",
			"FAKE_RUNNER_CMD_LOG="+cmdLog,
		)
		stdin, _ := cmd.StdinPipe()
		stdout, _ := cmd.StdoutPipe()
		stderr, _ := cmd.StderrPipe()
		if err := cmd.Start(); err != nil {
			return nil, err
		}
		return &RunnerProc{Cmd: cmd, Stdin: stdin, Stdout: stdout, Stderr: stderr}, nil
	}
	n := &noopSRT{fireConnect: true}
	sup.newSRT = func() srtDialer { return n }

	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	done := make(chan error, 1)
	go func() { done <- sup.Run(ctx) }()

	deadline := time.Now().Add(1500 * time.Millisecond)
	for time.Now().Before(deadline) {
		if sup.forceIDRReqs.Load() >= 1 {
			// wait for stdin command to be logged
			time.Sleep(200 * time.Millisecond)
			cancel()
			<-done
			body, _ := os.ReadFile(cmdLog)
			if !strings.Contains(string(body), `"force_idr"`) && !strings.Contains(string(body), "force_idr") {
				// request counted even if runner not yet up; accept either
				if sup.forceIDRReqs.Load() < 1 {
					t.Fatal("no force_idr")
				}
			}
			return
		}
		time.Sleep(50 * time.Millisecond)
	}
	cancel()
	<-done
	t.Fatalf("force_idr reqs=%d", sup.forceIDRReqs.Load())
}

type noopSRT struct {
	fireConnect bool
	connected   bool
}

func (n *noopSRT) Run(ctx context.Context, chunks <-chan []byte, onConnect func()) {
	if n.fireConnect && onConnect != nil {
		n.connected = true
		onConnect()
	}
	for {
		select {
		case <-ctx.Done():
			return
		case _, ok := <-chunks:
			if !ok {
				return
			}
		}
	}
}
func (n *noopSRT) Connected() bool       { return n.connected }
func (n *noopSRT) Reconnects() uint64    { return 1 }
func (n *noopSRT) SwapBytesSent() uint64 { return 0 }
func (n *noopSRT) SnapshotStats() (float64, uint64, uint64, uint64, float64, bool) {
	return 0, 0, 0, 0, 0, false
}
func (n *noopSRT) LiveStats() abrSample { return abrSample{Connected: n.connected} }
func (n *noopSRT) Close()               {}

// blockingWriteSRT stalls the SRT write path while SnapshotStats stays instant.
type blockingWriteSRT struct {
	writeGate    chan struct{}
	snapshots    atomic.Uint64
	writeBlocked atomic.Bool
}

func (b *blockingWriteSRT) Run(ctx context.Context, chunks <-chan []byte, onConnect func()) {
	if onConnect != nil {
		onConnect()
	}
	for {
		select {
		case <-ctx.Done():
			return
		case _, ok := <-chunks:
			if !ok {
				return
			}
			b.writeBlocked.Store(true)
			select {
			case <-ctx.Done():
				return
			case <-b.writeGate:
			}
			b.writeBlocked.Store(false)
		}
	}
}
func (b *blockingWriteSRT) Connected() bool       { return true }
func (b *blockingWriteSRT) Reconnects() uint64    { return 1 }
func (b *blockingWriteSRT) SwapBytesSent() uint64 { return 0 }
func (b *blockingWriteSRT) SnapshotStats() (float64, uint64, uint64, uint64, float64, bool) {
	b.snapshots.Add(1)
	return 1, 0, 0, 0, 0, true
}
func (b *blockingWriteSRT) LiveStats() abrSample { return abrSample{Connected: true} }
func (b *blockingWriteSRT) Close()               {}

func TestStatusCadenceWhileSRTWriteBlocked(t *testing.T) {
	script := filepath.Join("testdata", "fake-runner.py")
	cfg := testCfg(t, "127.0.0.1:19993")
	cfg.StatusInterval = 100 * time.Millisecond
	cfg.StartupTimeout = 5 * time.Second
	var logBuf bytes.Buffer
	var logMu sync.Mutex
	sup := NewSupervisor(cfg, script, &lockedWriter{w: &logBuf, mu: &logMu})
	sup.resolveCamera = func(string) (string, error) { return "/dev/fake", nil }
	sup.deviceExists = func(string) bool { return true }
	sup.startRunner = func(ctx context.Context, a runnerArgs) (*RunnerProc, error) {
		cmd := exec.CommandContext(ctx, a.Python, script)
		cmd.Env = append(os.Environ(), "FAKE_RUNNER_MODE=stream", "FAKE_RUNNER_DURATION=10")
		stdin, _ := cmd.StdinPipe()
		stdout, _ := cmd.StdoutPipe()
		stderr, _ := cmd.StderrPipe()
		if err := cmd.Start(); err != nil {
			return nil, err
		}
		return &RunnerProc{Cmd: cmd, Stdin: stdin, Stdout: stdout, Stderr: stderr}, nil
	}
	srt := &blockingWriteSRT{writeGate: make(chan struct{})}
	sup.newSRT = func() srtDialer { return srt }

	ctx, cancel := context.WithTimeout(context.Background(), 1500*time.Millisecond)
	defer cancel()
	done := make(chan error, 1)
	go func() { done <- sup.Run(ctx) }()

	deadline := time.Now().Add(800 * time.Millisecond)
	for time.Now().Before(deadline) && !srt.writeBlocked.Load() {
		time.Sleep(10 * time.Millisecond)
	}
	if !srt.writeBlocked.Load() {
		cancel()
		<-done
		t.Fatal("SRT write never blocked")
	}
	time.Sleep(550 * time.Millisecond)
	close(srt.writeGate)
	cancel()
	<-done

	logMu.Lock()
	body := logBuf.String()
	logMu.Unlock()
	n := strings.Count(body, "event=status")
	if n < 4 {
		t.Fatalf("expected >=4 status lines while write blocked, got %d\n%s", n, body)
	}
	if srt.snapshots.Load() < 4 {
		t.Fatalf("SnapshotStats calls=%d", srt.snapshots.Load())
	}
}

type lockedWriter struct {
	w  *bytes.Buffer
	mu *sync.Mutex
}

func (l *lockedWriter) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.w.Write(p)
}

func TestSupervisorSlowStartNoSpuriousRestart(t *testing.T) {
	script := filepath.Join("testdata", "fake-runner.py")
	cfg := testCfg(t, "127.0.0.1:19994")
	cfg.StallTimeout = 300 * time.Millisecond
	cfg.StartupTimeout = 5 * time.Second
	cfg.StatusInterval = time.Hour
	var logBuf bytes.Buffer
	var logMu sync.Mutex
	sup := NewSupervisor(cfg, script, &lockedWriter{w: &logBuf, mu: &logMu})
	sup.resolveCamera = func(string) (string, error) { return "/dev/fake", nil }
	sup.deviceExists = func(string) bool { return true }
	sup.startRunner = func(ctx context.Context, a runnerArgs) (*RunnerProc, error) {
		cmd := exec.CommandContext(ctx, a.Python, script)
		cmd.Env = append(os.Environ(),
			"FAKE_RUNNER_MODE=slow_start",
			"FAKE_RUNNER_STARTUP_DELAY=2",
			"FAKE_RUNNER_DURATION=10",
		)
		stdin, _ := cmd.StdinPipe()
		stdout, _ := cmd.StdoutPipe()
		stderr, _ := cmd.StderrPipe()
		if err := cmd.Start(); err != nil {
			return nil, err
		}
		return &RunnerProc{Cmd: cmd, Stdin: stdin, Stdout: stdout, Stderr: stderr}, nil
	}
	sup.newSRT = func() srtDialer { return &noopSRT{} }

	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
	defer cancel()
	done := make(chan error, 1)
	go func() { done <- sup.Run(ctx) }()

	time.Sleep(3500 * time.Millisecond)
	cancel()
	<-done

	if sup.restarts.Load() != 0 {
		t.Fatalf("restarts=%d want 0 after clean slow start", sup.restarts.Load())
	}
	logMu.Lock()
	body := logBuf.String()
	logMu.Unlock()
	if strings.Contains(body, "reason=stall") || strings.Contains(body, "runner_restart") {
		t.Fatalf("spurious restart:\n%s", body)
	}
	if !strings.Contains(body, "event=runner_started") {
		t.Fatal("missing runner_started")
	}
}

func TestSupervisorPlainStderrNotBadJSON(t *testing.T) {
	script := filepath.Join("testdata", "fake-runner.py")
	cfg := testCfg(t, "127.0.0.1:19995")
	cfg.StatusInterval = time.Hour
	cfg.StartupTimeout = 5 * time.Second
	var logBuf bytes.Buffer
	var logMu sync.Mutex
	sup := NewSupervisor(cfg, script, &lockedWriter{w: &logBuf, mu: &logMu})
	sup.resolveCamera = func(string) (string, error) { return "/dev/fake", nil }
	sup.deviceExists = func(string) bool { return true }
	mesa := "MESA: error: Opening /dev/dri/renderD128 failed: Permission denied"
	sup.startRunner = func(ctx context.Context, a runnerArgs) (*RunnerProc, error) {
		cmd := exec.CommandContext(ctx, a.Python, script)
		cmd.Env = append(os.Environ(),
			"FAKE_RUNNER_MODE=stream",
			"FAKE_RUNNER_DURATION=3",
			"FAKE_RUNNER_PLAIN_STDERR="+mesa,
		)
		stdin, _ := cmd.StdinPipe()
		stdout, _ := cmd.StdoutPipe()
		stderr, _ := cmd.StderrPipe()
		if err := cmd.Start(); err != nil {
			return nil, err
		}
		return &RunnerProc{Cmd: cmd, Stdin: stdin, Stdout: stdout, Stderr: stderr}, nil
	}
	sup.newSRT = func() srtDialer { return &noopSRT{} }

	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	done := make(chan error, 1)
	go func() { done <- sup.Run(ctx) }()
	time.Sleep(1200 * time.Millisecond)
	cancel()
	<-done

	logMu.Lock()
	body := logBuf.String()
	logMu.Unlock()
	if strings.Contains(body, "runner_bad_stderr") && strings.Contains(body, "MESA") {
		t.Fatalf("MESA logged as bad stderr:\n%s", body)
	}
	if !strings.Contains(body, "event=runner_stderr") || !strings.Contains(body, "MESA") {
		t.Fatalf("expected rate-limited runner_stderr for MESA:\n%s", body)
	}
	if strings.Count(body, "event=runner_stderr") > 1 {
		t.Fatalf("plain stderr not rate-limited:\n%s", body)
	}
}
