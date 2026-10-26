package mavframe

import (
	"bytes"
	"encoding/hex"
	"errors"
	"io"
	"testing"
)

// Hardcoded HEARTBEAT fixtures: CRC_EXTRA is 50.
// Payload is a 9-byte HEARTBEAT (custom_mode=0, type=2, autopilot=3,
// base_mode=0x81, system_status=4, mavlink_version=3).
const (
	heartbeatV1Hex = "fe09000101000000000002038104030525"
	heartbeatV2Hex = "fd0900000001010000000000000002038104039fe6"
)

func heartbeatExtra() Table {
	return Table{HeartbeatMsgID: HeartbeatCRCExtra}
}

func mustHex(t *testing.T, s string) []byte {
	t.Helper()
	b, err := hex.DecodeString(s)
	if err != nil {
		t.Fatal(err)
	}
	return b
}

func encodeV1(seq, sysid, compid, msgid byte, payload []byte, extra byte) []byte {
	buf := []byte{stxV1, byte(len(payload)), seq, sysid, compid, msgid}
	buf = append(buf, payload...)
	crc := crc16MCRF4XX(buf[1:], extra)
	return append(buf, byte(crc), byte(crc>>8))
}

func encodeV2(incompat, compat, seq, sysid, compid byte, msgid uint32, payload []byte, extra byte, sig []byte) []byte {
	buf := []byte{
		stxV2, byte(len(payload)), incompat, compat, seq, sysid, compid,
		byte(msgid), byte(msgid >> 8), byte(msgid >> 16),
	}
	buf = append(buf, payload...)
	crc := crc16MCRF4XX(buf[1:], extra)
	buf = append(buf, byte(crc), byte(crc>>8))
	if incompat&incompatSigned != 0 {
		buf = append(buf, sig...)
	}
	return buf
}

type oneByteReader struct {
	r io.Reader
}

func (o *oneByteReader) Read(p []byte) (int, error) {
	if len(p) == 0 {
		return 0, nil
	}
	return o.r.Read(p[:1])
}

func readAll(t *testing.T, r *Reader) [][]byte {
	t.Helper()
	var frames [][]byte
	for {
		f, err := r.ReadFrame()
		if errors.Is(err, io.EOF) {
			return frames
		}
		if err != nil {
			t.Fatalf("ReadFrame: %v", err)
		}
		frames = append(frames, f)
	}
}

func TestCRC16MCRF4XX(t *testing.T) {
	got := uint16(0xffff)
	for _, b := range []byte("123456789") {
		got = crcAccumulate(got, b)
	}
	if got != 0x6f91 {
		t.Fatalf("CRC-16/MCRF4XX(\"123456789\") = 0x%04x, want 0x6f91", got)
	}
}

func TestHeartbeatCRCExtra(t *testing.T) {
	if HeartbeatCRCExtra != 50 {
		t.Fatalf("HeartbeatCRCExtra = %d, want 50", HeartbeatCRCExtra)
	}
	extra, ok := Common().Extra(HeartbeatMsgID)
	if !ok || extra != 50 {
		t.Fatalf("Common HEARTBEAT extra = (%d, %v), want (50, true)", extra, ok)
	}
}

func TestHeartbeatFixture(t *testing.T) {
	v1 := mustHex(t, heartbeatV1Hex)
	v2 := mustHex(t, heartbeatV2Hex)

	got, err := NewReader(bytes.NewReader(v1), heartbeatExtra()).ReadFrame()
	if err != nil {
		t.Fatalf("v1: %v", err)
	}
	if !bytes.Equal(got, v1) {
		t.Fatalf("v1 frame = %x, want %x", got, v1)
	}

	got, err = NewReader(bytes.NewReader(v2), heartbeatExtra()).ReadFrame()
	if err != nil {
		t.Fatalf("v2: %v", err)
	}
	if !bytes.Equal(got, v2) {
		t.Fatalf("v2 frame = %x, want %x", got, v2)
	}
}

func TestTwoFramesInOneBuffer(t *testing.T) {
	v1 := mustHex(t, heartbeatV1Hex)
	v2 := mustHex(t, heartbeatV2Hex)
	buf := append(append([]byte{}, v1...), v2...)

	frames := readAll(t, NewReader(bytes.NewReader(buf), heartbeatExtra()))
	if len(frames) != 2 {
		t.Fatalf("got %d frames, want 2", len(frames))
	}
	if !bytes.Equal(frames[0], v1) || !bytes.Equal(frames[1], v2) {
		t.Fatalf("frames = [%x %x]", frames[0], frames[1])
	}
}

func TestOneByteReads(t *testing.T) {
	v1 := mustHex(t, heartbeatV1Hex)
	r := NewReader(&oneByteReader{r: bytes.NewReader(v1)}, heartbeatExtra())
	got, err := r.ReadFrame()
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got, v1) {
		t.Fatalf("got %x, want %x", got, v1)
	}
	if _, err := r.ReadFrame(); !errors.Is(err, io.EOF) {
		t.Fatalf("second read: %v, want EOF", err)
	}
}

func TestNoiseBeforeStart(t *testing.T) {
	v1 := mustHex(t, heartbeatV1Hex)
	buf := append([]byte{0x00, 0x11, 0x22, 0xaa}, v1...)
	frames := readAll(t, NewReader(bytes.NewReader(buf), heartbeatExtra()))
	if len(frames) != 1 || !bytes.Equal(frames[0], v1) {
		t.Fatalf("got %d frames", len(frames))
	}
}

func TestBadCRC(t *testing.T) {
	v1 := mustHex(t, heartbeatV1Hex)
	bad := append([]byte{}, v1...)
	bad[len(bad)-1] ^= 0xff

	frames := readAll(t, NewReader(bytes.NewReader(bad), heartbeatExtra()))
	if len(frames) != 0 {
		t.Fatalf("delivered %d frames with bad CRC", len(frames))
	}

	v2 := mustHex(t, heartbeatV2Hex)
	buf := append(bad, v2...)
	frames = readAll(t, NewReader(bytes.NewReader(buf), heartbeatExtra()))
	if len(frames) != 1 || !bytes.Equal(frames[0], v2) {
		t.Fatalf("expected the good frame after a bad CRC, got %d", len(frames))
	}
}

func TestMissingCRCExtra(t *testing.T) {
	unknown := encodeV1(0, 1, 1, 1, make([]byte, 3), 0)
	good := mustHex(t, heartbeatV1Hex)
	buf := append(unknown, good...)

	frames := readAll(t, NewReader(bytes.NewReader(buf), heartbeatExtra()))
	if len(frames) != 1 || !bytes.Equal(frames[0], good) {
		t.Fatalf("expected only HEARTBEAT, got %d frames", len(frames))
	}
}

func TestTruncatedFrame(t *testing.T) {
	v1 := mustHex(t, heartbeatV1Hex)
	partial := v1[:len(v1)-3]
	_, err := NewReader(bytes.NewReader(partial), heartbeatExtra()).ReadFrame()
	if !errors.Is(err, io.ErrUnexpectedEOF) {
		t.Fatalf("err = %v, want UnexpectedEOF", err)
	}
}

func TestMAVLink1And2Unsigned(t *testing.T) {
	v1 := encodeV1(7, 1, 1, 0, []byte{1, 2, 3, 4, 5, 6, 7, 8, 9}, HeartbeatCRCExtra)
	v2 := encodeV2(0, 0, 8, 1, 1, 0, []byte{9, 8, 7, 6, 5, 4, 3, 2, 1}, HeartbeatCRCExtra, nil)
	if v1[0] != stxV1 || v2[0] != stxV2 {
		t.Fatal("wrong start bytes")
	}
	buf := append(append([]byte{}, v1...), v2...)
	frames := readAll(t, NewReader(bytes.NewReader(buf), heartbeatExtra()))
	if len(frames) != 2 {
		t.Fatalf("got %d frames", len(frames))
	}
	if !bytes.Equal(frames[0], v1) || !bytes.Equal(frames[1], v2) {
		t.Fatal("decoded frames do not match")
	}
}

func TestMAVLink2Signed(t *testing.T) {
	sig := bytes.Repeat([]byte{0xab}, signatureLen)
	payload := []byte{0, 0, 0, 0, 2, 3, 0x81, 4, 3}
	frame := encodeV2(incompatSigned, 0, 1, 1, 1, 0, payload, HeartbeatCRCExtra, sig)
	if len(frame) != v2MinLen+len(payload)+signatureLen {
		t.Fatalf("len = %d", len(frame))
	}
	got, err := NewReader(bytes.NewReader(frame), heartbeatExtra()).ReadFrame()
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got, frame) {
		t.Fatalf("got %x, want %x", got, frame)
	}
	if !bytes.Equal(got[len(got)-signatureLen:], sig) {
		t.Fatal("signature bytes were not part of the frame")
	}
}

func TestUnknownIncompat(t *testing.T) {
	payload := []byte{0, 0, 0, 0, 2, 3, 0x81, 4, 3}
	bad := encodeV2(0x02, 0, 1, 1, 1, 0, payload, HeartbeatCRCExtra, nil)
	good := mustHex(t, heartbeatV2Hex)
	buf := append(bad, good...)

	frames := readAll(t, NewReader(bytes.NewReader(buf), heartbeatExtra()))
	if len(frames) != 1 || !bytes.Equal(frames[0], good) {
		t.Fatalf("unknown incompat should be skipped, got %d frames", len(frames))
	}
}

func TestStartByteInsidePayload(t *testing.T) {
	payload := []byte{stxV1, stxV2, stxV1, stxV2, stxV1, stxV2, stxV1, stxV2, stxV1}
	frame := encodeV1(3, 1, 1, 0, payload, HeartbeatCRCExtra)
	got, err := NewReader(bytes.NewReader(frame), heartbeatExtra()).ReadFrame()
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got, frame) {
		t.Fatal("start bytes inside payload split a valid frame")
	}
}

func TestEmptyInput(t *testing.T) {
	_, err := NewReader(bytes.NewReader(nil), heartbeatExtra()).ReadFrame()
	if !errors.Is(err, io.EOF) {
		t.Fatalf("err = %v, want EOF", err)
	}
}

func TestUnknownCompatStillDelivered(t *testing.T) {
	payload := []byte{0, 0, 0, 0, 2, 3, 0x81, 4, 3}
	frame := encodeV2(0, 0x80, 1, 1, 1, 0, payload, HeartbeatCRCExtra, nil)
	got, err := NewReader(bytes.NewReader(frame), heartbeatExtra()).ReadFrame()
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got, frame) {
		t.Fatal("unknown compat bits should not block a valid frame")
	}
}
