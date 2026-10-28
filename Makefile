.PHONY: binary-arm64 deb

binary-arm64:
	./packaging/build-binary.sh

deb:
	./packaging/build-deb.sh
