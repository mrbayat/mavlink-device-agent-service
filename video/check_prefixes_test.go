package video

import (
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

// Installer classify_video_check greps lines starting with:
//   FAIL camera  → warning
//   FAIL token   → NOT VERIFIED (exit 2)
//   FAIL <other> → fatal
// These exact format strings in run.go / check.go must keep those prefixes.
func TestInstallerCheckFailPrefixesPinned(t *testing.T) {
	_, thisFile, _, ok := runtime.Caller(0)
	if !ok {
		t.Fatal("runtime.Caller failed")
	}
	dir := filepath.Dir(thisFile)

	mustContain := map[string][]string{
		"run.go": {
			`fmt.Fprintf(stderr, "FAIL camera: %v\n", err)`,
			`fmt.Fprintf(stderr, "FAIL token publish HTTP 403 (denied)\n")`,
			`fmt.Fprintf(stderr, "FAIL token publish HTTP 503 (unavailable)\n")`,
			`fmt.Fprintf(stderr, "FAIL token publish: %v\n", err)`,
		},
		"check.go": {
			`fmt.Fprintf(stderr, "FAIL missing gstreamer elements: %s\n", strings.Join(missing, ", "))`,
		},
	}

	for name, needles := range mustContain {
		body, err := os.ReadFile(filepath.Join(dir, name))
		if err != nil {
			t.Fatalf("read %s: %v", name, err)
		}
		src := string(body)
		for _, needle := range needles {
			if !strings.Contains(src, needle) {
				t.Fatalf("%s missing pinned FAIL line:\n%s", name, needle)
			}
		}
	}
}
