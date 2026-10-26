module mavlink-device-agent-service

go 1.25

require (
	gopkg.in/yaml.v3 v3.0.1
	mavlink-device-router-service v0.0.0
)

replace mavlink-device-router-service => ../mavlink-device-router-service
