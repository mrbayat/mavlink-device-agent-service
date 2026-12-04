package agent

import (
	"errors"
	"io"
	"strconv"
	"time"

	"mavlink-device-agent-service/mavframe"
)

const (
	linkRetryMax    = 5 * time.Second
	linkSilentAfter = 10 * time.Second
	linkSilentEvery = time.Minute
	silenceTick     = time.Second
)

var errLinkDown = errors.New("agent: local link down")

func (a *Agent) currentLink() io.ReadWriteCloser {
	a.linkMu.Lock()
	defer a.linkMu.Unlock()
	return a.link
}

func (a *Agent) adoptLink(l io.ReadWriteCloser) bool {
	a.linkMu.Lock()
	defer a.linkMu.Unlock()
	if a.stopped() {
		return false
	}
	a.link = l
	return true
}

func (a *Agent) releaseLink(l io.ReadWriteCloser) {
	a.linkMu.Lock()
	if a.link == l {
		a.link = nil
	}
	a.linkMu.Unlock()
	_ = l.Close()
}

func (a *Agent) closeLink() error {
	a.linkMu.Lock()
	l := a.link
	a.link = nil
	a.linkMu.Unlock()
	if l == nil {
		return nil
	}
	return l.Close()
}

func (a *Agent) writeLocal(p []byte) error {
	l := a.currentLink()
	if l == nil {
		return errLinkDown
	}
	_, err := l.Write(p)
	return err
}

func (a *Agent) localLoop() {
	attempt := 0
	for {
		link := a.currentLink()
		if link == nil {
			l, err := openLink(a.cfg.Link, a.serialOpen)
			if err != nil {
				a.log.event("event", "link_open_failed", "mode", a.cfg.Link.Mode, "target", a.linkTarget(), "err", quoteErr(err))
				a.sleepBackoff(linkRetryDelay(attempt))
				attempt++
				if a.stopped() {
					return
				}
				continue
			}
			if !a.adoptLink(l) {
				_ = l.Close()
				return
			}
			a.log.event("event", "link_opened", "mode", a.cfg.Link.Mode, "target", a.linkTarget())
			link = l
		}

		frames, err := a.pump(link)
		if a.stopped() {
			return
		}
		a.log.event("event", "link_error", "mode", a.cfg.Link.Mode, "target", a.linkTarget(), "err", quoteErr(err))
		a.releaseLink(link)
		if !a.ownsLink {
			return
		}
		if frames > 0 {
			attempt = 0
		}
		a.sleepBackoff(linkRetryDelay(attempt))
		attempt++
		if a.stopped() {
			return
		}
	}
}

func (a *Agent) pump(link io.Reader) (int, error) {
	rd := mavframe.NewReader(link, a.extra)
	frames := 0
	for {
		frame, err := rd.ReadFrame()
		if err != nil {
			return frames, err
		}
		frames++
		a.markFrame()
		a.sendOrDrop(frame)
	}
}

func (a *Agent) markFrame() {
	a.lastFrame.Store(time.Now().UnixNano())
}

func (a *Agent) silenceLoop() {
	t := time.NewTicker(silenceTick)
	defer t.Stop()
	var warnedAt time.Time
	for {
		select {
		case <-a.stop:
			return
		case <-t.C:
		}
		idle := time.Since(time.Unix(0, a.lastFrame.Load()))
		if idle < linkSilentAfter {
			warnedAt = time.Time{}
			continue
		}
		if !warnedAt.IsZero() && time.Since(warnedAt) < linkSilentEvery {
			continue
		}
		warnedAt = time.Now()
		a.log.event("event", "link_silent", "mode", a.cfg.Link.Mode, "target", a.linkTarget(),
			"idle_seconds", strconv.Itoa(int(idle/time.Second)))
	}
}

func (a *Agent) linkTarget() string {
	if a.cfg.Link.Mode == modeSerial {
		return a.cfg.Link.Device
	}
	return a.cfg.Link.Address
}

func linkRetryDelay(attempt int) time.Duration {
	return min(backoffBase(attempt), linkRetryMax)
}

func quoteErr(err error) string {
	if err == nil {
		return strconv.Quote("")
	}
	return strconv.Quote(err.Error())
}
