package video

import (
	"context"
	"fmt"
	"io"
	"os"
	"os/signal"
	"syscall"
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
	fmt.Fprintf(stdout, "  srt=%s streamid=%s\n", cfg.SRTAddress, cfg.StreamID)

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
	fmt.Fprintf(stdout, "CHECK: PASS\n")
	return 0
}
