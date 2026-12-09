package video

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/signal"
	"syscall"
	"time"
)

// Run loads config, installs the embedded runner, and supervises until SIGINT/SIGTERM.
func Run(configPath string, stderr io.Writer) int {
	cfg, err := Load(configPath)
	if err != nil {
		fmt.Fprintf(stderr, "video config: %v\n", err)
		return 2
	}
	if !cfg.Enabled {
		fmt.Fprintf(stderr, "video.enabled=false; exiting\n")
		return 0
	}
	runtimeDir := cfg.ResolveRuntimeDir()
	script, err := InstallRunner(runtimeDir)
	if err != nil {
		fmt.Fprintf(stderr, "install runner: %v\n", err)
		return 1
	}
	sum, _ := RunnerSHA256()
	log := newLogger(stderr)
	log.event("event", "runner_installed", "path", script, "sha256", sum, "runtime_dir", runtimeDir)

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	sup := NewSupervisor(cfg, script, stderr)
	if err := sup.Run(ctx); err != nil {
		fmt.Fprintf(stderr, "supervisor: %v\n", err)
		return 1
	}
	log.event("event", "stopped")
	return 0
}

// Check validates config and host prerequisites (camera, python, gi, gst elements).
func Check(configPath string, stdout, stderr io.Writer) int {
	cfg, err := Load(configPath)
	if err != nil {
		fmt.Fprintf(stderr, "FAIL config: %v\n", err)
		return 1
	}
	fmt.Fprintf(stdout, "OK config %s\n", configPath)
	fmt.Fprintf(stdout, "  srt=%s streamid=%s auth=%s\n", cfg.SRTAddress, cfg.StreamID, cfg.Auth.Mode)

	runtimeDir := cfg.ResolveRuntimeDir()
	if err := os.MkdirAll(runtimeDir, 0o700); err != nil {
		fmt.Fprintf(stderr, "FAIL runtime_dir: %v\n", err)
		return 1
	}
	script, err := InstallRunner(runtimeDir)
	if err != nil {
		fmt.Fprintf(stderr, "FAIL install runner: %v\n", err)
		return 1
	}
	fmt.Fprintf(stdout, "OK runner %s\n", script)

	cam, err := ResolveCamera(cfg.CameraDevice)
	if err != nil {
		fmt.Fprintf(stderr, "FAIL camera: %v\n", err)
		return 1
	}
	fmt.Fprintf(stdout, "OK camera %s\n", cam)

	if code := checkHost(stdout, stderr, cfg.Python); code != 0 {
		return code
	}
	if cfg.Auth.Mode == AuthModeToken {
		if code := checkToken(cfg, stdout, stderr); code != 0 {
			return code
		}
	} else {
		fmt.Fprintf(stdout, "OK auth mode=none (DEV ONLY; skipped token request)\n")
	}
	fmt.Fprintf(stdout, "CHECK: PASS\n")
	return 0
}

func checkToken(cfg *File, stdout, stderr io.Writer) int {
	path, err := StreamPath(cfg.StreamID)
	if err != nil {
		fmt.Fprintf(stderr, "FAIL streamid: %v\n", err)
		return 1
	}
	log := newLogger(io.Discard)
	client := newTokenClient(cfg.Auth, log)
	ctx, cancel := context.WithTimeout(context.Background(), cfg.Auth.Timeout+time.Second)
	defer cancel()
	_, err = client.Fetch(ctx, tokenActionPublish, path)
	switch {
	case err == nil:
		fmt.Fprintf(stdout, "OK token publish HTTP 200\n")
		return 0
	case errors.Is(err, ErrTokenDenied):
		fmt.Fprintf(stderr, "FAIL token publish HTTP 403 (denied)\n")
		return 1
	case errors.Is(err, ErrTokenUnavailable):
		fmt.Fprintf(stderr, "FAIL token publish HTTP 503 (unavailable)\n")
		return 1
	default:
		fmt.Fprintf(stderr, "FAIL token publish: %v\n", err)
		return 1
	}
}
