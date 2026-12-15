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

// scriptedSRT is connected from the start and reports whatever link the test sets.
type scriptedSRT struct {
	noopSRT
	congested atomic.Bool
	sent      atomic.Uint64
}

func (s *scriptedSRT) LiveStats() abrSample {
	out := abrSample{Connected: true, OK: true, RTTms: 30, BufMS: 50, PktSent: s.sent.Add(200)}
	if s.congested.Load() {
		out.RTTms, out.BufMS = 900, 900
	}
	return out
}

type lockedLog struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (l *lockedLog) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.buf.Write(p)
}

func (l *lockedLog) String() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.buf.String()
}

func abrSupervisor(t *testing.T, adaptive bool) (*Supervisor, *scriptedSRT, *lockedLog, string, *[]int) {
	t.Helper()
	cmdLog := filepath.Join(t.TempDir(), "cmds.jsonl")
	script := filepath.Join("testdata", "fake-runner.py")
	cfg := testCfg(t, "127.0.0.1:19995")
	cfg.BitrateBPS, cfg.MinBitrateBPS, cfg.Adaptive = 2_000_000, 300_000, adaptive
	logs := &lockedLog{}
	sup := NewSupervisor(cfg, script, logs)
	sup.abrTick = 20 * time.Millisecond
	sup.resolveCamera = func(string) (string, error) { return "/dev/fake", nil }
	sup.deviceExists = func(string) bool { return true }
	var mu sync.Mutex
	started := []int{}
	sup.startRunner = func(ctx context.Context, a runnerArgs) (*RunnerProc, error) {
		mu.Lock()
		started = append(started, a.Bitrate)
		mu.Unlock()
		cmd := exec.CommandContext(ctx, a.Python, script)
		cmd.Env = append(os.Environ(), "FAKE_RUNNER_MODE=stream", "FAKE_RUNNER_DURATION=20", "FAKE_RUNNER_CMD_LOG="+cmdLog)
		stdin, _ := cmd.StdinPipe()
		stdout, _ := cmd.StdoutPipe()
		stderr, _ := cmd.StderrPipe()
		if err := cmd.Start(); err != nil {
			return nil, err
		}
		return &RunnerProc{Cmd: cmd, Stdin: stdin, Stdout: stdout, Stderr: stderr}, nil
	}
	srt := &scriptedSRT{noopSRT: noopSRT{fireConnect: true}}
	sup.newSRT = func() srtDialer { return srt }
	return sup, srt, logs, cmdLog, &started
}

func waitFor(t *testing.T, what string, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(8 * time.Second)
	for !cond() {
		if time.Now().After(deadline) {
			t.Fatalf("timed out waiting for %s", what)
		}
		time.Sleep(10 * time.Millisecond)
	}
}

// A congested link lowers the target, the running encoder is told, the change
// is logged with its reason, and the status line shows the current target.
func TestSupervisorLowersBitrateOnCongestion(t *testing.T) {
	sup, srt, logs, cmdLog, _ := abrSupervisor(t, true)
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- sup.Run(ctx) }()
	defer func() { cancel(); <-done }()

	waitFor(t, "the runner", func() bool { return sup.getRunner() != nil })
	time.Sleep(200 * time.Millisecond) // ten healthy readings
	if got := sup.bitrate.Load(); got != 2_000_000 {
		t.Fatalf("target on a healthy link: %d", got)
	}

	srt.congested.Store(true)
	waitFor(t, "a lower target", func() bool { return sup.bitrate.Load() < 2_000_000 })
	if got := sup.bitrate.Load(); got != 1_200_000 {
		t.Fatalf("first cut: %d, want 1200000", got)
	}
	waitFor(t, "set_bitrate at the runner", func() bool {
		body, _ := os.ReadFile(cmdLog)
		return strings.Contains(string(body), `"set_bitrate"`) && strings.Contains(string(body), "1200000")
	})
	if !strings.Contains(logs.String(), "event=bitrate_change from=2000000 to=1200000 reason=rtt") {
		t.Fatalf("change not logged:\n%s", logs.String())
	}

	sup.emitStatus(srt, NewDropOldestQueue(4), &atomic.Uint64{}, time.Second)
	if !strings.Contains(logs.String(), "bitrate_bps=1200000 adaptive=true") {
		t.Fatalf("status line does not show the target:\n%s", logs.String())
	}
}

// A runner that starts while the target is lowered starts at that target.
func TestRunnerRestartKeepsLoweredBitrate(t *testing.T) {
	sup, srt, _, _, started := abrSupervisor(t, true)
	srt.congested.Store(true)
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- sup.Run(ctx) }()
	defer func() { cancel(); <-done }()

	waitFor(t, "a lower target", func() bool { return sup.bitrate.Load() < 2_000_000 })
	waitFor(t, "the runner", func() bool { return sup.getRunner() != nil })
	lowered := sup.bitrate.Load()
	first := sup.getRunner()
	first.SignalStop()
	waitFor(t, "a second runner", func() bool { r := sup.getRunner(); return r != nil && r != first })
	if got := int64((*started)[len(*started)-1]); got > lowered {
		t.Fatalf("restarted runner got %d, target was already %d", got, lowered)
	}
}

// Switched off, nothing moves and the encoder is never told anything.
func TestBitrateIsFixedWhenAdaptiveIsOff(t *testing.T) {
	sup, srt, logs, cmdLog, _ := abrSupervisor(t, false)
	srt.congested.Store(true)
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- sup.Run(ctx) }()
	defer func() { cancel(); <-done }()

	waitFor(t, "the runner", func() bool { return sup.getRunner() != nil })
	time.Sleep(300 * time.Millisecond)
	if got := sup.bitrate.Load(); got != 2_000_000 {
		t.Fatalf("target moved to %d with adaptive off", got)
	}
	if body, _ := os.ReadFile(cmdLog); strings.Contains(string(body), "set_bitrate") {
		t.Fatalf("runner was told to change bitrate:\n%s", body)
	}
	if strings.Contains(logs.String(), "bitrate_change") {
		t.Fatalf("change logged with adaptive off:\n%s", logs.String())
	}
}
