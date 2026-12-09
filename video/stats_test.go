package video

import (
	"testing"
	"time"
)

func TestDeltaUint64NoUnderflow(t *testing.T) {
	if deltaUint64(10, 3) != 7 {
		t.Fatal(deltaUint64(10, 3))
	}
	if deltaUint64(0, 11) != 0 {
		t.Fatal("underflow must clamp to 0")
	}
	if deltaUint64(5, 5) != 0 {
		t.Fatal(deltaUint64(5, 5))
	}
}

func TestStatsTrackerReconnectLowerCounters(t *testing.T) {
	var tr statsTracker
	t0 := time.Unix(100, 0)
	tr.Observe(12, 1000, 50, 20, 1_000_000, t0)
	rtt, retrans, loss, buf, rate, ok := tr.Snapshot()
	if !ok || rtt != 12 || retrans != 0 || loss != 0 || buf != 1000 || rate != 0 {
		t.Fatalf("first snap rtt=%v retrans=%d loss=%d buf=%d rate=%v ok=%v", rtt, retrans, loss, buf, rate, ok)
	}
	tr.Observe(13, 1100, 60, 25, 1_500_000, t0.Add(10*time.Second))
	_, retrans, loss, _, rate, ok = tr.Snapshot()
	if !ok || retrans != 10 || loss != 5 || rate <= 0 {
		t.Fatalf("interval retrans=%d loss=%d rate=%v", retrans, loss, rate)
	}

	// New connection: cumulative counters restart near zero (field bug).
	tr.Reset()
	tr.Observe(20, 200, 1, 0, 1000, t0.Add(20*time.Second))
	_, retrans, loss, _, rate, ok = tr.Snapshot()
	if !ok || retrans != 0 || loss != 0 || rate != 0 {
		t.Fatalf("after reset first snap retrans=%d loss=%d rate=%v (must not underflow)", retrans, loss, rate)
	}
	tr.Observe(21, 250, 3, 1, 5000, t0.Add(30*time.Second))
	_, retrans, loss, _, _, ok = tr.Snapshot()
	if !ok || retrans != 2 || loss != 1 {
		t.Fatalf("second conn interval retrans=%d loss=%d", retrans, loss)
	}
}
