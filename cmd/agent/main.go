package main

import (
	"flag"
	"os"

	"mavlink-device-agent-service/agent"
)

func main() {
	config := flag.String("config", "configs/local-agent.yaml", "agent YAML file")
	flag.Parse()
	os.Exit(agent.Run(*config, os.Stderr))
}
