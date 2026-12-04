//go:build darwin

package agent

import "syscall"

const darwinCRTSCTS = 0x00030000

func configureTTY(fd, baud int) error {
	switch baud {
	case 9600, 19200, 38400, 57600, 115200, 230400, 460800, 921600:
	default:
		return baudUnsupported(baud)
	}
	var t syscall.Termios
	if err := ioctlTermios(fd, syscall.TIOCGETA, &t); err != nil {
		return err
	}
	t.Ispeed = uint64(baud)
	t.Ospeed = uint64(baud)
	t.Iflag &^= syscall.IGNBRK | syscall.BRKINT | syscall.PARMRK | syscall.ISTRIP | syscall.INLCR | syscall.IGNCR | syscall.ICRNL |
		syscall.IXON | syscall.IXOFF | syscall.IXANY | syscall.INPCK
	t.Oflag &^= syscall.OPOST
	t.Lflag &^= syscall.ECHO | syscall.ECHONL | syscall.ICANON | syscall.ISIG | syscall.IEXTEN
	t.Cflag &^= syscall.CSIZE | syscall.PARENB | syscall.CSTOPB | darwinCRTSCTS
	t.Cflag |= syscall.CS8 | syscall.CREAD | syscall.CLOCAL
	t.Cc[syscall.VMIN] = 1
	t.Cc[syscall.VTIME] = 0
	return ioctlTermios(fd, syscall.TIOCSETA, &t)
}
