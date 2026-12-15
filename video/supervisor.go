package video

import (
	"context"
	"fmt"
	"io"
	"strconv"
	"sync"
	"sync/atomic"
	"time"
)

// State of the runner supervision loop.
type State string

const (
	StateWaitingCamera  State = "waiting_camera"
	StateStartingRunner State = "starting_runner"
	StateStreaming      State = "streaming"
	StateBackoff        State = "backoff"
)

// Supervisor owns runner lifecycle and SRT publish.
type Supervisor struct {
	cfg    *File
	log    *logger
	script string
	python string
	tokens *TokenClient

	resolveCamera func(string) (string, error)
	deviceExists  func(string) bool
	startRunner   func(context.Context, runnerArgs) (*RunnerProc, error)
	newSRT        func() srtDialer
	abrTick       time.Duration

	state        atomic.Value // State
	restarts     atomic.Uint64
	fpsMilli     atomic.Uint64
	camera       atomic.Value // string
	forceIDRReqs atomic.Uint64
	bitrate      atomic.Int64 // encoder target in bit/s; moves only when cfg.Adaptive

	runnerMu sync.Mutex
	runner   *RunnerProc
}

type srtDialer interface {
	Run(ctx context.Context, chunks <-chan []byte, onConnect func())
	Connected() bool
	Reconnects() uint64
	SwapBytesSent() uint64
	SnapshotStats() (rtt float64, retrans, loss, byteBuf uint64, sendRate float64, ok bool)
	LiveStats() abrSample
	Close()
}

// NewSupervisor builds a supervisor. scriptPath is the installed runner main script.
func NewSupervisor(cfg *File, scriptPath string, stderr io.Writer) *Supervisor {
	s := &Supervisor{
		cfg:    cfg,
		log:    newLogger(stderr),
		script: scriptPath,
		python: cfg.Python,
	}
	s.state.Store(StateWaitingCamera)
	s.camera.Store("")
	s.bitrate.Store(int64(cfg.BitrateBPS))
	s.abrTick = abrTick
	s.resolveCamera = ResolveCamera
	s.deviceExists = DeviceExists
	s.startRunner = startRunner
	if cfg.Auth.Mode == AuthModeToken {
		s.tokens = newTokenClient(cfg.Auth, s.log)
	} else {
		s.log.event("event", "auth_disabled", "note", "DEV ONLY")
	}
	s.newSRT = func() srtDialer {
		return newSRTClient(cfg.SRTAddress, cfg.StreamID, cfg.Passphrase, cfg.Latency, cfg.PeerIdleTimeout, s.tokens, s.log)
	}
	return s
}

func (s *Supervisor) State() State {
	v, _ := s.state.Load().(State)
	return v
}

func (s *Supervisor) setState(st State) {
	prev := s.State()
	if prev == st {
		return
	}
	s.state.Store(st)
	s.log.event("event", "state", "from", string(prev), "to", string(st))
}

func (s *Supervisor) setRunner(r *RunnerProc) {
	s.runnerMu.Lock()
	s.runner = r
	s.runnerMu.Unlock()
}

func (s *Supervisor) getRunner() *RunnerProc {
	s.runnerMu.Lock()
	defer s.runnerMu.Unlock()
	return s.runner
}

func (s *Supervisor) requestForceIDR(reason string) {
	s.forceIDRReqs.Add(1)
	s.log.event("event", "force_idr_request", "reason", reason)
	if r := s.getRunner(); r != nil {
		_ = r.ForceIDR()
	}
}

// Run blocks until ctx is cancelled.
func (s *Supervisor) Run(ctx context.Context) error {
	queue := NewDropOldestQueue(s.cfg.QueueCap())
	srtClient := s.newSRT()
	defer srtClient.Close()

	go srtClient.Run(ctx, queue.Chan(), func() {
		// Drop stale TS accumulated while SRT was down before forcing a keyframe.
		flushed := queue.Flush()
		s.log.event("event", "srt_queue_flushed", "bytes", strconv.FormatUint(flushed, 10))
		s.requestForceIDR("srt_connect")
	})

	var (
		lastByte atomic.Int64 // unix nano
		stableAt time.Time
		attempt  int
		appBytes atomic.Uint64
	)
	lastByte.Store(time.Now().UnixNano())

	go s.statusLoop(ctx, srtClient, queue, &appBytes)
	if s.cfg.Adaptive {
		go s.abrLoop(ctx, srtClient, s.abrTick)
	}

	for {
		if ctx.Err() != nil {
			s.stopCurrent()
			return nil
		}

		s.setState(StateWaitingCamera)
		cam, err := s.resolveCamera(s.cfg.CameraDevice)
		if err != nil {
			s.log.event("event", "camera_wait", "err", err.Error())
			if !sleepCtx(ctx, backoffDelay(attempt, randUnit())) {
				return nil
			}
			attempt++
			continue
		}
		s.camera.Store(cam)

		s.setState(StateStartingRunner)
		r, err := s.startRunner(ctx, runnerArgs{
			Python:    s.python,
			Script:    s.script,
			Camera:    cam,
			Width:     s.cfg.Width,
			Height:    s.cfg.Height,
			FPS:       s.cfg.FPS,
			Bitrate:   int(s.bitrate.Load()),
			GOP:       s.cfg.GOP,
			IDRMethod: s.cfg.IDRMethod,
		})
		if err != nil {
			s.log.event("event", "runner_start_error", "err", err.Error())
			s.setState(StateBackoff)
			if !sleepCtx(ctx, backoffDelay(attempt, randUnit())) {
				return nil
			}
			attempt++
			continue
		}
		s.setRunner(r)
		startedAt := time.Now()
		lastByte.Store(startedAt.UnixNano())
		var gotBytes atomic.Bool
		stableAt = time.Time{}
		s.setState(StateStreaming)
		s.log.event("event", "runner_started", "pid", strconv.Itoa(r.PID()), "camera", cam)
		if srtClient.Connected() {
			s.requestForceIDR("runner_started_while_srt_up")
		}

		stderrDone := make(chan struct{})
		go func(rp *RunnerProc) {
			defer close(stderrDone)
			drainStderrEvents(rp.Stderr, func(ev RunnerEvent) {
				switch ev.Event {
				case "fps":
					s.fpsMilli.Store(uint64(ev.Float("value") * 1000))
				case "error":
					s.log.event("event", "runner_error", "msg", ev.String("msg"))
				default:
					s.log.event("event", "runner_"+ev.Event)
				}
			}, func(line string) {
				s.log.event("event", "runner_stderr", "line", truncate(line, 120))
			}, func(line string, err error) {
				s.log.event("event", "runner_bad_stderr", "line", truncate(line, 120), "err", err.Error())
			})
		}(r)

		exitCh := make(chan error, 1)
		go func(rp *RunnerProc) { exitCh <- rp.Cmd.Wait() }(r)

		chunker := NewTSChunker()
		stdoutErr := make(chan error, 1)
		go func(rp *RunnerProc) {
			buf := make([]byte, 32*1024)
			for {
				n, err := rp.Stdout.Read(buf)
				if n > 0 {
					gotBytes.Store(true)
					lastByte.Store(time.Now().UnixNano())
					appBytes.Add(uint64(n))
					chunks, dropped := chunker.Feed(buf[:n])
					if dropped > 0 {
						queue.dropped.Add(uint64(dropped))
					}
					for _, ch := range chunks {
						queue.Push(ch)
					}
				}
				if err != nil {
					stdoutErr <- err
					return
				}
			}
		}(r)

		stall := time.NewTicker(500 * time.Millisecond)
		restartReason := ""
	loop:
		for {
			select {
			case <-ctx.Done():
				stall.Stop()
				r.SignalStop()
				<-exitCh
				s.setRunner(nil)
				<-stderrDone
				return nil
			case err := <-exitCh:
				stall.Stop()
				restartReason = fmt.Sprintf("runner_exit:%v", err)
				break loop
			case <-stdoutErr:
				stall.Stop()
				restartReason = "stdout_closed"
				r.SignalStop()
				<-exitCh
				break loop
			case <-stall.C:
				idle := time.Since(time.Unix(0, lastByte.Load()))
				limit := s.cfg.StartupTimeout
				reason := "startup_timeout"
				if gotBytes.Load() {
					limit = s.cfg.StallTimeout
					reason = "stall"
				}
				if idle > limit {
					stall.Stop()
					restartReason = reason
					r.SignalStop()
					<-exitCh
					break loop
				}
				if s.deviceExists != nil && !s.deviceExists(cam) {
					stall.Stop()
					restartReason = "camera_gone"
					r.SignalStop()
					<-exitCh
					break loop
				}
				if stableAt.IsZero() {
					stableAt = time.Now()
				} else if time.Since(stableAt) >= backoffReset {
					attempt = 0
				}
			}
		}
		<-stderrDone
		s.setRunner(nil)
		s.restarts.Add(1)
		s.log.event("event", "runner_restart", "reason", restartReason)
		s.setState(StateBackoff)
		if !sleepCtx(ctx, backoffDelay(attempt, randUnit())) {
			return nil
		}
		attempt++
	}
}

// abrLoop moves the encoder target with the state of the link (abr.go). The
// runner takes a new target without a restart; one that starts later starts at
// the current target.
func (s *Supervisor) abrLoop(ctx context.Context, srtClient srtDialer, tick time.Duration) {
	ctl := newABRController(s.cfg.MinBitrateBPS, s.cfg.BitrateBPS, s.cfg.Latency)
	t := time.NewTicker(tick)
	defer t.Stop()
	everConnected := false
	for {
		select {
		case <-ctx.Done():
			return
		case now := <-t.C:
			sample := srtClient.LiveStats()
			if !everConnected {
				// Not having connected yet says nothing about the link.
				if !sample.Connected {
					continue
				}
				everConnected = true
			}
			before := ctl.Target()
			target, v := ctl.Step(sample, now)
			if target == before {
				continue
			}
			s.bitrate.Store(int64(target))
			if r := s.getRunner(); r != nil {
				_ = r.SetBitrate(target)
			}
			s.log.event("event", "bitrate_change",
				"from", strconv.Itoa(before), "to", strconv.Itoa(target), "reason", v.Reason,
				"srt_rtt_ms", fmt.Sprintf("%.2f", v.RTTms), "rtt_base_ms", fmt.Sprintf("%.2f", v.BaseMS),
				"send_buf_ms", strconv.FormatUint(v.BufMS, 10), "loss_pct", fmt.Sprintf("%.1f", v.LossPct))
		}
	}
}

// statusLoop emits one status line every StatusInterval using only cached SRT stats
// (SnapshotStats never blocks on network I/O). Wall-clock scheduling avoids catch-up doubles.
func (s *Supervisor) statusLoop(ctx context.Context, srtClient srtDialer, queue *DropOldestQueue, appBytes *atomic.Uint64) {
	interval := s.cfg.StatusInterval
	if interval <= 0 {
		interval = 10 * time.Second
	}
	next := time.Now().Add(interval)
	timer := time.NewTimer(time.Until(next))
	defer timer.Stop()

	for {
		select {
		case <-ctx.Done():
			return
		case <-timer.C:
			s.emitStatus(srtClient, queue, appBytes, interval)
			now := time.Now()
			next = next.Add(interval)
			if !next.After(now) {
				next = now.Add(interval)
			}
			timer.Reset(time.Until(next))
		}
	}
}

func (s *Supervisor) emitStatus(srtClient srtDialer, queue *DropOldestQueue, appBytes *atomic.Uint64, interval time.Duration) {
	cam, _ := s.camera.Load().(string)
	rtt, retrans, loss, byteBuf, sendRate, sok := srtClient.SnapshotStats()
	dropped := queue.SwapDropped()
	sent := appBytes.Swap(0)
	_ = srtClient.SwapBytesSent()
	secs := interval.Seconds()
	if secs < 1 {
		secs = 1
	}
	pid := 0
	if r := s.getRunner(); r != nil {
		pid = r.PID()
	}
	authMode := AuthModeNone
	var tokenErrs uint64
	if s.tokens != nil {
		authMode = s.tokens.Mode()
		tokenErrs = s.tokens.SwapErrors()
	}
	s.log.event(
		"event", "status",
		"service", "video",
		"state", string(s.State()),
		"runner_pid", strconv.Itoa(pid),
		"restarts", strconv.FormatUint(s.restarts.Load(), 10),
		"camera", cam,
		"fps", fmt.Sprintf("%.2f", float64(s.fpsMilli.Load())/1000),
		"app_Bps", strconv.FormatUint(uint64(float64(sent)/secs), 10),
		"dropped_bytes", strconv.FormatUint(dropped, 10),
		"srt_connected", strconv.FormatBool(srtClient.Connected()),
		"srt_rtt_ms", fmt.Sprintf("%.2f", rtt),
		"srt_interval_retrans", strconv.FormatUint(retrans, 10),
		"srt_interval_loss", strconv.FormatUint(loss, 10),
		"srt_send_buf", strconv.FormatUint(byteBuf, 10),
		"srt_interval_mbps", fmt.Sprintf("%.3f", sendRate),
		"srt_reconnects", strconv.FormatUint(srtClient.Reconnects(), 10),
		"stats_ok", strconv.FormatBool(sok),
		"auth", authMode,
		"token_errors", strconv.FormatUint(tokenErrs, 10),
		"bitrate_bps", strconv.FormatInt(s.bitrate.Load(), 10),
		"adaptive", strconv.FormatBool(s.cfg.Adaptive),
	)
}

func (s *Supervisor) stopCurrent() {
	r := s.getRunner()
	if r == nil {
		return
	}
	r.SignalStop()
	s.setRunner(nil)
}

func truncate(s string, n int) string {
	if len(s) <= n {
		return s
	}
	return s[:n] + "…"
}
