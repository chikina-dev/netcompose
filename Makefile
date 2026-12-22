.DEFAULT_GOAL := build

CONFIGURATION ?= debug
SWIFT_FLAGS ?=
SWIFT_BUILD = swift build -c $(CONFIGURATION) --disable-automatic-resolution $(SWIFT_FLAGS)
BIN_DIR = .build/$(CONFIGURATION)
OUTPUT = .build/netcompose/$(CONFIGURATION)
ARCHIVE = netcompose-macos-arm64.tar.gz

.PHONY: build compile test check integration lint package

compile:
	$(SWIFT_BUILD) $(BUILD_FLAGS)

# swift test also builds the executable targets. Stage those binaries directly.
build: compile
check: test

# Keep runnable binaries separate from SwiftPM's linker outputs.
build check:
	@mkdir -p "$(OUTPUT)"
	install -m 755 "$(BIN_DIR)/netcompose" "$(BIN_DIR)/netcomposed" "$(OUTPUT)"
	lipo "$(OUTPUT)/netcompose" -verify_arch arm64
	lipo "$(OUTPUT)/netcomposed" -verify_arch arm64
	codesign --force --sign - "$(OUTPUT)/netcompose"
	codesign --force --sign - --entitlements netcomposed.entitlements "$(OUTPUT)/netcomposed"
	codesign --verify --strict "$(OUTPUT)/netcompose" "$(OUTPUT)/netcomposed"
	codesign -d --entitlements - "$(OUTPUT)/netcomposed" | grep -q com.apple.security.virtualization

package: CONFIGURATION = release
package: build
	"$(OUTPUT)/netcompose" -f Examples/two-node/compose.yml config >/dev/null
	"$(OUTPUT)/netcomposed" --print-launch-agent | plutil -lint -
	COPYFILE_DISABLE=1 tar -czf ".build/$(ARCHIVE)" -C "$(OUTPUT)" netcompose netcomposed
	cd .build && shasum -a 256 "$(ARCHIVE)" > "$(ARCHIVE).sha256"

test:
	swift test -c $(CONFIGURATION) --disable-automatic-resolution $(SWIFT_FLAGS) --skip Integration

integration: BUILD_FLAGS = --build-tests
integration: build
	NETCOMPOSE_INTEGRATION=1 BIN_DIR="$(abspath $(OUTPUT))" swift test -c $(CONFIGURATION) --skip-build --filter Integration

lint:
	swift format lint --strict --recursive Package.swift Sources Tests
