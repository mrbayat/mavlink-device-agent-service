package video

import (
	"fmt"
	"io"
	"os/exec"
	"strings"
)

var requiredGstElements = []string{
	"v4l2src",
	"v4l2jpegdec",
	"v4l2h264enc",
	"h264parse",
	"mpegtsmux",
	"fdsink",
}

func checkHost(stdout, stderr io.Writer, python string) int {
	if _, err := exec.LookPath(python); err != nil {
		fmt.Fprintf(stderr, "FAIL missing %s\n", python)
		return 1
	}
	fmt.Fprintf(stdout, "OK %s\n", python)

	gi := exec.Command(python, "-c", "import gi; gi.require_version('Gst','1.0'); from gi.repository import Gst; print(Gst.version_string())")
	out, err := gi.CombinedOutput()
	if err != nil {
		fmt.Fprintf(stderr, "FAIL python gi/Gst: %v\n%s\n", err, out)
		return 1
	}
	fmt.Fprintf(stdout, "OK gi Gst %s", out)

	if _, err := exec.LookPath("gst-inspect-1.0"); err != nil {
		fmt.Fprintf(stderr, "FAIL missing gst-inspect-1.0\n")
		return 1
	}
	missing := []string{}
	for _, el := range requiredGstElements {
		cmd := exec.Command("gst-inspect-1.0", el)
		if err := cmd.Run(); err != nil {
			missing = append(missing, el)
		}
	}
	if len(missing) > 0 {
		fmt.Fprintf(stderr, "FAIL missing gstreamer elements: %s\n", strings.Join(missing, ", "))
		return 1
	}
	fmt.Fprintf(stdout, "OK gstreamer elements %s\n", strings.Join(requiredGstElements, ","))
	return 0
}
