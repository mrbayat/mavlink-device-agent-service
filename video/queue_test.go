package video

import "testing"

func TestDropOldest(t *testing.T) {
	q := NewDropOldestQueue(2)
	q.Push([]byte("a"))
	q.Push([]byte("b"))
	q.Push([]byte("c")) // drops "a"
	if q.Dropped() != 1 {
		t.Fatalf("dropped=%d", q.Dropped())
	}
	first := <-q.Chan()
	if string(first) != "b" {
		t.Fatalf("got %q", first)
	}
}

func TestFlush(t *testing.T) {
	q := NewDropOldestQueue(8)
	q.Push([]byte("abcd"))
	q.Push([]byte("ef"))
	n := q.Flush()
	if n != 6 {
		t.Fatalf("flushed=%d", n)
	}
	if q.Flushed() != 6 {
		t.Fatalf("cum=%d", q.Flushed())
	}
	select {
	case <-q.Chan():
		t.Fatal("queue should be empty")
	default:
	}
}
