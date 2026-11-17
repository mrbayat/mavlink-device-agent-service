package video

import "testing"

func TestParseRunnerEvent(t *testing.T) {
	ev, err := ParseRunnerEvent(`{"event":"fps","value":20.5}`)
	if err != nil || ev.Event != "fps" || ev.Float("value") != 20.5 {
		t.Fatalf("%+v %v", ev, err)
	}
	if _, err := ParseRunnerEvent(`not-json`); err == nil {
		t.Fatal("expected error")
	}
	if _, err := ParseRunnerEvent(`{"foo":1}`); err == nil {
		t.Fatal("expected missing event")
	}
}
