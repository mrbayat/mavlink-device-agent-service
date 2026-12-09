package video

import (
	"sync"
	"time"
)

// statsTracker computes non-underflowing interval deltas from cumulative counters.
// Reset on every new SRT connection; Snapshot is safe to call from the status goroutine.
type statsTracker struct {
	mu sync.Mutex

	liveOK      bool
	liveRTT     float64
	liveBuf     uint64
	liveRetrans uint64
	liveLoss    uint64
	liveBytes   uint64
	liveAt      time.Time

	haveBase    bool
	baseRetrans uint64
	baseLoss    uint64
	baseBytes   uint64
	baseAt      time.Time
}

func (t *statsTracker) Reset() {
	t.mu.Lock()
	defer t.mu.Unlock()
	t.liveOK = false
	t.liveRTT = 0
	t.liveBuf = 0
	t.liveRetrans = 0
	t.liveLoss = 0
	t.liveBytes = 0
	t.liveAt = time.Time{}
	t.haveBase = false
	t.baseRetrans = 0
	t.baseLoss = 0
	t.baseBytes = 0
	t.baseAt = time.Time{}
}

func (t *statsTracker) Observe(rtt float64, byteBuf, pktRetrans, pktLoss, byteSent uint64, at time.Time) {
	t.mu.Lock()
	defer t.mu.Unlock()
	t.liveOK = true
	t.liveRTT = rtt
	t.liveBuf = byteBuf
	t.liveRetrans = pktRetrans
	t.liveLoss = pktLoss
	t.liveBytes = byteSent
	if at.IsZero() {
		at = time.Now()
	}
	t.liveAt = at
}

func (t *statsTracker) Snapshot() (rtt float64, retrans, loss, byteBuf uint64, sendRate float64, ok bool) {
	t.mu.Lock()
	defer t.mu.Unlock()
	if !t.liveOK {
		return 0, 0, 0, 0, 0, false
	}
	rtt = t.liveRTT
	byteBuf = t.liveBuf
	ok = true
	if !t.haveBase {
		t.haveBase = true
		t.baseRetrans = t.liveRetrans
		t.baseLoss = t.liveLoss
		t.baseBytes = t.liveBytes
		t.baseAt = t.liveAt
		return rtt, 0, 0, byteBuf, 0, true
	}
	retrans = deltaUint64(t.liveRetrans, t.baseRetrans)
	loss = deltaUint64(t.liveLoss, t.baseLoss)
	byteDelta := deltaUint64(t.liveBytes, t.baseBytes)
	elapsed := t.liveAt.Sub(t.baseAt).Seconds()
	if elapsed > 0 {
		sendRate = float64(byteDelta) * 8 / 1024 / 1024 / elapsed
	}
	t.baseRetrans = t.liveRetrans
	t.baseLoss = t.liveLoss
	t.baseBytes = t.liveBytes
	t.baseAt = t.liveAt
	return rtt, retrans, loss, byteBuf, sendRate, true
}

func deltaUint64(cur, prev uint64) uint64 {
	if cur < prev {
		return 0
	}
	return cur - prev
}
