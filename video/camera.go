package video

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
)

var (
	reDriver   = regexp.MustCompile(`(?m)Driver name\s*:\s*(\S+)`)
	reCapture  = regexp.MustCompile(`(?i)(Type:\s*Video Capture|\bVideo Capture\b)`)
	rePixFmt   = regexp.MustCompile(`Pixel Format`)
	reH264     = regexp.MustCompile(`(?i)\bH264\b|H\.264|'H264'`)
	reMJPEG    = regexp.MustCompile(`(?i)\bMJPG\b|MJPEG|'MJPG'`)
	reYUYV     = regexp.MustCompile(`(?i)\bYUYV\b|YUY2|'YUYV'`)
	reVideoDev = regexp.MustCompile(`^video(\d+)$`)
)

// CameraCandidate is a uvcvideo node with a Video Capture format.
type CameraCandidate struct {
	Device string
	Card   string
	H264   bool
	MJPEG  bool
	YUYV   bool
}

// ParseV4L2Dump selects USB capture cameras from per-node v4l2-ctl dumps keyed by basename (video0).
func ParseV4L2Dump(dumps map[string]string) []CameraCandidate {
	names := make([]string, 0, len(dumps))
	for k := range dumps {
		names = append(names, k)
	}
	sort.Slice(names, func(i, j int) bool {
		ni, nj := videoIndex(names[i]), videoIndex(names[j])
		if ni != nj {
			return ni < nj
		}
		return names[i] < names[j]
	})
	var out []CameraCandidate
	for _, name := range names {
		body := dumps[name]
		driver := ""
		if m := reDriver.FindStringSubmatch(body); len(m) == 2 {
			driver = m[1]
		}
		if driver != "uvcvideo" {
			continue
		}
		if !reCapture.MatchString(body) || !rePixFmt.MatchString(body) {
			continue
		}
		h264 := reH264.MatchString(body)
		mjpeg := reMJPEG.MatchString(body)
		yuyv := reYUYV.MatchString(body)
		if !(h264 || mjpeg || yuyv) {
			continue
		}
		dev := name
		if !strings.HasPrefix(dev, "/dev/") {
			dev = "/dev/" + strings.TrimSuffix(name, ".txt")
		}
		card := ""
		if m := regexp.MustCompile(`(?m)Card type\s*:\s*(.+)`).FindStringSubmatch(body); len(m) == 2 {
			card = strings.TrimSpace(m[1])
		}
		out = append(out, CameraCandidate{
			Device: dev,
			Card:   card,
			H264:   h264,
			MJPEG:  mjpeg,
			YUYV:   yuyv,
		})
	}
	return out
}

func videoIndex(name string) int {
	base := strings.TrimSuffix(filepath.Base(name), ".txt")
	m := reVideoDev.FindStringSubmatch(base)
	if len(m) != 2 {
		return 1 << 30
	}
	n, _ := strconv.Atoi(m[1])
	return n
}

// FindCameraAuto runs v4l2-ctl against /dev/video* and returns the first uvcvideo capture node.
func FindCameraAuto() (string, error) {
	dumps := map[string]string{}
	matches, _ := filepath.Glob("/dev/video*")
	sort.Strings(matches)
	for _, dev := range matches {
		out, err := exec.Command("v4l2-ctl", "-d", dev, "--all").CombinedOutput()
		if err != nil {
			// Try formats listing if --all fails.
			out2, err2 := exec.Command("v4l2-ctl", "-d", dev, "--list-formats-ext").CombinedOutput()
			info, _ := exec.Command("v4l2-ctl", "-d", dev, "-D").CombinedOutput()
			out = append(info, out2...)
			if err2 != nil && len(out) == 0 {
				continue
			}
		}
		dumps[filepath.Base(dev)] = string(out)
	}
	cands := ParseV4L2Dump(dumps)
	if len(cands) == 0 {
		return "", fmt.Errorf("no uvcvideo Video Capture device found")
	}
	return cands[0].Device, nil
}

// DeviceExists reports whether path exists.
func DeviceExists(path string) bool {
	_, err := os.Stat(path)
	return err == nil
}

// ResolveCamera returns an explicit device or auto-detects.
func ResolveCamera(device string) (string, error) {
	if device == "" || device == "auto" {
		return FindCameraAuto()
	}
	if !DeviceExists(device) {
		return "", fmt.Errorf("camera device %s not found", device)
	}
	return device, nil
}
