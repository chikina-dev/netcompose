.PHONY: verification-key models conformance extended regressions tools model-key verified check-evidence
JAVA ?= java
TLA2TOOLS_JAR ?= .build/tools/$(TLC_SHA256)/tla2tools.jar
TLC_WORKERS ?= 1
TLC_SHA256 = 31fe0a81bb10c68f42b1a3fbfb9b3134122e866bfe6191869291b4d41a55191c
TLC = "$(JAVA)" -Xmx512m -XX:+UseParallelGC -cp "$(abspath $(TLA2TOOLS_JAR))" tlc2.TLC -workers $(TLC_WORKERS) -noGenerateSpecTE
MODEL_DIR = $(abspath .build/models)

MODEL_CACHE = $(abspath .build/verified-models)
MODELS = Commit Restart Admission Ownership Activation Recovery Obligation Dependency
MODEL_INPUTS = Specifications/*.tla Specifications/*.cfg Tests/Verification.mk \
    Tests/NetcomposeTests/Conformance/*.swift Tests/TestModel/CommitScenario.swift Sources/Domain/*.swift

tools:
	@set -eu; jar="$(TLA2TOOLS_JAR)"; \
	if [ ! -f "$$jar" ]; then \
	  mkdir -p "$$(dirname "$$jar")"; tmp=$$(mktemp "$$jar.XXXXXXXX"); trap 'rm -f "$$tmp"' EXIT; \
	  curl --fail --location --retry 3 --output "$$tmp" \
	    https://github.com/tlaplus/tlaplus/releases/download/v1.8.0/tla2tools.jar; \
	  echo "$(TLC_SHA256)  $$tmp" | shasum -a 256 -c -; mv "$$tmp" "$$jar"; \
	fi; \
	echo "$(TLC_SHA256)  $$jar" | shasum -a 256 -c -

# Reusing TLC output and reusing a test verdict have different inputs.
verification-key:
	@set -eu; export LC_ALL=C; \
	inputs=$$(find Sources Tests Specifications -type f | sort | xargs shasum -a 256); \
	build=$$(shasum -a 256 Package.swift Package.resolved Makefile); \
	printf '%s\n' "$$inputs" "$$build" | shasum -a 256 | cut -d' ' -f1

# Canonical graphs are independent of TLC worker count.
model-key:
	@set -eu; export LC_ALL=C; \
	echo "$(TLC_SHA256)  $(TLA2TOOLS_JAR)" | shasum -a 256 -c - >/dev/null; \
	jvm=$$("$(JAVA)" -version 2>&1); inputs=$$(shasum -a 256 $(MODEL_INPUTS)); \
	printf '%s\n' "$(TLC_SHA256)" "$$jvm" "$$inputs" | shasum -a 256 | cut -d' ' -f1

define generate_models
cp Specifications/*.tla Specifications/*.cfg "$$work/"; \
( cd "$$work"; \
  for model in $(MODELS); do \
    spec="$$model"; if [ "$$model" = Commit ]; then spec=CommitTagged; fi; \
    $(TLC) "$$spec"; \
    $(TLC) -config Emit.cfg "$$model"Batch; mv graph.json "$$model.json"; \
  done )
endef

# Explicit checks and replays always generate new data and never seed the cache.
extended: export NETCOMPOSE_EXPLORE_SECONDS ?= 840
models conformance extended:
	@set -eu; \
	test -r "$(TLA2TOOLS_JAR)" || { echo "Set TLA2TOOLS_JAR to tla2tools.jar 1.8.0 (see CONTRIBUTING.md)"; exit 1; }; \
	echo "$(TLC_SHA256)  $(TLA2TOOLS_JAR)" | shasum -a 256 -c -; \
	mkdir -p "$(MODEL_DIR)"; \
	work=$$(mktemp -d "$(MODEL_DIR)/run.XXXXXXXX"); \
	$(generate_models); \
	echo "TLC models: $$work"; \
	if [ "$@" = conformance ]; then \
	    NETCOMPOSE_MODELS="$$work" $(UNIT_TESTS) --filter ModelConformance; \
	elif [ "$@" = extended ]; then \
	    NETCOMPOSE_MODELS="$$work" $(UNIT_TESTS) --filter 'exploreEventOrders|missingOrInvalidEvidence|lifecycleMutationsAreDetected|ModelGraphTests|mutateFormalGraphs'; \
	fi

regressions:
	$(UNIT_TESTS) --filter LifecycleRegression

# Always run the Swift adapters. Only publish canonical graphs after every
# path has been replayed and all verification requirements were observed.
verified:
	@set -eu; \
	test -z "$(NETCOMPOSE_RESTART_TRACE)" && test -z "$(NETCOMPOSE_OBLIGATION_TRACE)" && test -z "$(NETCOMPOSE_REPLAY)" || \
	  { echo "Replay is separate from make check" >&2; exit 1; }; \
	key=$$($(MAKE) --no-print-directory model-key); \
	version=$$($(MAKE) --no-print-directory verification-key); \
	mkdir -p "$(MODEL_DIR)" "$(MODEL_CACHE)"; \
	work=$$(mktemp -d "$(MODEL_DIR)/run.XXXXXXXX"); cache="$(MODEL_CACHE)/$$key"; \
	evidence="$(NETCOMPOSE_EVIDENCE)"; if [ -z "$$evidence" ]; then evidence="$$work/evidence"; fi; \
	echo "TLC models: $$work"; echo "Verification: $$evidence"; \
	if [ -d "$$cache" ]; then \
	  echo "Using verified TLC graphs $$key"; \
	  (cd "$$cache" && shasum -a 256 *.json | cmp graphs.sha256 -); \
	  for model in $(MODELS); do cp "$$cache/$$model.json" "$$work/"; done; \
	else \
	  $(generate_models); \
	fi; \
	NETCOMPOSE_MODELS="$$work" NETCOMPOSE_EVIDENCE="$$evidence" $(MAKE) --no-print-directory test; \
	plugin="$(BIN_DIR)/CaseKindMacros"; if [ ! -x "$$plugin" ]; then plugin="$$plugin-tool"; fi; \
	swiftc -swift-version 6 -package-name "$$(basename "$$PWD" | tr "[:upper:]" "[:lower:]")" -module-name Domain -D STANDALONE_SCOPE \
	  -parse-as-library -I "$(BIN_DIR)" -I "$(BIN_DIR)/Modules" \
	  -load-plugin-executable "$$plugin#CaseKindMacros" Sources/Domain/*.swift Tests/TestModel/*.swift \
	  Tests/TestSupport/*.swift Tests/NetcomposeTests/*VerificationScope.swift \
	  Tests/NetcomposeTests/Conformance/ModelSchemas.swift Tests/NetcomposeTests/Conformance/ModelGraph.swift -o "$$work/scope"; \
	"$$work/scope" "$$work" > "$$work/required.txt"; cmp "$$work/required.txt" "$$evidence/requirements.txt"; \
	test "$$key" = "$$($(MAKE) --no-print-directory model-key)"; \
	test "$$version" = "$$($(MAKE) --no-print-directory verification-key)"; \
	mkdir "$$work/verified"; \
	for model in $(MODELS); do \
	  cp "$$work/$$model.normalized.json" "$$work/verified/$$model.json"; \
	done; \
	(cd "$$work/verified" && shasum -a 256 *.json > graphs.sha256); \
	cp "$$work/restart-trace.json" "$$work/obligation-trace.json" "$$work/verified/graphs.sha256" "$$evidence/"; \
	echo "$$version" > "$$evidence/verification-key"; \
	echo "$$key" > "$$evidence/model-key"; \
	(cd "$$evidence" && shasum -a 256 verification-key model-key graphs.sha256 restart-trace.json obligation-trace.json \
	  requirements.txt observed.txt coverage.summary > verification.sha256); \
	if [ ! -d "$$cache" ]; then mv "$$work/verified" "$$cache"; fi

check-evidence:
	@set -eu; \
	key=$$($(MAKE) --no-print-directory model-key); \
	version=$$($(MAKE) --no-print-directory verification-key); \
	cd "$(NETCOMPOSE_EVIDENCE)"; \
	test "$$version" = "$$(cat verification-key)"; \
	test "$$key" = "$$(cat model-key)"; \
	test -s restart-trace.json && test -s obligation-trace.json && test -s requirements.txt; \
	cmp requirements.txt observed.txt; \
	shasum -a 256 verification-key model-key graphs.sha256 restart-trace.json obligation-trace.json \
	  requirements.txt observed.txt coverage.summary | cmp verification.sha256 -; \
	for model in $(MODELS); do grep -Fq "  $$model.json" graphs.sha256; done
