package agent

import (
	"crypto/tls"
	"crypto/x509"
	"fmt"
	"io"
	"os"
	"os/signal"
	"syscall"
)

// Run loads path and runs until SIGINT or SIGTERM.
// An unusable initial file does not connect.
func Run(path string, stderr io.Writer) int {
	f, err := Load(path)
	if err != nil {
		fmt.Fprintln(stderr, err)
		return 1
	}
	tlsCfg, err := LoadTLS(f)
	if err != nil {
		fmt.Fprintln(stderr, err)
		return 1
	}
	a := New(*f, tlsCfg)
	if err := a.Start(); err != nil {
		fmt.Fprintln(stderr, err)
		return 1
	}
	defer a.Close()

	stop := make(chan os.Signal, 1)
	signal.Notify(stop, syscall.SIGINT, syscall.SIGTERM)
	<-stop
	return 0
}

// LoadTLS builds the outbound mTLS config from a validated file.
func LoadTLS(f *File) (*tls.Config, error) {
	cert, err := tls.LoadX509KeyPair(f.CertFile, f.KeyFile)
	if err != nil {
		return nil, err
	}
	pem, err := os.ReadFile(f.CAFile)
	if err != nil {
		return nil, err
	}
	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM(pem) {
		return nil, ErrInvalidConfig
	}
	return &tls.Config{
		MinVersion:   tls.VersionTLS12,
		Certificates: []tls.Certificate{cert},
		RootCAs:      pool,
		ServerName:   f.ServerName,
	}, nil
}
