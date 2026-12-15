package video

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"os/exec"
	"strconv"
	"strings"
	"syscall"
	"time"
)

const (
	stopCmdTimeout  = 2 * time.Second
	stopTermTimeout = 2 * time.Second
	stopKillTimeout = 2 * time.Second
)

// RunnerProc is a supervised pipeline runner subprocess.
type RunnerProc struct {
	Cmd    *exec.Cmd
	Stdin  io.WriteCloser
	Stdout io.ReadCloser
	Stderr io.ReadCloser
}

type runnerArgs struct {
	Python    string
	Script    string
	Camera    string
	Width     int
	Height    int
	FPS       int
	Bitrate   int
	GOP       int
	IDRMethod string
}

func startRunner(ctx context.Context, a runnerArgs) (*RunnerProc, error) {
	cmd := exec.CommandContext(ctx, a.Python, a.Script,
		"--camera", a.Camera,
		"--width", strconv.Itoa(a.Width),
		"--height", strconv.Itoa(a.Height),
		"--fps", strconv.Itoa(a.FPS),
		"--bitrate", strconv.Itoa(a.Bitrate),
		"--gop", strconv.Itoa(a.GOP),
		"--idr-method", a.IDRMethod,
	)
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	stdin, err := cmd.StdinPipe()
	if err != nil {
		return nil, err
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return nil, err
	}
	stderr, err := cmd.StderrPipe()
	if err != nil {
		return nil, err
	}
	if err := cmd.Start(); err != nil {
		return nil, err
	}
	return &RunnerProc{Cmd: cmd, Stdin: stdin, Stdout: stdout, Stderr: stderr}, nil
}

func (r *RunnerProc) PID() int {
	if r == nil || r.Cmd == nil || r.Cmd.Process == nil {
		return 0
	}
	return r.Cmd.Process.Pid
}

func (r *RunnerProc) SendJSON(cmd string, extra map[string]any) error {
	if r == nil || r.Stdin == nil {
		return fmt.Errorf("runner stdin closed")
	}
	obj := map[string]any{"cmd": cmd}
	for k, v := range extra {
		obj[k] = v
	}
	b, err := json.Marshal(obj)
	if err != nil {
		return err
	}
	b = append(b, '\n')
	_, err = r.Stdin.Write(b)
	return err
}

// SetBitrate changes the encoder target in the running pipeline (no restart).
func (r *RunnerProc) SetBitrate(bps int) error {
	return r.SendJSON("set_bitrate", map[string]any{"bps": bps})
}

func (r *RunnerProc) ForceIDR() error {
	return r.SendJSON("force_idr", nil)
}

// SignalStop asks the runner to exit: stop cmd → SIGTERM → SIGKILL on the process group.
// Does not Wait — the caller owns a single Wait goroutine.
func (r *RunnerProc) SignalStop() {
	if r == nil || r.Cmd == nil || r.Cmd.Process == nil {
		return
	}
	_ = r.SendJSON("stop", nil)
	pgid := r.Cmd.Process.Pid
	time.AfterFunc(stopCmdTimeout, func() {
		_ = syscall.Kill(-pgid, syscall.SIGTERM)
	})
	time.AfterFunc(stopCmdTimeout+stopTermTimeout, func() {
		_ = syscall.Kill(-pgid, syscall.SIGKILL)
	})
}

// StopBounded signals stop and waits up to the combined timeouts (for shutdown paths
// that do not already have a Wait goroutine).
func (r *RunnerProc) StopBounded() error {
	if r == nil || r.Cmd == nil || r.Cmd.Process == nil {
		return nil
	}
	if r.Cmd.ProcessState != nil && r.Cmd.ProcessState.Exited() {
		return nil
	}
	done := make(chan error, 1)
	go func() { done <- r.Cmd.Wait() }()
	r.SignalStop()
	select {
	case err := <-done:
		return err
	case <-time.After(stopCmdTimeout + stopTermTimeout + stopKillTimeout + time.Second):
		return fmt.Errorf("runner stop timed out pid=%d", r.PID())
	}
}

const stderrRateLimit = 30 * time.Second

func drainStderrEvents(r io.Reader, onEvent func(RunnerEvent), onPlain func(string), onBad func(string, error)) {
	sc := bufio.NewScanner(r)
	sc.Buffer(make([]byte, 0, 64*1024), 1024*1024)
	var (
		lastPlain   string
		lastPlainAt time.Time
	)
	for sc.Scan() {
		line := sc.Text()
		trimmed := strings.TrimSpace(line)
		if trimmed == "" {
			continue
		}
		if !strings.HasPrefix(trimmed, "{") {
			if onPlain != nil {
				now := time.Now()
				if trimmed == lastPlain && now.Sub(lastPlainAt) < stderrRateLimit {
					continue
				}
				lastPlain = trimmed
				lastPlainAt = now
				onPlain(line)
			}
			continue
		}
		ev, err := ParseRunnerEvent(line)
		if err != nil {
			if onBad != nil {
				onBad(line, err)
			}
			continue
		}
		if onEvent != nil {
			onEvent(ev)
		}
	}
}
