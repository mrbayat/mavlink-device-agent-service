package video

import (
	"math"
	"time"
)

// Adaptive bitrate.
//
// The encoder bitrate is fixed unless something lowers it, and a camera that
// keeps sending 2 Mbit/s into an uplink that has dropped to 1 fills every
// buffer on the way: the picture breaks, and the MAVLink connection, which
// shares that uplink, waits behind the video. The controller lowers the
// encoder target when the link shows that it is not keeping up and raises it
// again slowly when it is.
//
// What it looks at, all from the SRT connection to the Video Service:
//   - round-trip time against the lowest seen lately: queues on the path make
//     it grow before anything is lost;
//   - how much video waits unacknowledged in the send buffer;
//   - the share of packets reported lost. The thresholds for loss are high on
//     purpose: radio links lose a few percent at random with capacity to
//     spare, and treating that as congestion would pin the picture at its
//     worst for no gain.
//
// A sign has to last before it counts. A Wi-Fi or radio link stalls for a
// second now and then whatever is sent over it: the round-trip time jumps and
// is back at once. Measured on the lab Wi-Fi, reacting to single readings kept
// a link that carries 2 Mbit/s without loss at about half of that. A link that
// is really too small for the bitrate shows the sign in every reading.
//
// The Video Service and the Router are on the same host, so the SRT round-trip
// time is also a close reading of the path MAVLink takes.
const (
	abrTick = time.Second

	abrMildFactor   = 0.8
	abrSevereFactor = 0.6
	// Consecutive readings (seconds) a sign must last before the bitrate is cut.
	abrMildReadings   = 3
	abrSevereReadings = 2
	// The encoder needs 1 to 3 s to follow a new target; cutting again before
	// the first cut shows would overshoot.
	abrHold = 3 * time.Second
	// Raise by a twentieth of the range's top after this long without a sign of trouble.
	abrHealthyFor = 5 * time.Second
	abrRaiseParts = 20

	abrLossMildPct   = 5.0
	abrLossSeverePct = 15.0
	abrLossMinSent   = 20 // packets in a tick below which a loss share means nothing

	// The lowest round-trip time is taken over the current and the previous
	// window, so it follows a path that really changed within two windows.
	abrBaselineWindow = time.Minute
)

// abrSample is one reading of the SRT connection.
type abrSample struct {
	Connected bool
	OK        bool    // the fields below are valid
	RTTms     float64 // smoothed round-trip time
	BufMS     uint64  // timespan of unacknowledged packets in the send buffer
	PktSent   uint64  // cumulative for this connection
	PktLoss   uint64  // cumulative for this connection
}

type abrController struct {
	min, max  int
	latencyMS float64
	target    int

	baseCur, basePrev float64
	baseSince         time.Time

	haveCounters       bool
	lastSent, lastLoss uint64

	holdUntil    time.Time
	healthySince time.Time

	troubled int // consecutive readings with any sign of trouble
	severe   int // consecutive readings with a strong sign
}

// abrVerdict says why the target moved, for the log.
type abrVerdict struct {
	Reason  string // rtt, buffer, loss, disconnected, recovered; "" = no change
	RTTms   float64
	BaseMS  float64
	BufMS   uint64
	LossPct float64
}

func newABRController(minBPS, maxBPS int, latency time.Duration) *abrController {
	if minBPS > maxBPS {
		minBPS = maxBPS
	}
	return &abrController{
		min:       minBPS,
		max:       maxBPS,
		latencyMS: float64(latency / time.Millisecond),
		target:    maxBPS,
		baseCur:   math.Inf(1),
		basePrev:  math.Inf(1),
	}
}

func (c *abrController) Target() int { return c.target }

// Step takes one reading and returns the target to use from now on.
func (c *abrController) Step(s abrSample, now time.Time) (int, abrVerdict) {
	v := abrVerdict{}
	if !s.Connected {
		c.haveCounters = false
		return c.lower(abrSevereFactor, "disconnected", v, now)
	}
	if !s.OK {
		return c.target, v
	}

	v.RTTms, v.BufMS = s.RTTms, s.BufMS
	v.BaseMS = c.baseline(s.RTTms, now)
	v.LossPct = c.lossPct(s)

	severeRTT := v.BaseMS + math.Max(250, 2*v.BaseMS)
	mildRTT := v.BaseMS + math.Max(60, 0.5*v.BaseMS)
	buf := float64(s.BufMS)
	reason, strong := "", false
	switch {
	case s.RTTms > severeRTT:
		reason, strong = "rtt", true
	case buf > 1.5*c.latencyMS:
		reason, strong = "buffer", true
	case v.LossPct >= abrLossSeverePct:
		reason, strong = "loss", true
	case s.RTTms > mildRTT:
		reason = "rtt"
	case buf > 0.75*c.latencyMS:
		reason = "buffer"
	case v.LossPct >= abrLossMildPct:
		reason = "loss"
	}
	if reason != "" {
		c.healthySince = time.Time{}
		c.troubled++
		if strong {
			c.severe++
		} else {
			c.severe = 0
		}
		switch {
		case c.severe >= abrSevereReadings:
			return c.lower(abrSevereFactor, reason, v, now)
		case c.troubled >= abrMildReadings:
			return c.lower(abrMildFactor, reason, v, now)
		}
		return c.target, v
	}
	c.troubled, c.severe = 0, 0

	if c.healthySince.IsZero() {
		c.healthySince = now
	}
	if c.target < c.max && now.Sub(c.healthySince) >= abrHealthyFor {
		c.target = min(c.max, c.target+c.max/abrRaiseParts)
		c.healthySince = now
		v.Reason = "recovered"
	}
	return c.target, v
}

func (c *abrController) lower(factor float64, reason string, v abrVerdict, now time.Time) (int, abrVerdict) {
	c.healthySince = time.Time{}
	if now.Before(c.holdUntil) || c.target <= c.min {
		return c.target, v
	}
	c.target = max(c.min, int(float64(c.target)*factor))
	c.holdUntil = now.Add(abrHold)
	v.Reason = reason
	return c.target, v
}

// baseline returns the lowest round-trip time of the current and the previous window.
func (c *abrController) baseline(rtt float64, now time.Time) float64 {
	if c.baseSince.IsZero() {
		c.baseSince = now
	}
	if now.Sub(c.baseSince) >= abrBaselineWindow {
		c.basePrev, c.baseCur, c.baseSince = c.baseCur, math.Inf(1), now
	}
	if rtt > 0 && rtt < c.baseCur {
		c.baseCur = rtt
	}
	base := math.Min(c.baseCur, c.basePrev)
	if math.IsInf(base, 1) {
		return rtt
	}
	return base
}

// lossPct is the share of packets reported lost since the previous reading.
func (c *abrController) lossPct(s abrSample) float64 {
	defer func() { c.haveCounters, c.lastSent, c.lastLoss = true, s.PktSent, s.PktLoss }()
	if !c.haveCounters || s.PktSent < c.lastSent || s.PktLoss < c.lastLoss {
		return 0 // first reading of a connection
	}
	sent := s.PktSent - c.lastSent
	if sent < abrLossMinSent {
		return 0
	}
	return 100 * float64(s.PktLoss-c.lastLoss) / float64(sent)
}
