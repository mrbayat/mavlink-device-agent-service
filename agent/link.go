package agent

import (
	"io"
	"net"
	"sync"
)

const udpDatagramBuf = 280

type udpLink struct {
	conn   *net.UDPConn
	server bool

	mu      sync.Mutex
	peer    *net.UDPAddr
	pending []byte
}

func openLink(cfg LinkConfig, serial func(string, int) (io.ReadWriteCloser, error)) (io.ReadWriteCloser, error) {
	switch cfg.Mode {
	case modeUDP:
		return openUDP(cfg)
	case modeSerial:
		return serial(cfg.Device, cfg.Baud)
	default:
		return nil, ErrInvalidConfig
	}
}

func openUDP(cfg LinkConfig) (io.ReadWriteCloser, error) {
	addr, err := net.ResolveUDPAddr("udp", cfg.Address)
	if err != nil {
		return nil, err
	}
	if cfg.UDPMode == udpServer {
		conn, err := net.ListenUDP("udp", addr)
		if err != nil {
			return nil, err
		}
		return &udpLink{conn: conn, server: true}, nil
	}
	conn, err := net.DialUDP("udp", nil, addr)
	if err != nil {
		return nil, err
	}
	return &udpLink{conn: conn}, nil
}

func (u *udpLink) LocalAddr() net.Addr {
	return u.conn.LocalAddr()
}

func (u *udpLink) Read(p []byte) (int, error) {
	if n, ok := u.takePending(p); ok {
		return n, nil
	}
	buf := make([]byte, udpDatagramBuf)
	n, addr, err := u.conn.ReadFromUDP(buf)
	if err != nil {
		return 0, err
	}
	u.mu.Lock()
	if addr != nil {
		u.peer = addr
	}
	copied := copy(p, buf[:n])
	if copied < n {
		u.pending = append(u.pending[:0], buf[copied:n]...)
	}
	u.mu.Unlock()
	return copied, nil
}

func (u *udpLink) takePending(p []byte) (int, bool) {
	u.mu.Lock()
	defer u.mu.Unlock()
	if len(u.pending) == 0 {
		return 0, false
	}
	n := copy(p, u.pending)
	u.pending = u.pending[n:]
	return n, true
}

func (u *udpLink) Write(p []byte) (int, error) {
	if !u.server {
		return u.conn.Write(p)
	}
	u.mu.Lock()
	peer := u.peer
	u.mu.Unlock()
	if peer == nil {
		return len(p), nil
	}
	return u.conn.WriteToUDP(p, peer)
}

func (u *udpLink) Close() error {
	return u.conn.Close()
}
