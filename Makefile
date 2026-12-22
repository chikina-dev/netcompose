CONFIGURATION ?= debug
SWIFT_FLAGS ?=
SWIFT_BUILD = swift build -c $(CONFIGURATION) --disable-automatic-resolution $(SWIFT_FLAGS)
BIN_DIR = .build/$(CONFIGURATION)
OUTPUT = .build/netcompose/$(CONFIGURATION)

.PHONY: build test integration lint

# Keep runnable binaries separate from SwiftPM's linker outputs.
build:
	$(SWIFT_BUILD) $(BUILD_FLAGS)
	@mkdir -p "$(OUTPUT)"
	install -m 755 "$(BIN_DIR)/netcompose" "$(BIN_DIR)/netcomposed" "$(OUTPUT)"
	codesign --force --sign - --entitlements netcomposed.entitlements "$(OUTPUT)/netcomposed"
	codesign --verify --strict "$(OUTPUT)/netcomposed"

test:
	swift test -c $(CONFIGURATION) --disable-automatic-resolution $(SWIFT_FLAGS) --skip Integration

integration: BUILD_FLAGS = --build-tests
integration: build
	NETCOMPOSE_INTEGRATION=1 BIN_DIR="$(abspath $(OUTPUT))" swift test -c $(CONFIGURATION) --skip-build --filter Integration

lint:
	swift format lint --strict --recursive Package.swift Sources Tests
