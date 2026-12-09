package video

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"errors"
	"io"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

type testCA struct {
	cert *x509.Certificate
	key  *ecdsa.PrivateKey
	dir  string
}

func newTestCA(t *testing.T) *testCA {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	now := time.Now()
	tmpl := &x509.Certificate{
		SerialNumber:          big.NewInt(1),
		Subject:               pkix.Name{CommonName: "video-test-ca"},
		NotBefore:             now.Add(-time.Minute),
		NotAfter:              now.Add(time.Hour),
		IsCA:                  true,
		BasicConstraintsValid: true,
		KeyUsage:              x509.KeyUsageCertSign | x509.KeyUsageCRLSign,
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	cert, err := x509.ParseCertificate(der)
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	writePEM(t, filepath.Join(dir, "ca.pem"), "CERTIFICATE", der)
	writeKey(t, filepath.Join(dir, "ca.key"), key)
	return &testCA{cert: cert, key: key, dir: dir}
}

func (ca *testCA) issue(t *testing.T, name string, client bool, dns []string) (certPath, keyPath string) {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	serial, _ := rand.Int(rand.Reader, big.NewInt(1<<62))
	tmpl := &x509.Certificate{
		SerialNumber: serial,
		Subject:      pkix.Name{CommonName: name},
		NotBefore:    time.Now().Add(-time.Minute),
		NotAfter:     time.Now().Add(time.Hour),
		KeyUsage:     x509.KeyUsageDigitalSignature,
		DNSNames:     dns,
	}
	if client {
		tmpl.ExtKeyUsage = []x509.ExtKeyUsage{x509.ExtKeyUsageClientAuth}
	} else {
		tmpl.ExtKeyUsage = []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}
		if ip := net.ParseIP(name); ip != nil {
			tmpl.IPAddresses = []net.IP{ip}
			tmpl.DNSNames = nil
		}
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, ca.cert, &key.PublicKey, ca.key)
	if err != nil {
		t.Fatal(err)
	}
	out := filepath.Join(ca.dir, name)
	_ = os.MkdirAll(out, 0o755)
	certPath = filepath.Join(out, "cert.pem")
	keyPath = filepath.Join(out, "key.pem")
	writePEM(t, certPath, "CERTIFICATE", der)
	writeKey(t, keyPath, key)
	return certPath, keyPath
}

func writePEM(t *testing.T, path, typ string, der []byte) {
	t.Helper()
	if err := os.WriteFile(path, pem.EncodeToMemory(&pem.Block{Type: typ, Bytes: der}), 0o644); err != nil {
		t.Fatal(err)
	}
}

func writeKey(t *testing.T, path string, key *ecdsa.PrivateKey) {
	t.Helper()
	der, err := x509.MarshalPKCS8PrivateKey(key)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der}), 0o600); err != nil {
		t.Fatal(err)
	}
}

func startTokenTLSServer(t *testing.T, ca *testCA, handler http.HandlerFunc) (*httptest.Server, AuthConfig) {
	t.Helper()
	srvCert, srvKey := ca.issue(t, "token-server", false, []string{"localhost"})
	cliCert, cliKey := ca.issue(t, "token-client", true, nil)
	cert, err := tls.LoadX509KeyPair(srvCert, srvKey)
	if err != nil {
		t.Fatal(err)
	}
	pool := x509.NewCertPool()
	caPEM, _ := os.ReadFile(filepath.Join(ca.dir, "ca.pem"))
	pool.AppendCertsFromPEM(caPEM)
	ts := httptest.NewUnstartedServer(handler)
	ts.TLS = &tls.Config{
		MinVersion:   tls.VersionTLS13,
		Certificates: []tls.Certificate{cert},
		ClientCAs:    pool,
		ClientAuth:   tls.RequireAndVerifyClientCert,
	}
	ts.StartTLS()
	t.Cleanup(ts.Close)
	cfg := AuthConfig{
		Mode:       AuthModeToken,
		TokenURL:   ts.URL + "/v1/token",
		ServerName: "localhost",
		CAFile:     filepath.Join(ca.dir, "ca.pem"),
		CertFile:   cliCert,
		KeyFile:    cliKey,
		Timeout:    3 * time.Second,
	}
	return ts, cfg
}

func TestTokenClientOutcomes(t *testing.T) {
	ca := newTestCA(t)
	var calls atomic.Int32
	handler := func(w http.ResponseWriter, r *http.Request) {
		n := calls.Add(1)
		if r.TLS == nil || len(r.TLS.PeerCertificates) == 0 {
			http.Error(w, "no client cert", http.StatusForbidden)
			return
		}
		switch n {
		case 1:
			_, _ = w.Write([]byte(`{"token":"tok-one","expires_at":"2026-01-01T00:00:00Z"}`))
		case 2:
			w.WriteHeader(http.StatusForbidden)
			_, _ = w.Write([]byte(`{"error":"denied"}`))
		case 3:
			w.WriteHeader(http.StatusServiceUnavailable)
			_, _ = w.Write([]byte(`{"error":"policy_not_loaded"}`))
		case 4:
			_, _ = w.Write([]byte(`{not-json`))
		default:
			_, _ = w.Write([]byte(`{"token":"tok-later","expires_at":"2026-01-01T00:00:00Z"}`))
		}
	}
	_, cfg := startTokenTLSServer(t, ca, handler)
	var logBuf bytes.Buffer
	client := newTokenClient(cfg, newLogger(&logBuf))
	ctx := context.Background()

	tok, err := client.Fetch(ctx, "publish", "dm/a/cam0")
	if err != nil || tok != "tok-one" {
		t.Fatalf("200: tok=%q err=%v", tok, err)
	}
	if _, err := client.Fetch(ctx, "publish", "dm/a/cam0"); !errors.Is(err, ErrTokenDenied) {
		t.Fatalf("403: %v", err)
	}
	if _, err := client.Fetch(ctx, "publish", "dm/a/cam0"); !errors.Is(err, ErrTokenUnavailable) {
		t.Fatalf("503: %v", err)
	}
	if _, err := client.Fetch(ctx, "publish", "dm/a/cam0"); !errors.Is(err, ErrTokenRequest) {
		t.Fatalf("malformed: %v", err)
	}
	logged := logBuf.String()
	if strings.Contains(logged, "tok-one") || strings.Contains(logged, "tok-later") {
		t.Fatalf("token leaked into logs: %s", logged)
	}
	if !strings.Contains(logged, "event=token_denied") || !strings.Contains(logged, "event=token_unavailable") {
		t.Fatalf("missing events: %s", logged)
	}
}

func TestTokenClientRereadsCertsAndRejectsWrongCA(t *testing.T) {
	ca := newTestCA(t)
	var saw atomic.Int32
	_, cfg := startTokenTLSServer(t, ca, func(w http.ResponseWriter, r *http.Request) {
		saw.Add(1)
		_, _ = w.Write([]byte(`{"token":"abc","expires_at":"2026-01-01T00:00:00Z"}`))
	})
	client := newTokenClient(cfg, newLogger(io.Discard))
	if _, err := client.Fetch(context.Background(), "publish", "dm/a/cam0"); err != nil {
		t.Fatal(err)
	}
	// Swap client cert files between requests (same CA, new leaf).
	newCert, newKey := ca.issue(t, "token-client-2", true, nil)
	if err := os.Rename(newCert, cfg.CertFile); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(newKey, cfg.KeyFile); err != nil {
		t.Fatal(err)
	}
	if _, err := client.Fetch(context.Background(), "publish", "dm/a/cam0"); err != nil {
		t.Fatal(err)
	}
	if saw.Load() != 2 {
		t.Fatalf("calls=%d", saw.Load())
	}

	other := newTestCA(t)
	client.cfg.CAFile = filepath.Join(other.dir, "ca.pem")
	if _, err := client.Fetch(context.Background(), "publish", "dm/a/cam0"); err == nil {
		t.Fatal("wrong CA must fail")
	}
	client.cfg.CAFile = filepath.Join(ca.dir, "ca.pem")
	client.cfg.ServerName = "not-localhost"
	if _, err := client.Fetch(context.Background(), "publish", "dm/a/cam0"); err == nil {
		t.Fatal("wrong server name must fail")
	}
}

func TestTokenClientTimeout(t *testing.T) {
	ca := newTestCA(t)
	_, cfg := startTokenTLSServer(t, ca, func(w http.ResponseWriter, r *http.Request) {
		time.Sleep(2 * time.Second)
		_, _ = w.Write([]byte(`{"token":"slow","expires_at":"2026-01-01T00:00:00Z"}`))
	})
	cfg.Timeout = 200 * time.Millisecond
	client := newTokenClient(cfg, newLogger(io.Discard))
	if _, err := client.Fetch(context.Background(), "publish", "dm/a/cam0"); err == nil {
		t.Fatal("expected timeout")
	}
}

func TestStreamIDHelpers(t *testing.T) {
	got, err := StreamIDWithToken("publish:dm/a/cam0", "SECRET")
	if err != nil || got != "publish:dm/a/cam0:token:SECRET" {
		t.Fatalf("%q %v", got, err)
	}
	if RedactStreamID(got) != "publish:dm/a/cam0" {
		t.Fatal(RedactStreamID(got))
	}
}
