package main

import (
	"flag"
	"fmt"
	"os"

	"mavlink-device-agent-service/internal/agent"
)

func main() {
	config := flag.String("config", "", "agent YAML file")
	flag.Parse()
	if *config == "" {
		fmt.Fprintln(os.Stderr, "agent: --config is required")
		os.Exit(2)
	}
	os.Exit(agent.Run(*config, os.Stderr))
}
