package video

import (
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"

	"gopkg.in/yaml.v3"
)

// ErrInvalidConfig is a video settings file that cannot be applied.
var ErrInvalidConfig = errors.New("video: invalid config")

var streamPathRE = regexp.MustCompile(`^dm/[A-Za-z0-9_-]{1,64}/cam[0-9]{1,2}$`)

type rawFile struct {
	Video rawVideo `yaml:"video"`
}

type rawVideo struct {
	Enabled        *bool      `yaml:"enabled"`
	Camera         rawCamera  `yaml:"camera"`
	Encoder        rawEncoder `yaml:"encoder"`
	SRT            rawSRT     `yaml:"srt"`
	Auth           rawAuth    `yaml:"auth"`
	RuntimeDir     string     `yaml:"runtime_dir"`
	StallTimeout   string     `yaml:"stall_timeout"`
	StartupTimeout string     `yaml:"startup_timeout"`
	StatusInterval string     `yaml:"status_interval"`
	Python         string     `yaml:"python"`
	IDRMethod      string     `yaml:"idr_method"`
}

type rawAuth struct {
	Mode       string `yaml:"mode"`
	TokenURL   string `yaml:"token_url"`
	ServerName string `yaml:"server_name"`
	CAFile     string `yaml:"ca_file"`
	CertFile   string `yaml:"cert_file"`
	KeyFile    string `yaml:"key_file"`
	Timeout    string `yaml:"timeout"`
}

type rawCamera struct {
	Device string `yaml:"device"`
	Width  int    `yaml:"width"`
	Height int    `yaml:"height"`
	FPS    int    `yaml:"fps"`
}

type rawEncoder struct {
	BitrateBPS    int  `yaml:"bitrate_bps"`
	GOP           int  `yaml:"gop"`
	Adaptive      bool `yaml:"adaptive"`
	MinBitrateBPS int  `yaml:"min_bitrate_bps"`
}

type rawSRT struct {
	Address         string `yaml:"address"`
	StreamID        string `yaml:"streamid"`
	LatencyMS       int    `yaml:"latency_ms"`
	PeerIdleTimeout string `yaml:"peer_idle_timeout"`
	Passphrase      string `yaml:"passphrase"`
	QueueMS         int    `yaml:"queue_ms"`
}

// The lowest bitrate the adaptive controller goes to when none is configured.
// 720p at 20 frames a second is still readable at this rate.
const defaultMinBitrateBPS = 300_000

// File is a validated video configuration (separate YAML file).
type File struct {
	Path         string
	Enabled      bool
	CameraDevice string // "auto" or /dev/videoN
	Width        int
	Height       int
	FPS          int
	BitrateBPS   int
	// Adaptive lets the bitrate move between MinBitrateBPS and BitrateBPS with
	// the state of the link (abr.go). Off, the bitrate is fixed at BitrateBPS.
	Adaptive        bool
	MinBitrateBPS   int
	GOP             int
	SRTAddress      string
	StreamID        string
	Latency         time.Duration
	PeerIdleTimeout time.Duration
	Passphrase      string
	QueueMS         int // send-queue depth target; default 500
	RuntimeDir      string
	StallTimeout    time.Duration
	StartupTimeout  time.Duration
	StatusInterval  time.Duration
	Python          string
	IDRMethod       string
	Auth            AuthConfig
}

// Load reads and validates a video YAML file (top-level `video:` key).
func Load(path string) (*File, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	f, err := parse(raw)
	if err != nil {
		return nil, err
	}
	f.Path = path
	return f, nil
}

func parse(raw []byte) (*File, error) {
	var doc rawFile
	if err := yaml.Unmarshal(raw, &doc); err != nil {
		return nil, fmt.Errorf("%w: %v", ErrInvalidConfig, err)
	}
	return validate(doc.Video)
}

func validate(in rawVideo) (*File, error) {
	f := &File{
		Enabled:         true,
		CameraDevice:    "auto",
		Width:           1280,
		Height:          720,
		FPS:             30,
		BitrateBPS:      2500000,
		GOP:             20,
		Latency:         120 * time.Millisecond,
		PeerIdleTimeout: 5 * time.Second,
		QueueMS:         500,
		StallTimeout:    3 * time.Second,
		StartupTimeout:  10 * time.Second,
		StatusInterval:  10 * time.Second,
		Python:          "python3",
		IDRMethod:       "control",
	}
	if in.Enabled != nil {
		f.Enabled = *in.Enabled
	}
	if d := strings.TrimSpace(in.Camera.Device); d != "" {
		f.CameraDevice = d
	}
	if in.Camera.Width > 0 {
		f.Width = in.Camera.Width
	}
	if in.Camera.Height > 0 {
		f.Height = in.Camera.Height
	}
	if in.Camera.FPS > 0 {
		f.FPS = in.Camera.FPS
	}
	if in.Encoder.BitrateBPS > 0 {
		f.BitrateBPS = in.Encoder.BitrateBPS
	}
	if in.Encoder.GOP > 0 {
		f.GOP = in.Encoder.GOP
	}
	if in.Encoder.MinBitrateBPS < 0 {
		return nil, fmt.Errorf("%w: encoder.min_bitrate_bps must not be negative", ErrInvalidConfig)
	}
	f.Adaptive = in.Encoder.Adaptive
	f.MinBitrateBPS = in.Encoder.MinBitrateBPS
	if f.MinBitrateBPS == 0 {
		f.MinBitrateBPS = defaultMinBitrateBPS
	}
	// A floor above the ceiling leaves nothing to adapt: the bitrate is fixed.
	f.MinBitrateBPS = min(f.MinBitrateBPS, f.BitrateBPS)
	f.SRTAddress = strings.TrimSpace(in.SRT.Address)
	f.StreamID = strings.TrimSpace(in.SRT.StreamID)
	f.Passphrase = in.SRT.Passphrase
	if in.SRT.LatencyMS > 0 {
		f.Latency = time.Duration(in.SRT.LatencyMS) * time.Millisecond
	}
	if in.SRT.PeerIdleTimeout != "" {
		d, err := time.ParseDuration(in.SRT.PeerIdleTimeout)
		if err != nil || d < time.Second {
			return nil, fmt.Errorf("%w: srt.peer_idle_timeout must be >= 1s", ErrInvalidConfig)
		}
		f.PeerIdleTimeout = d
	}
	if in.SRT.QueueMS > 0 {
		f.QueueMS = in.SRT.QueueMS
	}
	f.RuntimeDir = strings.TrimSpace(in.RuntimeDir)
	if in.StallTimeout != "" {
		d, err := time.ParseDuration(in.StallTimeout)
		if err != nil || d <= 0 {
			return nil, fmt.Errorf("%w: stall_timeout", ErrInvalidConfig)
		}
		f.StallTimeout = d
	}
	if in.StartupTimeout != "" {
		d, err := time.ParseDuration(in.StartupTimeout)
		if err != nil || d <= 0 {
			return nil, fmt.Errorf("%w: startup_timeout", ErrInvalidConfig)
		}
		f.StartupTimeout = d
	}
	if in.StatusInterval != "" {
		d, err := time.ParseDuration(in.StatusInterval)
		if err != nil || d <= 0 {
			return nil, fmt.Errorf("%w: status_interval", ErrInvalidConfig)
		}
		f.StatusInterval = d
	}
	if p := strings.TrimSpace(in.Python); p != "" {
		f.Python = p
	}
	if m := strings.TrimSpace(in.IDRMethod); m != "" {
		switch m {
		case "control", "event", "auto":
			f.IDRMethod = m
		default:
			return nil, fmt.Errorf("%w: idr_method", ErrInvalidConfig)
		}
	}
	if f.SRTAddress == "" {
		return nil, fmt.Errorf("%w: srt.address required", ErrInvalidConfig)
	}
	if _, _, err := net.SplitHostPort(f.SRTAddress); err != nil {
		return nil, fmt.Errorf("%w: srt.address host:port", ErrInvalidConfig)
	}
	auth, err := resolveAuth(in.Auth)
	if err != nil {
		return nil, err
	}
	f.Auth = auth
	if err := ValidateStreamID(f.StreamID); err != nil {
		return nil, err
	}
	if f.Auth.Mode == AuthModeToken {
		if err := ValidateBareStreamID(f.StreamID); err != nil {
			return nil, err
		}
	}
	if f.BitrateBPS <= 0 || f.GOP <= 0 || f.Width <= 0 || f.Height <= 0 || f.FPS <= 0 {
		return nil, fmt.Errorf("%w: camera/encoder bounds", ErrInvalidConfig)
	}
	if f.CameraDevice != "auto" && !strings.HasPrefix(f.CameraDevice, "/dev/") {
		return nil, fmt.Errorf("%w: camera.device must be auto or /dev/...", ErrInvalidConfig)
	}
	return f, nil
}

// ValidateStreamID checks MediaMTX publish streamid format and path rule.
func ValidateStreamID(streamID string) error {
	if streamID == "" {
		return fmt.Errorf("%w: srt.streamid required", ErrInvalidConfig)
	}
	parts := strings.Split(streamID, ":")
	if len(parts) < 2 || parts[0] != "publish" {
		return fmt.Errorf("%w: streamid must start with publish:", ErrInvalidConfig)
	}
	path := parts[1]
	if !streamPathRE.MatchString(path) {
		return fmt.Errorf("%w: streamid path must match dm/<id>/camN", ErrInvalidConfig)
	}
	return nil
}

// ValidateBareStreamID rejects credentials embedded in the configured streamid.
func ValidateBareStreamID(streamID string) error {
	if err := ValidateStreamID(streamID); err != nil {
		return err
	}
	if strings.Count(streamID, ":") != 1 {
		return fmt.Errorf("%w: streamid must be bare publish:<path> in token mode (no credentials in config)", ErrInvalidConfig)
	}
	return nil
}

// QueueCap returns the send-queue chunk capacity for ≈ QueueMS at BitrateBPS.
// Minimum is 64 chunks. Chunk size is maxWriteSize (1316).
func (f *File) QueueCap() int {
	return QueueCapChunks(f.BitrateBPS, f.QueueMS)
}

// QueueCapChunks computes chunk capacity for a bitrate and queue window.
func QueueCapChunks(bitrateBPS, queueMS int) int {
	if queueMS <= 0 {
		queueMS = 500
	}
	if bitrateBPS <= 0 {
		bitrateBPS = 2500000
	}
	bytes := bitrateBPS * queueMS / 8000 // bits/s → bytes over queueMS
	chunks := bytes / maxWriteSize
	if chunks < 64 {
		chunks = 64
	}
	return chunks
}

// ResolveRuntimeDir picks systemd RUNTIME_DIRECTORY, config, or default.
func (f *File) ResolveRuntimeDir() string {
	if f.RuntimeDir != "" {
		return f.RuntimeDir
	}
	if v := os.Getenv("RUNTIME_DIRECTORY"); v != "" {
		return v
	}
	return "/run/mavlink-device-agent-video"
}

// ExamplePath is unused helper for docs.
func ExamplePath(dir string) string {
	return filepath.Join(dir, "video.yaml")
}
