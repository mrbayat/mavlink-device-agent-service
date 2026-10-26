package agent

import (
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"

	"gopkg.in/yaml.v3"
)

const (
	modeUDP    = "udp"
	modeSerial = "serial"
	udpClient  = "client"
	udpServer  = "server"
)

// ErrInvalidConfig is an agent settings file that cannot be applied.
var ErrInvalidConfig = errors.New("agent: invalid config")

type rawFile struct {
	Router     string  `yaml:"router"`
	ServerName string  `yaml:"server_name"`
	CAFile     string  `yaml:"ca_file"`
	CertFile   string  `yaml:"cert_file"`
	KeyFile    string  `yaml:"key_file"`
	ID         string  `yaml:"id"`
	Link       rawLink `yaml:"link"`
}

type rawLink struct {
	Mode    string `yaml:"mode"`
	UDPMode string `yaml:"udp_mode"`
	Address string `yaml:"address"`
	Device  string `yaml:"device"`
	Baud    int    `yaml:"baud"`
}

// LinkConfig is a validated local MAVLink link.
type LinkConfig struct {
	Mode    string
	UDPMode string
	Address string
	Device  string
	Baud    int
}

// File is a validated agent configuration.
type File struct {
	Path       string
	Router     string
	ServerName string
	CAFile     string
	CertFile   string
	KeyFile    string
	ID         string
	Link       LinkConfig
}

// Load reads and validates an agent YAML file.
func Load(path string) (*File, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	f, err := parse(raw)
	if err != nil {
		return nil, err
	}
	dir := filepath.Dir(path)
	f.Path = path
	f.CAFile = resolve(dir, f.CAFile)
	f.CertFile = resolve(dir, f.CertFile)
	f.KeyFile = resolve(dir, f.KeyFile)
	return f, nil
}

func parse(raw []byte) (*File, error) {
	var doc rawFile
	if err := yaml.Unmarshal(raw, &doc); err != nil {
		return nil, fmt.Errorf("%w: %v", ErrInvalidConfig, err)
	}
	if doc.Router == "" || doc.ServerName == "" || doc.CAFile == "" || doc.CertFile == "" || doc.KeyFile == "" || doc.ID == "" {
		return nil, ErrInvalidConfig
	}
	if _, _, err := net.SplitHostPort(doc.Router); err != nil {
		return nil, ErrInvalidConfig
	}
	link, err := parseLink(doc.Link)
	if err != nil {
		return nil, err
	}
	return &File{
		Router:     doc.Router,
		ServerName: doc.ServerName,
		CAFile:     doc.CAFile,
		CertFile:   doc.CertFile,
		KeyFile:    doc.KeyFile,
		ID:         doc.ID,
		Link:       link,
	}, nil
}

func parseLink(in rawLink) (LinkConfig, error) {
	switch in.Mode {
	case modeUDP:
		return parseUDP(in)
	case modeSerial:
		return parseSerial(in)
	default:
		return LinkConfig{}, ErrInvalidConfig
	}
}

func parseUDP(in rawLink) (LinkConfig, error) {
	if in.Address == "" {
		return LinkConfig{}, ErrInvalidConfig
	}
	host, _, err := net.SplitHostPort(in.Address)
	if err != nil {
		return LinkConfig{}, ErrInvalidConfig
	}
	if in.UDPMode != udpClient && in.UDPMode != udpServer {
		return LinkConfig{}, ErrInvalidConfig
	}
	if in.UDPMode == udpServer && !loopbackHost(host) {
		return LinkConfig{}, ErrInvalidConfig
	}
	return LinkConfig{Mode: modeUDP, UDPMode: in.UDPMode, Address: in.Address}, nil
}

func parseSerial(in rawLink) (LinkConfig, error) {
	if in.Device == "" || in.Baud <= 0 {
		return LinkConfig{}, ErrInvalidConfig
	}
	return LinkConfig{Mode: modeSerial, Device: in.Device, Baud: in.Baud}, nil
}

func loopbackHost(host string) bool {
	return host == "127.0.0.1" || host == "localhost" || host == "::1"
}

func resolve(dir, p string) string {
	if p == "" || filepath.IsAbs(p) {
		return p
	}
	return filepath.Join(dir, p)
}
