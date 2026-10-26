package agent

import "testing"

func TestFormatStatus(t *testing.T) {
	got := FormatStatus(Stats{Sent: 1, Dropped: 2, Reconnects: 3})
	want := "event=status service=agent sent=1 dropped=2 reconnects=3\n"
	if got != want {
		t.Fatalf("got %q", got)
	}
}
