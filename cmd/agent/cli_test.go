package main

import "testing"

func TestParseModeUnchangedForMAVLink(t *testing.T) {
	cases := [][]string{
		nil,
		{},
		{"--config", "x.yaml"},
		{"-config", "x.yaml"},
	}
	for _, args := range cases {
		if ParseMode(args) != "agent" {
			t.Fatalf("args=%v want agent", args)
		}
	}
}

func TestParseModeVideo(t *testing.T) {
	if ParseMode([]string{"video", "--config", "v.yaml"}) != "video" {
		t.Fatal("expected video")
	}
	if ParseMode([]string{"video", "--check"}) != "video" {
		t.Fatal("expected video")
	}
}
