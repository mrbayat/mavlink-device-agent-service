//go:build linux

package agent

import "syscall"

func configureTTY(fd, baud int) error {
	speed, ok := linuxBaud(baud)
	if !ok {
		return baudUnsupported(baud)
	}
	var t syscall.Termios
	if err := ioctlTermios(fd, syscall.TCGETS, &t); err != nil {
		return err
	}
	t.Iflag &^= syscall.IGNBRK | syscall.BRKINT | syscall.PARMRK | syscall.ISTRIP | syscall.INLCR | syscall.IGNCR | syscall.ICRNL |
		syscall.IXON | syscall.IXOFF | syscall.IXANY | syscall.INPCK
	t.Oflag &^= syscall.OPOST
	t.Lflag &^= syscall.ECHO | syscall.ECHONL | syscall.ICANON | syscall.ISIG | syscall.IEXTEN
	t.Cflag &^= syscall.CSIZE | syscall.PARENB | syscall.CSTOPB | linuxCRTSCTS | linuxCBAUD
	t.Cflag |= syscall.CS8 | syscall.CREAD | syscall.CLOCAL | speed
	t.Cc[syscall.VMIN] = 1
	t.Cc[syscall.VTIME] = 0
	return ioctlTermios(fd, syscall.TCSETS, &t)
}

const (
	linuxCBAUD   = 0x0000100f
	linuxCRTSCTS = 0x80000000
)

func linuxBaud(baud int) (uint32, bool) {
	switch baud {
	case 9600:
		return syscall.B9600, true
	case 19200:
		return syscall.B19200, true
	case 38400:
		return syscall.B38400, true
	case 57600:
		return syscall.B57600, true
	case 115200:
		return syscall.B115200, true
	case 230400:
		return syscall.B230400, true
	case 460800:
		return syscall.B460800, true
	case 921600:
		return syscall.B921600, true
	default:
		return 0, false
	}
}
