.PHONY: binary-arm64 deb dist-pi test vet test-runner test-installer shellcheck-installer

VERSION_FILE := $(shell tr -d '[:space:]' < VERSION)
INSTALL_VIDEO_TEST_IMAGE ?= debian:bookworm-slim

binary-arm64:
	./packaging/build-binary.sh

deb:
	./packaging/build-deb.sh

dist-pi: shellcheck-installer test-installer
	./packaging/build-dist-pi.sh

test:
	go test ./... -count=1

vet:
	go vet ./...

test-runner:
	cd video/runner && python3 -m unittest discover -v

test-installer:
	chmod 0755 packaging/test-installer/run.sh packaging/test-installer/inner.sh \
		packaging/test-installer/gen-certs.sh installer/install.sh
	./packaging/test-installer/run.sh

shellcheck-installer:
	shellcheck -x installer/install.sh packaging/build-dist-pi.sh \
		packaging/test-installer/run.sh packaging/test-installer/inner.sh \
		packaging/test-installer/gen-certs.sh
