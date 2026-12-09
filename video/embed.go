package video

import (
	"crypto/sha256"
	"embed"
	"encoding/hex"
	"fmt"
	"os"
	"path/filepath"
)

//go:embed runner/video-pipeline-runner.py runner/commands.py
var embeddedRunner embed.FS

const (
	runnerMainName = "video-pipeline-runner.py"
	runnerCmdName  = "commands.py"
)

// InstallRunner writes embedded runner scripts into runtimeDir (mode 0500) and verifies SHA-256.
func InstallRunner(runtimeDir string) (mainPath string, err error) {
	if err := os.MkdirAll(runtimeDir, 0o700); err != nil {
		return "", err
	}
	for _, name := range []string{runnerMainName, runnerCmdName} {
		data, err := embeddedRunner.ReadFile("runner/" + name)
		if err != nil {
			return "", err
		}
		sum := sha256.Sum256(data)
		want := hex.EncodeToString(sum[:])
		path := filepath.Join(runtimeDir, name)
		if err := os.WriteFile(path, data, 0o500); err != nil {
			return "", err
		}
		gotData, err := os.ReadFile(path)
		if err != nil {
			return "", err
		}
		gotSum := sha256.Sum256(gotData)
		got := hex.EncodeToString(gotSum[:])
		if got != want {
			return "", fmt.Errorf("runner %s sha256 mismatch want=%s got=%s", name, want, got)
		}
	}
	return filepath.Join(runtimeDir, runnerMainName), nil
}

// RunnerSHA256 returns the hex digest of the embedded main runner script.
func RunnerSHA256() (string, error) {
	data, err := embeddedRunner.ReadFile("runner/" + runnerMainName)
	if err != nil {
		return "", err
	}
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:]), nil
}
