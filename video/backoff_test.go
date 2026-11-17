package video

import (
	"testing"
	"time"
)

func TestBackoffBase(t *testing.T) {
	if backoffBase(0) != time.Second {
		t.Fatal(backoffBase(0))
	}
	if backoffBase(1) != 2*time.Second {
		t.Fatal(backoffBase(1))
	}
	if backoffBase(10) != backoffMax {
		t.Fatal(backoffBase(10))
	}
}

func TestBackoffDelayJitter(t *testing.T) {
	d0 := backoffDelay(0, 0)
	d1 := backoffDelay(0, 1)
	if d0 != time.Duration(float64(time.Second)*0.8) {
		t.Fatalf("low=%v", d0)
	}
	if d1 != time.Duration(float64(time.Second)*1.2) {
		t.Fatalf("high=%v", d1)
	}
}
