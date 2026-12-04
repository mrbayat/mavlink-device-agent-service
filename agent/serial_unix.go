//go:build darwin || linux

package agent

import (
	"errors"
	"fmt"
	"io"
	"os"
	"syscall"
	"time"
	"unsafe"
)

const (
	serialIdlePoll  = 20 * time.Millisecond
	serialProbeTick = time.Second
)

var errSerialGone = errors.New("agent: serial device gone")

type serialPort struct {
	f    *os.File
	path string
	node os.FileInfo
}

func openSerialDevice(device string, baud int) (io.ReadWriteCloser, error) {
	f, err := os.OpenFile(device, os.O_RDWR|syscall.O_NOCTTY, 0)
	if err != nil {
		return nil, err
	}
	if err := configureFile(f, baud); err != nil {
		_ = f.Close()
		return nil, err
	}
	node, err := os.Stat(device)
	if err != nil {
		_ = f.Close()
		return nil, err
	}
	return &serialPort{f: f, path: device, node: node}, nil
}

func configureFile(f *os.File, baud int) error {
	rc, err := f.SyscallConn()
	if err != nil {
		return err
	}
	var cfgErr error
	if err := rc.Control(func(fd uintptr) { cfgErr = configureTTY(int(fd), baud) }); err != nil {
		return err
	}
	return cfgErr
}

func (p *serialPort) Read(b []byte) (int, error) {
	var idleSince time.Time
	for {
		n, err := p.f.Read(b)
		if n > 0 || !errors.Is(err, io.EOF) {
			return n, err
		}
		now := time.Now()
		if idleSince.IsZero() {
			idleSince = now
		} else if now.Sub(idleSince) >= serialProbeTick {
			if !p.present() {
				return 0, errSerialGone
			}
			idleSince = now
		}
		time.Sleep(serialIdlePoll)
	}
}

func (p *serialPort) present() bool {
	cur, err := os.Stat(p.path)
	return err == nil && os.SameFile(p.node, cur)
}

func (p *serialPort) Write(b []byte) (int, error) { return p.f.Write(b) }

func (p *serialPort) Close() error { return p.f.Close() }

func baudUnsupported(baud int) error {
	return fmt.Errorf("%w: unsupported baud %d", ErrInvalidConfig, baud)
}

func ioctlTermios(fd int, req uintptr, t *syscall.Termios) error {
	if _, _, errno := syscall.Syscall(syscall.SYS_IOCTL, uintptr(fd), req, uintptr(unsafe.Pointer(t))); errno != 0 {
		return errno
	}
	return nil
}
