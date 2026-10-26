package agent

import "fmt"

// Stats is a concurrent-safe snapshot of agent counters.
type Stats struct {
	Sent       uint64
	Dropped    uint64
	Reconnects uint64
}

// Stats returns sent frames, dropped frames, and reconnects.
func (a *Agent) Stats() Stats {
	return Stats{
		Sent:       a.sent.Load(),
		Dropped:    a.dropped.Load(),
		Reconnects: a.reconnects.Load(),
	}
}

// FormatStatus renders the operator status line.
func FormatStatus(s Stats) string {
	return fmt.Sprintf("event=status service=agent sent=%d dropped=%d reconnects=%d\n", s.Sent, s.Dropped, s.Reconnects)
}

func (a *Agent) addSent()      { a.sent.Add(1) }
func (a *Agent) addDrop()      { a.dropped.Add(1) }
func (a *Agent) addReconnect() { a.reconnects.Add(1) }
