package video

import (
	"encoding/json"
	"fmt"
	"strings"
)

// RunnerEvent is one stderr JSON line from the pipeline runner.
type RunnerEvent struct {
	Event string
	Raw   map[string]any
}

// ParseRunnerEvent parses one stderr line. Invalid JSON returns an error but is never fatal to the supervisor.
func ParseRunnerEvent(line string) (RunnerEvent, error) {
	line = strings.TrimSpace(line)
	if line == "" {
		return RunnerEvent{}, fmt.Errorf("empty")
	}
	var m map[string]any
	if err := json.Unmarshal([]byte(line), &m); err != nil {
		return RunnerEvent{}, err
	}
	ev, _ := m["event"].(string)
	if ev == "" {
		return RunnerEvent{}, fmt.Errorf("missing event")
	}
	return RunnerEvent{Event: ev, Raw: m}, nil
}

func (e RunnerEvent) Float(key string) float64 {
	v, ok := e.Raw[key]
	if !ok {
		return 0
	}
	switch t := v.(type) {
	case float64:
		return t
	case json.Number:
		f, _ := t.Float64()
		return f
	default:
		return 0
	}
}

func (e RunnerEvent) String(key string) string {
	v, ok := e.Raw[key]
	if !ok {
		return ""
	}
	s, _ := v.(string)
	return s
}
