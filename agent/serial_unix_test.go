//go:build darwin || linux

package agent

import (
	"bytes"
	"errors"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func openIdlePort(t *testing.T) (*serialPort, string) {
	t.Helper()
	path := filepath.Join(t.TempDir(), "tty")
	if err := os.WriteFile(path, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	f, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	node, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	p := &serialPort{f: f, path: path, node: node}
	t.Cleanup(func() { _ = p.Close() })
	return p, path
}

func readAsync(p *serialPort) <-chan error {
	done := make(chan error, 1)
	go func() {
		buf := make([]byte, 16)
		n, err := p.Read(buf)
		if err == nil && !bytes.Equal(buf[:n], []byte{0xfe, 0x09}) {
			err = errors.New("unexpected bytes")
		}
		done <- err
	}()
	return done
}

func TestSerialPortWaitsThroughEmptyReads(t *testing.T) {
	p, path := openIdlePort(t)
	done := readAsync(p)

	select {
	case err := <-done:
		t.Fatalf("read returned before data: %v", err)
	case <-time.After(100 * time.Millisecond):
	}

	w, err := os.OpenFile(path, os.O_WRONLY|os.O_APPEND, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer w.Close()
	if _, err := w.Write([]byte{0xfe, 0x09}); err != nil {
		t.Fatal(err)
	}

	select {
	case err := <-done:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("read did not see appended bytes")
	}
}

func TestSerialPortReportsRemovedDevice(t *testing.T) {
	p, path := openIdlePort(t)
	done := readAsync(p)
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}

	select {
	case err := <-done:
		if !errors.Is(err, errSerialGone) {
			t.Fatalf("err = %v, want errSerialGone", err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("removed device not detected")
	}
}
