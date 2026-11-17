package video

import (
	"os"
	"path/filepath"
	"testing"
)

func TestParseV4L2DumpFixture(t *testing.T) {
	dir := filepath.Join("testdata", "v4l2")
	dumps := map[string]string{}
	for _, name := range []string{"video0.txt", "video1.txt"} {
		b, err := os.ReadFile(filepath.Join(dir, name))
		if err != nil {
			t.Fatal(err)
		}
		dumps[stringsTrimTxt(name)] = string(b)
	}
	cands := ParseV4L2Dump(dumps)
	if len(cands) != 1 || cands[0].Device != "/dev/video0" || !cands[0].MJPEG {
		t.Fatalf("%+v", cands)
	}
}

func stringsTrimTxt(name string) string {
	return name[:len(name)-4] // video0
}
