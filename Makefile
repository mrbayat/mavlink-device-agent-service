.PHONY: binary-arm64 deb test vet test-runner dist-video-pi test-install-video \
	test-install-video-fakeroot test-install-video-container shellcheck-video verify-dist-tarball

VERSION ?= $(shell git describe --tags --always --dirty 2>/dev/null || echo 0.0.0-dev)
DIST_DIR := dist/video-pi-$(VERSION)
DIST_TGZ := dist/video-pi-$(VERSION).tar.gz
INSTALL_VIDEO_TEST_IMAGE ?= debian:bookworm-slim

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

test-install-video-fakeroot:
	./packaging/install-video-test.sh

test-install-video-container:
	./packaging/install-video-container-test.sh

test-install-video: test-install-video-fakeroot test-install-video-container

shellcheck-video:
	shellcheck -x packaging/install-video.sh packaging/install-video-test.sh \
		packaging/install-video-container-test.sh packaging/install-video-container-inner.sh

# Staging pack: linux/arm64 video binary + install script + unit + README.
# Tarball is built without Apple xattrs/mac metadata (verified via GNU tar in Linux).
dist-video-pi: shellcheck-video test-install-video
	mkdir -p $(DIST_DIR)
	CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -trimpath -ldflags="-s -w" \
		-o $(DIST_DIR)/mavlink-device-agent-video ./cmd/agent
	cp packaging/install-video.sh packaging/mavlink-device-agent-video.service packaging/OPS-video-dev.md \
		$(DIST_DIR)/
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
		> $(DIST_DIR)/README.md
	chmod 0755 $(DIST_DIR)/install-video.sh
	rm -f $(DIST_TGZ)
	./packaging/make-clean-tarball.sh $(DIST_DIR) $(DIST_TGZ)
	@$(MAKE) verify-dist-tarball DIST_TGZ=$(DIST_TGZ)
	@echo "wrote $(DIST_TGZ)"

verify-dist-tarball:
	@test -n "$(DIST_TGZ)" || (echo "DIST_TGZ required" >&2; exit 1)
	@test -f "$(DIST_TGZ)" || (echo "missing $(DIST_TGZ)" >&2; exit 1)
	@docker run --rm -v "$(CURDIR)/$(DIST_TGZ):/archive.tar.gz:ro" $(INSTALL_VIDEO_TEST_IMAGE) \
		bash -c 'err=$$(mktemp); out=$$(mktemp); tar -tzf /archive.tar.gz >"$$out" 2>"$$err"; \
		  if [[ -s "$$err" ]]; then echo "GNU tar stderr not empty:" >&2; cat "$$err" >&2; exit 1; fi; \
		  echo "GNU tar extract listing OK ($$(wc -l <"$$out") entries, empty stderr)"'
