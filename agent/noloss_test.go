package agent

import (
	"bytes"
	"encoding/binary"
	"io"
	"math/rand"
	"testing"
	"time"

	"mavlink-device-router-service/mtls"
	"mavlink-device-router-service/tunnel"
)

// numberedFrame is a valid MAVLink v1 frame (msgid 0, CRC_EXTRA 50) that
// carries its own number, so a lost, repeated or reordered frame is visible.
func numberedFrame(n uint32, payloadLen int) []byte {
	payload := make([]byte, payloadLen)
	binary.LittleEndian.PutUint32(payload, n)
	buf := []byte{0xfe, byte(payloadLen), byte(n), 1, 1, 0}
	buf = append(buf, payload...)
	crc := crc16MCRF4XX(buf[1:], 50)
	return append(buf, byte(crc), byte(crc>>8))
}

func numberedFrames(count int, rng *rand.Rand) [][]byte {
	frames := make([][]byte, count)
	for i := range frames {
		frames[i] = numberedFrame(uint32(i), 4+rng.Intn(247))
	}
	return frames
}

// writeInPieces writes the stream the way a serial port delivers it: in pieces
// that have nothing to do with frame boundaries.
func writeInPieces(w io.Writer, stream []byte, rng *rand.Rand) error {
	for len(stream) > 0 {
		n := 1 + rng.Intn(700)
		if n > len(stream) {
			n = len(stream)
		}
		if _, err := w.Write(stream[:n]); err != nil {
			return err
		}
		stream = stream[n:]
	}
	return nil
}

// Once the ground station holds a session, every valid frame the flight
// controller sends must reach it: all of them, once, in order, unchanged. The
// other direction is driven at the same time, as in real use.
func TestNoFrameLostOnceSessionIsOpen(t *testing.T) {
	const count = 4000
	e := setupEnv(t, idRec{"device-a", mtls.RoleDMLink}, idRec{"gcs-a", mtls.RoleGCS})
	r := e.startRouter(t, [][2]string{{"device-a", "gcs-a"}})
	gcs := dialGCS(t, r, e, "gcs-a")

	link, toAgent, fromAgent := newPipes()
	a := startAgent(t, e.agentFile(r.Addr().String()), e.deviceTLS("device-a"), WithLink(link))
	waitRouter(t, r, "device-a")
	sid := openOK(t, gcs, "device-a")
	before := a.Stats()

	down := numberedFrames(count, rand.New(rand.NewSource(1)))
	up := numberedFrames(count, rand.New(rand.NewSource(2)))

	// Flight controller -> agent.
	downErr := make(chan error, 1)
	go func() {
		downErr <- writeInPieces(toAgent, bytes.Join(down, nil), rand.New(rand.NewSource(3)))
	}()
	// Ground station -> router.
	upErr := make(chan error, 1)
	go func() {
		for _, f := range up {
			wire, err := tunnel.Encode(tunnel.Data{Session: sid, Payload: f})
			if err == nil {
				_, err = gcs.conn.Write(wire)
			}
			if err != nil {
				upErr <- err
				return
			}
		}
		upErr <- nil
	}()
	// Agent -> flight controller.
	wantUp := bytes.Join(up, nil)
	gotUp := make([]byte, len(wantUp))
	upRead := make(chan error, 1)
	go func() {
		_, err := io.ReadFull(fromAgent, gotUp)
		upRead <- err
	}()

	for i, want := range down {
		got, ok := gcs.read(t).(tunnel.Data)
		if !ok {
			t.Fatalf("frame %d: not DATA", i)
		}
		if got.Session != sid || !bytes.Equal(got.Payload, want) {
			t.Fatalf("frame %d: session %d, %d bytes, number %d; want %d bytes, number %d",
				i, got.Session, len(got.Payload), frameNumber(got.Payload), len(want), i)
		}
	}
	for name, c := range map[string]chan error{"flight controller write": downErr, "ground station write": upErr, "flight controller read": upRead} {
		select {
		case err := <-c:
			if err != nil {
				t.Fatalf("%s: %v", name, err)
			}
		case <-time.After(10 * time.Second):
			t.Fatalf("%s did not finish", name)
		}
	}
	if !bytes.Equal(gotUp, wantUp) {
		t.Fatal("bytes written to the flight controller differ from what the ground station sent")
	}
	gcs.readNone(t, 40*time.Millisecond)

	after := a.Stats()
	if sent := after.Sent - before.Sent; sent != count {
		t.Fatalf("agent sent %d frames, want %d", sent, count)
	}
	if after.Dropped != before.Dropped {
		t.Fatalf("agent dropped %d frames", after.Dropped-before.Dropped)
	}
	if drops := r.Stats().Drops; drops != 0 {
		t.Fatalf("router dropped %d messages", drops)
	}
}

func frameNumber(frame []byte) int64 {
	if len(frame) < 10 {
		return -1
	}
	return int64(binary.LittleEndian.Uint32(frame[6:10]))
}
