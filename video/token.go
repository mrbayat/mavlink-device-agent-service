package video

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"strings"
	"sync/atomic"
	"time"
)

const (
	AuthModeToken = "token"
	AuthModeNone  = "none"

	defaultAgentCAFile   = "/etc/mavlink-device-agent/certs/ca.pem"
	defaultAgentCertFile = "/etc/mavlink-device-agent/certs/client.pem"
	defaultAgentKeyFile  = "/etc/mavlink-device-agent/certs/client.key"

	tokenActionPublish = "publish"
)

var (
	ErrTokenDenied      = errors.New("token denied")
	ErrTokenUnavailable = errors.New("token unavailable")
	ErrTokenRequest     = errors.New("token request failed")
)

// AuthConfig is video.auth (mTLS token fetch against video-control).
type AuthConfig struct {
	Mode       string
	TokenURL   string
	ServerName string
	CAFile     string
	CertFile   string
	KeyFile    string
	Timeout    time.Duration
}

// TokenClient fetches opaque publish/read tokens. Certificates are re-read per request.
type TokenClient struct {
	cfg    AuthConfig
	log    *logger
	errors atomic.Uint64
}

func newTokenClient(cfg AuthConfig, log *logger) *TokenClient {
	return &TokenClient{cfg: cfg, log: log}
}

func (c *TokenClient) Mode() string {
	if c == nil {
		return AuthModeNone
	}
	return c.cfg.Mode
}

func (c *TokenClient) SwapErrors() uint64 {
	if c == nil {
		return 0
	}
	return c.errors.Swap(0)
}

func (c *TokenClient) Errors() uint64 {
	if c == nil {
		return 0
	}
	return c.errors.Load()
}

type tokenResponse struct {
	Token     string `json:"token"`
	ExpiresAt string `json:"expires_at"`
}

// Fetch requests one token. Never logs the token value.
func (c *TokenClient) Fetch(ctx context.Context, action, path string) (string, error) {
	if c == nil {
		return "", fmt.Errorf("%w: no client", ErrTokenRequest)
	}
	tlsCfg, err := loadClientTLS(c.cfg.CAFile, c.cfg.CertFile, c.cfg.KeyFile, c.cfg.ServerName)
	if err != nil {
		c.errors.Add(1)
		c.logEvent("token_error", err.Error(), action, path)
		return "", fmt.Errorf("%w: %v", ErrTokenRequest, err)
	}
	body, _ := json.Marshal(map[string]string{"action": action, "path": path})
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.cfg.TokenURL, bytes.NewReader(body))
	if err != nil {
		c.errors.Add(1)
		c.logEvent("token_error", err.Error(), action, path)
		return "", fmt.Errorf("%w: %v", ErrTokenRequest, err)
	}
	req.Header.Set("Content-Type", "application/json")
	client := &http.Client{
		Timeout: c.cfg.Timeout,
		Transport: &http.Transport{
			TLSClientConfig: tlsCfg,
		},
	}
	resp, err := client.Do(req)
	if err != nil {
		c.errors.Add(1)
		c.logEvent("token_error", err.Error(), action, path)
		return "", fmt.Errorf("%w: %v", ErrTokenRequest, err)
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<16))
	switch resp.StatusCode {
	case http.StatusOK:
		var out tokenResponse
		if err := json.Unmarshal(raw, &out); err != nil || out.Token == "" {
			c.errors.Add(1)
			c.logEvent("token_error", "malformed_json", action, path)
			return "", fmt.Errorf("%w: malformed response", ErrTokenRequest)
		}
		c.logEvent("token_ok", "", action, path)
		return out.Token, nil
	case http.StatusForbidden:
		c.errors.Add(1)
		c.logEvent("token_denied", "forbidden", action, path)
		return "", ErrTokenDenied
	case http.StatusServiceUnavailable:
		c.errors.Add(1)
		c.logEvent("token_unavailable", "policy_or_busy", action, path)
		return "", ErrTokenUnavailable
	default:
		c.errors.Add(1)
		c.logEvent("token_error", fmt.Sprintf("status_%d", resp.StatusCode), action, path)
		return "", fmt.Errorf("%w: status %d", ErrTokenRequest, resp.StatusCode)
	}
}

func (c *TokenClient) logEvent(event, errMsg, action, path string) {
	if c == nil || c.log == nil {
		return
	}
	args := []string{"event", event, "action", action, "path", path}
	if errMsg != "" {
		args = append(args, "err", errMsg)
	}
	if event == "token_denied" {
		args = append(args, "hint", "endpoint_not_in_policy_or_wrong_path_or_no_grant")
	}
	c.log.event(args...)
}

func loadClientTLS(caFile, certFile, keyFile, serverName string) (*tls.Config, error) {
	caPEM, err := os.ReadFile(caFile)
	if err != nil {
		return nil, fmt.Errorf("ca_file: %w", err)
	}
	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM(caPEM) {
		return nil, fmt.Errorf("ca_file: no certificates")
	}
	cert, err := tls.LoadX509KeyPair(certFile, keyFile)
	if err != nil {
		return nil, fmt.Errorf("client cert: %w", err)
	}
	return &tls.Config{
		MinVersion:   tls.VersionTLS13,
		RootCAs:      pool,
		Certificates: []tls.Certificate{cert},
		ServerName:   serverName,
	}, nil
}

func defaultServerName(tokenURL string) string {
	u, err := url.Parse(tokenURL)
	if err != nil {
		return ""
	}
	return u.Hostname()
}

// StreamPath extracts dm/<id>/camN from a bare publish streamid.
func StreamPath(streamID string) (string, error) {
	parts := strings.Split(streamID, ":")
	if len(parts) < 2 || parts[0] != "publish" {
		return "", fmt.Errorf("not a publish streamid")
	}
	return parts[1], nil
}

// StreamIDWithToken builds publish:<path>:token:<token> (Phase 6a exact form).
func StreamIDWithToken(bare, token string) (string, error) {
	path, err := StreamPath(bare)
	if err != nil {
		return "", err
	}
	if token == "" {
		return "", fmt.Errorf("empty token")
	}
	return "publish:" + path + ":token:" + token, nil
}

// RedactStreamID returns publish:<path> with any credential suffix removed.
func RedactStreamID(streamID string) string {
	parts := strings.Split(streamID, ":")
	if len(parts) >= 2 && parts[0] == "publish" {
		return "publish:" + parts[1]
	}
	return "publish:?"
}

func resolveAuth(in rawAuth) (AuthConfig, error) {
	cfg := AuthConfig{
		Mode:    AuthModeToken,
		Timeout: 5 * time.Second,
	}
	if m := strings.TrimSpace(in.Mode); m != "" {
		switch m {
		case AuthModeToken, AuthModeNone:
			cfg.Mode = m
		default:
			return AuthConfig{}, fmt.Errorf("%w: auth.mode must be token or none", ErrInvalidConfig)
		}
	}
	cfg.TokenURL = strings.TrimSpace(in.TokenURL)
	cfg.ServerName = strings.TrimSpace(in.ServerName)
	cfg.CAFile = strings.TrimSpace(in.CAFile)
	cfg.CertFile = strings.TrimSpace(in.CertFile)
	cfg.KeyFile = strings.TrimSpace(in.KeyFile)
	if in.Timeout != "" {
		d, err := time.ParseDuration(in.Timeout)
		if err != nil || d < time.Second || d > 30*time.Second {
			return AuthConfig{}, fmt.Errorf("%w: auth.timeout must be 1s–30s", ErrInvalidConfig)
		}
		cfg.Timeout = d
	}
	if cfg.Mode == AuthModeNone {
		return cfg, nil
	}
	if cfg.TokenURL == "" {
		return AuthConfig{}, fmt.Errorf("%w: auth.token_url required in token mode", ErrInvalidConfig)
	}
	u, err := url.Parse(cfg.TokenURL)
	if err != nil || u.Scheme != "https" || u.Host == "" {
		return AuthConfig{}, fmt.Errorf("%w: auth.token_url must be https://host[:port]/path", ErrInvalidConfig)
	}
	if cfg.ServerName == "" {
		cfg.ServerName = defaultServerName(cfg.TokenURL)
	}
	if cfg.CAFile == "" {
		cfg.CAFile = defaultAgentCAFile
	}
	if cfg.CertFile == "" {
		cfg.CertFile = defaultAgentCertFile
	}
	if cfg.KeyFile == "" {
		cfg.KeyFile = defaultAgentKeyFile
	}
	if _, err := os.ReadFile(cfg.CAFile); err != nil {
		return AuthConfig{}, fmt.Errorf("%w: auth.ca_file: %v", ErrInvalidConfig, err)
	}
	if _, err := tls.LoadX509KeyPair(cfg.CertFile, cfg.KeyFile); err != nil {
		return AuthConfig{}, fmt.Errorf("%w: auth client cert: %v", ErrInvalidConfig, err)
	}
	return cfg, nil
}
