package video

import (
	"testing"
	"time"
)

const (
	abrTestMin = 300_000
	abrTestMax = 2_000_000
)

// abrRig feeds a controller one reading a second.
type abrRig struct {
	t    *testing.T
	c    *abrController
	now  time.Time
	sent uint64
	loss uint64
	log  []string
}

func newABRRig(t *testing.T) *abrRig {
	return &abrRig{t: t, c: newABRController(abrTestMin, abrTestMax, 400*time.Millisecond), now: time.Unix(1_700_000_000, 0)}
}

// run feeds n seconds of a link with this round-trip time, send buffer and loss share.
func (r *abrRig) run(n int, rttMS float64, bufMS uint64, lossPct float64) {
	for i := 0; i < n; i++ {
		r.sent += 200
		r.loss += uint64(lossPct * 2)
		before := r.c.Target()
		after, v := r.c.Step(abrSample{Connected: true, OK: true, RTTms: rttMS, BufMS: bufMS, PktSent: r.sent, PktLoss: r.loss}, r.now)
		if (after != before) != (v.Reason != "") {
			r.t.Fatalf("target %d -> %d with reason %q", before, after, v.Reason)
		}
		if v.Reason != "" {
			r.log = append(r.log, v.Reason)
		}
		if after < abrTestMin || after > abrTestMax {
			r.t.Fatalf("target %d outside %d..%d", after, abrTestMin, abrTestMax)
		}
		r.now = r.now.Add(time.Second)
	}
}

func (r *abrRig) disconnected(n int) {
	for i := 0; i < n; i++ {
		r.c.Step(abrSample{}, r.now)
		r.now = r.now.Add(time.Second)
	}
	r.sent, r.loss = 0, 0
}

func TestABRHealthyLinkStaysAtFullBitrate(t *testing.T) {
	r := newABRRig(t)
	// The lab link as measured: 19 to 41 ms, a few lost packets now and then.
	for i := 0; i < 300; i++ {
		r.run(1, 19+float64(i%23), uint64(40+i%30), float64(i%2))
	}
	if r.c.Target() != abrTestMax || len(r.log) != 0 {
		t.Fatalf("target %d, changes %v", r.c.Target(), r.log)
	}
}

// A radio link that loses a few percent at random is not congested.
func TestABRRandomLossBelowThresholdIsIgnored(t *testing.T) {
	r := newABRRig(t)
	r.run(120, 150, 180, 4)
	if r.c.Target() != abrTestMax {
		t.Fatalf("target %d after 4%% random loss on a 150 ms path", r.c.Target())
	}
}

func TestABRRisingRTTLowersBitrateThenHolds(t *testing.T) {
	r := newABRRig(t)
	r.run(10, 30, 50, 0)
	r.run(abrMildReadings-1, 120, 50, 0) // above 30 + max(60, 15)
	if got := r.c.Target(); got != abrTestMax {
		t.Fatalf("cut before the sign had lasted: %d", got)
	}
	r.run(1, 120, 50, 0)
	if got := r.c.Target(); got != 1_600_000 {
		t.Fatalf("after %d mild readings: %d, want 1600000", abrMildReadings, got)
	}
	// The encoder has not followed yet: no second cut inside the hold time.
	r.run(2, 120, 50, 0)
	if got := r.c.Target(); got != 1_600_000 {
		t.Fatalf("cut again inside the hold time: %d", got)
	}
	r.run(1, 120, 50, 0)
	if got := r.c.Target(); got != 1_280_000 {
		t.Fatalf("after the hold time: %d, want 1280000", got)
	}
}

func TestABRSevereSignsCutHarder(t *testing.T) {
	for name, feed := range map[string]func(*abrRig){
		"rtt":    func(r *abrRig) { r.run(abrSevereReadings, 400, 50, 0) }, // above 30 + max(250, 60)
		"buffer": func(r *abrRig) { r.run(abrSevereReadings, 30, 700, 0) }, // above 1.5 x 400 ms
		"loss":   func(r *abrRig) { r.run(abrSevereReadings, 30, 50, 20) }, // above 15 %
		"gone":   func(r *abrRig) { r.disconnected(1) },                    // connection lost
	} {
		r := newABRRig(t)
		r.run(10, 30, 50, 0)
		feed(r)
		if got := r.c.Target(); got != 1_200_000 {
			t.Fatalf("%s: %d, want 1200000", name, got)
		}
	}
}

func TestABRStopsAtTheFloorAndClimbsBack(t *testing.T) {
	r := newABRRig(t)
	r.run(10, 30, 50, 0)
	r.run(60, 900, 900, 30)
	if got := r.c.Target(); got != abrTestMin {
		t.Fatalf("after a minute of a collapsed link: %d, want the floor %d", got, abrTestMin)
	}
	// Link is fine again: nothing for 5 s, then a twentieth of the top every 5 s.
	r.run(4, 30, 50, 0)
	if got := r.c.Target(); got != abrTestMin {
		t.Fatalf("raised after only 4 healthy seconds: %d", got)
	}
	r.run(2, 30, 50, 0)
	if got := r.c.Target(); got != abrTestMin+abrTestMax/abrRaiseParts {
		t.Fatalf("first raise: %d", got)
	}
	r.run(120, 30, 50, 0)
	if got := r.c.Target(); got != abrTestMax {
		t.Fatalf("two minutes later: %d, want %d", got, abrTestMax)
	}
}

// The lab Wi-Fi as measured on 2026-12-15: every 20 s or so the round-trip time
// jumps from about 20 ms to several hundred for a second or two and is back.
// The link carries the full bitrate without loss; the stalls are not congestion.
func TestABRShortStallsDoNotLowerBitrate(t *testing.T) {
	r := newABRRig(t)
	r.run(10, 20, 50, 0)
	for i := 0; i < 30; i++ {
		r.run(1, 460, 494, 0)
		if i%2 == 0 {
			r.run(1, 185, 153, 0)
		}
		r.run(18, 22, 40, 0)
	}
	if r.c.Target() != abrTestMax || len(r.log) != 0 {
		t.Fatalf("target %d, changes %v", r.c.Target(), r.log)
	}
}

// A link that is too small shows the sign in every reading, and is cut within
// seconds: after two readings when the sign is strong, three when it is not.
func TestABRSustainedCongestionIsCutWithinSeconds(t *testing.T) {
	r := newABRRig(t)
	r.run(10, 20, 50, 0)
	r.run(abrSevereReadings, 900, 900, 0)
	if got := r.c.Target(); got != 1_200_000 {
		t.Fatalf("after %d s of a collapsed link: %d", abrSevereReadings, got)
	}
	r = newABRRig(t)
	r.run(10, 20, 50, 0)
	r.run(1, 120, 50, 0)
	r.run(1, 900, 900, 0) // one strong reading inside a mild stretch
	r.run(1, 120, 50, 0)
	if got := r.c.Target(); got != 1_600_000 {
		t.Fatalf("after 3 s of trouble: %d, want 1600000", got)
	}
}

// One bad second during the climb sends it down again and restarts the wait.
func TestABRTroubleDuringRecoveryRestartsTheWait(t *testing.T) {
	r := newABRRig(t)
	r.run(10, 30, 50, 0)
	r.run(20, 900, 900, 0)
	low := r.c.Target()
	r.run(4, 30, 50, 0)
	r.run(1, 200, 50, 0)
	r.run(4, 30, 50, 0)
	if got := r.c.Target(); got > low {
		t.Fatalf("raised to %d although the link was never healthy for 5 s in a row", got)
	}
}

// A path that really became slower must not hold the bitrate down for ever.
func TestABRBaselineFollowsAChangedPath(t *testing.T) {
	r := newABRRig(t)
	r.run(30, 30, 50, 0)
	r.run(10, 160, 180, 0) // looks like congestion at first
	if r.c.Target() == abrTestMax {
		t.Fatal("a jump from 30 to 160 ms was not treated as congestion")
	}
	r.run(400, 160, 180, 0) // it is simply the new path
	if got := r.c.Target(); got != abrTestMax {
		t.Fatalf("still at %d long after the path settled at 160 ms", got)
	}
}

// The counters start again on a new connection; that must not read as loss.
func TestABRCounterResetIsNotLoss(t *testing.T) {
	r := newABRRig(t)
	r.run(10, 30, 50, 0)
	r.sent, r.loss = 0, 0
	r.run(10, 30, 50, 0)
	if r.c.Target() != abrTestMax {
		t.Fatalf("target %d after the counters restarted", r.c.Target())
	}
}

func TestABRNoStatsNoChange(t *testing.T) {
	c := newABRController(abrTestMin, abrTestMax, 400*time.Millisecond)
	now := time.Unix(1_700_000_000, 0)
	for i := 0; i < 30; i++ {
		if got, v := c.Step(abrSample{Connected: true}, now.Add(time.Duration(i)*time.Second)); got != abrTestMax || v.Reason != "" {
			t.Fatalf("changed without statistics: %d %q", got, v.Reason)
		}
	}
}

func TestABRFloorAboveCeilingMeansFixed(t *testing.T) {
	c := newABRController(500_000, 250_000, 400*time.Millisecond)
	now := time.Unix(1_700_000_000, 0)
	for i := 0; i < 20; i++ {
		if got, _ := c.Step(abrSample{}, now.Add(time.Duration(i)*time.Second)); got != 250_000 {
			t.Fatalf("target %d", got)
		}
	}
}

// wideBand is the lab Wi-Fi as logged on 2026-12-15 around 07:50: mostly 180 to
// 300 ms, now and then a dip to 33-55 ms or a peak up to 860 ms, nothing lost.
func wideBand(i int) float64 {
	x := float64((i*7919+13)%1000) / 1000 // fixed, well mixed sequence
	switch {
	case i%12 == 5:
		return 33 + 22*x
	case i%8 == 3:
		return 320 + 540*x
	default:
		return 180 + 120*x
	}
}

// A link whose delay is high and unsteady, but not because of our video, must
// not be answered by sending the worst picture.
func TestABRUnsteadyDelayThatIsNotOursKeepsTheBitrate(t *testing.T) {
	r := newABRRig(t)
	lowest := abrTestMax
	for i := 0; i < 600; i++ {
		rtt := wideBand(i)
		r.run(1, rtt, uint64(rtt), 0)
		lowest = min(lowest, r.c.Target())
	}
	if r.c.Target() != abrTestMax || lowest < 1_600_000 || len(r.log) > 6 {
		t.Fatalf("ends at %d, lowest %d, %d changes in 10 minutes", r.c.Target(), lowest, len(r.log))
	}
}

// The first seconds of that morning, reading by reading: the service started
// into the unsteady link and went to the floor within 40 s.
func TestABRStartingIntoAnUnsteadyLink(t *testing.T) {
	r := newABRRig(t)
	for _, rtt := range []float64{262, 420, 363, 317, 227, 260, 226, 276, 222, 213, 302, 183, 204, 231, 269} {
		r.run(1, rtt, uint64(rtt), 0)
		r.run(2, 200+rtt/10, 200, 0)
	}
	if got := r.c.Target(); got < 1_600_000 {
		t.Fatalf("target %d after 45 s", got)
	}
}

// On that same unsteady link, delay that our own video causes still shows.
func TestABRCongestionOnTopOfUnsteadyDelayIsStillCut(t *testing.T) {
	r := newABRRig(t)
	for i := 0; i < 120; i++ {
		rtt := wideBand(i)
		r.run(1, rtt, uint64(rtt), 0)
	}
	before := r.c.Target()
	// The queue our video builds: every reading far above the band.
	r.run(4, 1200, 1200, 0)
	if got := r.c.Target(); got >= before {
		t.Fatalf("target %d -> %d after 4 s at 1200 ms", before, got)
	}
}
