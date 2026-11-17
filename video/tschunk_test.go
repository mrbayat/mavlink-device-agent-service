package video

import "testing"

func TestTSChunkerAlignAndCap(t *testing.T) {
	c := NewTSChunker()
	pkt := make([]byte, 188)
	pkt[0] = 0x47
	raw := append([]byte{0x00, 0x01}, append(pkt, pkt...)...)
	chunks, dropped := c.Feed(raw)
	if dropped != 2 {
		t.Fatalf("dropped=%d", dropped)
	}
	if len(chunks) != 1 || len(chunks[0]) != 2*188 {
		t.Fatalf("chunks=%d size=%d", len(chunks), len(chunks[0]))
	}
	big := make([]byte, 0, 10*188)
	for i := 0; i < 10; i++ {
		big = append(big, pkt...)
	}
	chunks, _ = c.Feed(big)
	if len(chunks) < 1 || len(chunks[0]) != maxWriteSize {
		t.Fatalf("cap: %+v", chunks)
	}
}
