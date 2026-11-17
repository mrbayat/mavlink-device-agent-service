package video

import (
	"os"
	"path/filepath"
	"testing"
)

func TestInstallRunnerSHA(t *testing.T) {
	dir := t.TempDir()
	path, err := InstallRunner(dir)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(path); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(dir, "commands.py")); err != nil {
		t.Fatal(err)
	}
	sum, err := RunnerSHA256()
	if err != nil || len(sum) != 64 {
		t.Fatalf("%q %v", sum, err)
	}
}
