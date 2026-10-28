package agent

import (
	"errors"
	"path/filepath"
	"testing"
)

func TestUDPServerZeroAddressRejected(t *testing.T) {
	mustReject(t, `
router: 127.0.0.1:5760
server_name: router.local
ca_file: ca.pem
cert_file: client.pem
key_file: client.key
id: device-a
link:
  mode: udp
  udp_mode: server
  address: 0.0.0.0:14550
`)
}

func TestUDPServerNonLoopbackRejected(t *testing.T) {
	mustReject(t, `
router: 127.0.0.1:5760
server_name: router.local
ca_file: ca.pem
cert_file: client.pem
key_file: client.key
id: device-a
link:
  mode: udp
  udp_mode: server
  address: 192.168.1.10:14550
`)
}

func TestMissingFieldsRejected(t *testing.T) {
	mustReject(t, `
router: 127.0.0.1:5760
server_name: router.local
id: device-a
link:
  mode: udp
  udp_mode: client
  address: 127.0.0.1:14550
`)
}

func TestSerialConfigValid(t *testing.T) {
	f, err := parse([]byte(`
router: 127.0.0.1:5760
server_name: router.local
ca_file: ca.pem
cert_file: client.pem
key_file: client.key
id: device-a
link:
  mode: serial
  device: /dev/ttyAMA0
  baud: 57600
`))
	if err != nil {
		t.Fatal(err)
	}
	if f.Link.Mode != modeSerial || f.Link.Device != "/dev/ttyAMA0" || f.Link.Baud != 57600 {
		t.Fatalf("link = %+v", f.Link)
	}
}

func TestExampleConfigShape(t *testing.T) {
	f, err := Load(filepath.Join("..", "configs", "agent.example.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	if f.Router == "" || f.ID != "device-a" || f.Link.Mode != modeUDP || f.Link.UDPMode != udpClient {
		t.Fatalf("example = %+v", f)
	}
}

func TestPackagingExampleConfigShape(t *testing.T) {
	f, err := Load(filepath.Join("..", "packaging", "agent.yaml.example"))
	if err != nil {
		t.Fatal(err)
	}
	if f.Router != "mavlink.router.oracium.ir:8086" || f.ID != "device-a" || f.Link.Mode != modeUDP {
		t.Fatalf("packaging example = %+v", f)
	}
}

func TestBrokenYAML(t *testing.T) {
	mustReject(t, "not: [ yaml")
}

func mustReject(t *testing.T, raw string) {
	t.Helper()
	_, err := parse([]byte(raw))
	if !errors.Is(err, ErrInvalidConfig) {
		t.Fatalf("err = %v", err)
	}
}
