//go:build darwin || linux

package agent

import (
	"fmt"
	"io"
	"os"
	"syscall"
	"unsafe"
)

func openSerialDevice(device string, baud int) (io.ReadWriteCloser, error) {
	f, err := os.OpenFile(device, os.O_RDWR|syscall.O_NOCTTY, 0)
	if err != nil {
		return nil, err
	}
	if err := configureTTY(int(f.Fd()), baud); err != nil {
		_ = f.Close()
		return nil, err
	}
	return f, nil
}

func baudUnsupported(baud int) error {
	return fmt.Errorf("%w: unsupported baud %d", ErrInvalidConfig, baud)
}

func ioctlTermios(fd int, req uintptr, t *syscall.Termios) error {
	if _, _, errno := syscall.Syscall(syscall.SYS_IOCTL, uintptr(fd), req, uintptr(unsafe.Pointer(t))); errno != 0 {
		return errno
	}
	return nil
}
