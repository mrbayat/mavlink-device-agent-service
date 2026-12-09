package video

import (
	"strings"
	"testing"
)

func TestDrainStderrPlainVsBadJSON(t *testing.T) {
	in := strings.NewReader(strings.Join([]string{
		`MESA: error: Opening /dev/dri/renderD128 failed: Permission denied`,
		`MESA: error: Opening /dev/dri/renderD128 failed: Permission denied`,
		`{"event":"started"}`,
		`{"foo":1}`,
		`{"event":`,
	}, "\n") + "\n")

	var plain, bad []string
	var events []string
	drainStderrEvents(in,
		func(ev RunnerEvent) { events = append(events, ev.Event) },
		func(line string) { plain = append(plain, line) },
		func(line string, err error) { bad = append(bad, line) },
	)
	if len(plain) != 1 {
		t.Fatalf("plain rate-limit: %v", plain)
	}
	if len(events) != 1 || events[0] != "started" {
		t.Fatalf("events=%v", events)
	}
	if len(bad) != 2 {
		t.Fatalf("bad=%v", bad)
	}
}
