.DEFAULT_GOAL := build

CONFIGURATION ?= debug
SWIFT_FLAGS ?=
ifneq ($(filter integration,$(MAKECMDGOALS)),)
VM_TRAITS = --traits VMIntegration
BUILD_FLAGS = --build-tests
endif
IMPORT_CHECK = --explicit-target-dependency-import-check error
SWIFT_BUILD = swift build $(IMPORT_CHECK) -c $(CONFIGURATION) --disable-automatic-resolution $(SWIFT_FLAGS) $(VM_TRAITS)
BIN_DIR = .build/$(CONFIGURATION)
OUTPUT = .build/netcompose/$(CONFIGURATION)
ARCHIVE = netcompose-macos-arm64.tar.gz

# Bound unrelated fixtures. Each case drives its own concurrent operations.
TEST_WIDTH ?= 8

# Swift Testing also matches the source filename. Limit the exclusion to the VM suite.
UNIT_TESTS = swift test $(IMPORT_CHECK) -c $(CONFIGURATION) --disable-automatic-resolution $(SWIFT_FLAGS) $(VM_TRAITS) \
	--experimental-maximum-parallelization-width $(TEST_WIDTH) --skip 'Integration/'

.PHONY: build compile test check integration lint package verify-binaries verify-archive

compile:
	$(SWIFT_BUILD) $(BUILD_FLAGS)

# swift test also builds the executable targets. Stage those binaries directly.
build: compile
check: verified

# Keep runnable binaries separate from SwiftPM's linker outputs.
build check:
	@mkdir -p "$(OUTPUT)"
	install -m 755 "$(BIN_DIR)/netcompose" "$(BIN_DIR)/netcomposed" "$(BIN_DIR)/netcompose-networkd" "$(OUTPUT)"
	codesign --force --sign - "$(OUTPUT)/netcompose"
	codesign --force --sign - --entitlements netcomposed.entitlements "$(OUTPUT)/netcomposed"
	codesign --force --sign - --entitlements netcomposed.entitlements "$(OUTPUT)/netcompose-networkd"
	$(MAKE) --no-print-directory verify-binaries OUTPUT="$(OUTPUT)"

# Run the same checks after extraction, without signing the files again.
verify-binaries:
	@set -eu; for name in netcompose netcomposed netcompose-networkd; do \
		file="$(OUTPUT)/$$name"; \
		test -f "$$file" && test ! -L "$$file" && test -x "$$file" || exit 1; \
		lipo "$$file" -verify_arch arm64; \
		codesign --verify --strict "$$file"; \
	done
	@set -eu; for name in netcomposed netcompose-networkd; do \
		codesign -d --entitlements - --xml "$(OUTPUT)/$$name" | \
			plutil -extract 'com\.apple\.security\.virtualization' raw -expect bool -o - - | grep -qx true || \
			{ echo "Missing virtualization entitlement: $$name" >&2; exit 1; }; \
	done
	"$(OUTPUT)/netcomposed" --print-launch-agent | plutil -lint -
	@set -e; for file in Examples/*/compose.yml; do "$(OUTPUT)/netcompose" -f "$$file" config >/dev/null; done

package: override CONFIGURATION = release
package:
	$(MAKE) build CONFIGURATION=release
	install -m 644 LICENSE "$(OUTPUT)/LICENSE"
	COPYFILE_DISABLE=1 tar -czf ".build/$(ARCHIVE)" -C "$(OUTPUT)" netcompose netcomposed netcompose-networkd LICENSE
	cd .build && shasum -a 256 "$(ARCHIVE)" > "$(ARCHIVE).sha256"

test:
ifneq ($(NETCOMPOSE_EVIDENCE),)
	@test ! -e "$(NETCOMPOSE_EVIDENCE)/attempts" && test ! -e "$(NETCOMPOSE_EVIDENCE)/requirements.txt" || \
		{ echo "Use a fresh NETCOMPOSE_EVIDENCE directory for each run." >&2; exit 1; }
	@mkdir -p .build "$(NETCOMPOSE_EVIDENCE)/attempts"
	@swiftc -swift-version 6 -package-name netcompose -parse-as-library -D COVERAGE_REPORT \
		Tests/TestModel/VerificationReport.swift -o ".build/verification-report"
	@status=0; $(UNIT_TESTS) || status=$$?; \
		".build/verification-report" "$(NETCOMPOSE_EVIDENCE)" || exit 1; exit $$status
else
	@echo "Swift tests only. Use make check for TLC and the verification manifest."
	$(UNIT_TESTS)
endif

verify-archive:
	@set -eu; \
	directory=$$(mktemp -d); trap 'rm -rf "$$directory"' EXIT; \
	(cd .build && shasum -a 256 "$(ARCHIVE)" | cmp - "$(ARCHIVE).sha256"); \
	tar -tzf ".build/$(ARCHIVE)" > "$$directory/contents"; \
	printf '%s\n' netcompose netcomposed netcompose-networkd LICENSE | cmp - "$$directory/contents"; \
	tar -xzf ".build/$(ARCHIVE)" -C "$$directory"; \
	cmp LICENSE "$$directory/LICENSE"; \
	$(MAKE) --no-print-directory verify-binaries OUTPUT="$$directory"; \
	NETCOMPOSE_TEST_BIN="$$directory" swift test --disable-automatic-resolution --traits VMIntegration \
		--filter 'Integration/Core/' $(SWIFT_FLAGS)

integration: SUITE = Core
integration: build
	@case "$(SUITE)" in Core|Registry|BuildKit|LaunchAgent|Internet) ;; \
		*) echo "Unknown integration suite: $(SUITE)" >&2; exit 1 ;; esac
	NETCOMPOSE_TEST_BIN="$(abspath $(OUTPUT))" swift test -c $(CONFIGURATION) $(VM_TRAITS) --skip-build \
		--filter 'Integration/$(SUITE)/'

lint:
	swift format lint --strict --recursive Package.swift Sources Tests

include Tests/Verification.mk
