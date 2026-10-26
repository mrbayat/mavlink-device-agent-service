package agent

import (
	"io"
	"strings"
	"sync"
)

type logger struct {
	mu sync.Mutex
	w  io.Writer
}

// WithLog sets the event writer. Without it the agent stays silent.
func WithLog(w io.Writer) Option {
	return func(a *Agent) { a.log.w = w }
}

func (l *logger) event(kv ...string) {
	if l == nil || l.w == nil || len(kv) < 2 || len(kv)%2 != 0 {
		return
	}
	var b strings.Builder
	for i := 0; i < len(kv); i += 2 {
		if i > 0 {
			b.WriteByte(' ')
		}
		b.WriteString(kv[i])
		b.WriteByte('=')
		b.WriteString(kv[i+1])
	}
	b.WriteByte('\n')
	l.mu.Lock()
	defer l.mu.Unlock()
	_, _ = io.WriteString(l.w, b.String())
}
