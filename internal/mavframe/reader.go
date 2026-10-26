// Package mavframe extracts complete raw MAVLink v1 and v2 frames from a byte stream.
package mavframe

import "io"

const (
	stxV1          = 0xFE
	stxV2          = 0xFD
	maxFrameSize   = 280
	incompatSigned = 0x01
	signatureLen   = 13

	// Minimum on-wire size: start byte + header + empty payload + CRC-16.
	v1MinLen = 8
	v2MinLen = 12

	lenOff        = 1
	v2IncompatOff = 2
	v1MsgIDOff    = 5
	v2MsgIDOff    = 7
	v1HeaderLen   = 6  // start through msgid
	v2HeaderLen   = 10 // start through 24-bit msgid
)

// Reader extracts complete raw MAVLink frames from an io.Reader.
// It does not open sockets or write frames to disk.
type Reader struct {
	src    io.Reader
	extra  CRCExtra
	buf    []byte
	srcErr error
}

// NewReader returns a frame reader over r using the given CRC_EXTRA table.
func NewReader(r io.Reader, extra CRCExtra) *Reader {
	return &Reader{src: r, extra: extra}
}

// ReadFrame returns the next raw frame, from start byte through CRC or
// signature. io.EOF means the stream ended with no leftover candidate.
// io.ErrUnexpectedEOF means the stream ended in the middle of a candidate.
func (r *Reader) ReadFrame() ([]byte, error) {
	tmp := make([]byte, 256)
	for {
		if frame, ok := r.consume(); ok {
			return frame, nil
		}
		if r.srcErr != nil {
			return r.ended()
		}
		n, err := r.src.Read(tmp)
		if n > 0 {
			r.buf = append(r.buf, tmp[:n]...)
		}
		if err == nil {
			continue
		}
		r.srcErr = err
		if err != io.EOF && n == 0 {
			return nil, err
		}
	}
}

func (r *Reader) ended() ([]byte, error) {
	if r.srcErr != io.EOF {
		return nil, r.srcErr
	}
	if indexSTX(r.buf) >= 0 {
		return nil, io.ErrUnexpectedEOF
	}
	return nil, io.EOF
}

func (r *Reader) consume() ([]byte, bool) {
	for {
		i := indexSTX(r.buf)
		if i < 0 {
			r.buf = r.buf[:0]
			return nil, false
		}
		r.buf = r.buf[i:]

		n, st := inspect(r.buf)
		if st == statusNeedMore {
			return nil, false
		}
		if st == statusSkip || !r.crcOK() {
			r.buf = r.buf[1:]
			continue
		}

		out := make([]byte, n)
		copy(out, r.buf[:n])
		r.buf = r.buf[n:]
		return out, true
	}
}

func (r *Reader) crcOK() bool {
	extra, ok := lookupExtra(r.extra, msgID(r.buf))
	return ok && wireCRC(r.buf) == crc16MCRF4XX(crcInput(r.buf), extra)
}

type inspectStatus int

const (
	statusNeedMore inspectStatus = iota
	statusSkip
	statusOK
)

func inspect(buf []byte) (int, inspectStatus) {
	if len(buf) == 0 {
		return 0, statusNeedMore
	}

	var n int
	switch buf[0] {
	case stxV1:
		if len(buf) < 2 {
			return 0, statusNeedMore
		}
		n = v1MinLen + int(buf[lenOff])
	case stxV2:
		if len(buf) < 3 {
			return 0, statusNeedMore
		}
		incompat := buf[v2IncompatOff]
		if incompat&^incompatSigned != 0 {
			return 0, statusSkip
		}
		n = v2MinLen + int(buf[lenOff])
		if incompat&incompatSigned != 0 {
			n += signatureLen
		}
	default:
		return 0, statusSkip
	}

	if n > maxFrameSize {
		return 0, statusSkip
	}
	if len(buf) < n {
		return 0, statusNeedMore
	}
	return n, statusOK
}

func indexSTX(buf []byte) int {
	for i, b := range buf {
		if b == stxV1 || b == stxV2 {
			return i
		}
	}
	return -1
}

func msgID(buf []byte) uint32 {
	switch buf[0] {
	case stxV1:
		return uint32(buf[v1MsgIDOff])
	case stxV2:
		return uint32(buf[v2MsgIDOff]) | uint32(buf[v2MsgIDOff+1])<<8 | uint32(buf[v2MsgIDOff+2])<<16
	default:
		return 0
	}
}

func crcEnd(buf []byte) int {
	switch buf[0] {
	case stxV1:
		return v1HeaderLen + int(buf[lenOff])
	case stxV2:
		return v2HeaderLen + int(buf[lenOff])
	default:
		return 0
	}
}

func crcInput(buf []byte) []byte {
	return buf[1:crcEnd(buf)]
}

func wireCRC(buf []byte) uint16 {
	i := crcEnd(buf)
	return uint16(buf[i]) | uint16(buf[i+1])<<8
}
