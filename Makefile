.PHONY: binary-arm64 deb test vet test-runner dist-video-pi test-install-video shellcheck-video

VERSION ?= $(shell git describe --tags --always --dirty 2>/dev/null || echo 0.0.0-dev)

binary-arm64:
	./packaging/build-binary.sh

deb:
	./packaging/build-deb.sh

test:
	go test ./... -count=1

vet:
	go vet ./...

test-runner:
	cd video/runner && python3 -m unittest discover -v

test-install-video:
	./packaging/install-video-test.sh

shellcheck-video:
	shellcheck -x packaging/install-video.sh packaging/install-video-test.sh

# Staging pack: linux/arm64 video binary + install script + unit + README.
dist-video-pi: shellcheck-video test-install-video
	mkdir -p dist/video-pi-$(VERSION)
	CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -trimpath -ldflags="-s -w" \
		-o dist/video-pi-$(VERSION)/mavlink-device-agent-video ./cmd/agent
	cp packaging/install-video.sh packaging/mavlink-device-agent-video.service packaging/OPS-video-dev.md \
		dist/video-pi-$(VERSION)/
	printf '%s\n' \
		'# Agent video staging pack' \
		'' \
		'On a Pi with the MAVLink agent already installed:' \
		'' \
		'  sudo ./install-video.sh --check' \
		'  sudo ./install-video.sh' \
		'' \
		'Defaults: bitrate 1 Mbps, SRT latency 400 ms.' \
		'Binary installs to /usr/local/bin/mavlink-device-agent-video (MAVLink binary untouched).' \
		> dist/video-pi-$(VERSION)/README.md
	chmod 0755 dist/video-pi-$(VERSION)/install-video.sh
	COPYFILE_DISABLE=1 tar -C dist --owner=0 --group=0 -czf dist/video-pi-$(VERSION).tar.gz \
		video-pi-$(VERSION)
	@echo "wrote dist/video-pi-$(VERSION).tar.gz"
