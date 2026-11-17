package main

import (
	"flag"
	"os"

	"mavlink-device-agent-service/agent"
	"mavlink-device-agent-service/video"
)

func main() {
	os.Exit(run(os.Args[1:]))
}

// run is separated for unit tests.
// Existing MAVLink invocation: agent --config PATH
// Video: agent video --config PATH | agent video --check --config PATH
func run(args []string) int {
	if len(args) > 0 && args[0] == "video" {
		return runVideo(args[1:])
	}
	return runAgent(args)
}

func runAgent(args []string) int {
	fs := flag.NewFlagSet("agent", flag.ContinueOnError)
	fs.SetOutput(os.Stderr)
	config := fs.String("config", "configs/local-agent.yaml", "agent YAML file")
	if err := fs.Parse(args); err != nil {
		return 2
	}
	return agent.Run(*config, os.Stderr)
}

func runVideo(args []string) int {
	fs := flag.NewFlagSet("agent video", flag.ContinueOnError)
	fs.SetOutput(os.Stderr)
	config := fs.String("config", "/etc/mavlink-device-agent/video.yaml", "video YAML file")
	check := fs.Bool("check", false, "validate config and host prerequisites")
	if err := fs.Parse(args); err != nil {
		return 2
	}
	if *check {
		return video.Check(*config, os.Stdout, os.Stderr)
	}
	return video.Run(*config, os.Stderr)
}

// ParseMode returns "agent" or "video" for the given argv (without program name).
func ParseMode(args []string) string {
	if len(args) > 0 && args[0] == "video" {
		return "video"
	}
	return "agent"
}
