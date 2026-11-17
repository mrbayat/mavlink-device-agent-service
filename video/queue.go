package video

import "sync/atomic"

// DropOldestQueue is a bounded channel that drops the oldest item when full.
type DropOldestQueue struct {
	ch      chan []byte
	dropped atomic.Uint64
	flushed atomic.Uint64
}

func NewDropOldestQueue(cap int) *DropOldestQueue {
	if cap < 1 {
		cap = 1
	}
	return &DropOldestQueue{ch: make(chan []byte, cap)}
}

func (q *DropOldestQueue) Push(b []byte) {
	for {
		select {
		case q.ch <- b:
			return
		default:
			select {
			case old := <-q.ch:
				q.dropped.Add(uint64(len(old)))
			default:
			}
		}
	}
}

// Flush drains all queued chunks. Used on SRT (re)connect so stale video is not sent.
func (q *DropOldestQueue) Flush() uint64 {
	var n uint64
	for {
		select {
		case b := <-q.ch:
			n += uint64(len(b))
		default:
			q.flushed.Add(n)
			return n
		}
	}
}

func (q *DropOldestQueue) Chan() <-chan []byte { return q.ch }

func (q *DropOldestQueue) Dropped() uint64 { return q.dropped.Load() }

func (q *DropOldestQueue) SwapDropped() uint64 { return q.dropped.Swap(0) }

func (q *DropOldestQueue) Flushed() uint64 { return q.flushed.Load() }
