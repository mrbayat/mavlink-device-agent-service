.PHONY: binary-arm64 deb test vet test-runner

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
