//go:build !darwin && !linux

package agent

import (
	"fmt"
	"io"
)

func openSerialDevice(_ string, _ int) (io.ReadWriteCloser, error) {
	return nil, fmt.Errorf("agent: serial is not supported on this platform")
}
