package video

const (
	tsPacketSize = 188
	maxWriteSize = 1316 // 7 * 188
)

// TSChunker aligns MPEG-TS on 0x47 and emits ≤1316-byte chunks (multiples of 188).
type TSChunker struct {
	buf []byte
}

func NewTSChunker() *TSChunker {
	return &TSChunker{buf: make([]byte, 0, maxWriteSize*2)}
}

// Feed appends raw bytes and returns complete TS-aligned chunks plus dropped sync bytes.
func (c *TSChunker) Feed(p []byte) (chunks [][]byte, dropped int) {
	c.buf = append(c.buf, p...)
	for len(c.buf) >= tsPacketSize {
		if c.buf[0] != 0x47 {
			if i := indexSync(c.buf); i >= 0 {
				dropped += i
				c.buf = c.buf[i:]
			} else {
				dropped += len(c.buf)
				c.buf = c.buf[:0]
				break
			}
			continue
		}
		nPkts := len(c.buf) / tsPacketSize
		if nPkts > 7 {
			nPkts = 7
		}
		size := nPkts * tsPacketSize
		chunk := make([]byte, size)
		copy(chunk, c.buf[:size])
		c.buf = c.buf[size:]
		chunks = append(chunks, chunk)
	}
	return chunks, dropped
}

func indexSync(b []byte) int {
	for i := 1; i < len(b); i++ {
		if b[i] == 0x47 {
			return i
		}
	}
	return -1
}
