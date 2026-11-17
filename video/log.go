package video

import (
	"fmt"
	"io"
	"strings"
	"sync"
)

type logger struct {
	mu sync.Mutex
	w  io.Writer
}

func newLogger(w io.Writer) *logger {
	return &logger{w: w}
}

func (l *logger) event(kv ...string) {
	if l == nil || l.w == nil || len(kv) == 0 {
		return
	}
	var b strings.Builder
	for i := 0; i+1 < len(kv); i += 2 {
		if i > 0 {
			b.WriteByte(' ')
		}
		b.WriteString(kv[i])
		b.WriteByte('=')
		b.WriteString(kv[i+1])
	}
	b.WriteByte('\n')
	l.mu.Lock()
	_, _ = io.WriteString(l.w, b.String())
	l.mu.Unlock()
}

func (l *logger) eventf(kv ...any) {
	if l == nil || l.w == nil {
		return
	}
	parts := make([]string, 0, len(kv))
	for _, v := range kv {
		parts = append(parts, fmt.Sprint(v))
	}
	l.event(parts...)
}
