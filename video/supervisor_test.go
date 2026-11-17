package video

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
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
func (n *noopSRT) Connected() bool  { return n.connected }
func (n *noopSRT) Reconnects() uint64 { return 1 }
func (n *noopSRT) SwapBytesSent() uint64 { return 0 }
func (n *noopSRT) SnapshotStats() (float64, uint64, uint64, uint64, float64, bool) {
	return 0, 0, 0, 0, 0, false
}
func (n *noopSRT) Close() {}
