SHELL := /bin/bash
.SHELLFLAGS := -eu -o pipefail -c
export V_C_ERROR_BUG_REPORT_DISABLED := 1

# Verified compiler baseline is pinned in .v-version and tools/v-commit.
# If bootstrapping a local compiler archive under .toolchain/v, verify its
# SHA-256 before extraction and remove .toolchain/v/AGENTS.md after unzipping.
V ?= $(or $(wildcard .toolchain/v/v),$(shell command -v v))
VLINT ?= $(shell command -v vlint)
DRIFT ?= $(shell command -v drift)
COUNTERGREEN_RUNNER ?= v-hermetic
VERSION := $(shell sed -n "s/^[[:space:]]*version: '\(.*\)'[[:space:]]*$$/\1/p" v.mod)
EPOCH := $(shell git log -1 --format=%ct 2>/dev/null || date +%s)
OUT ?= .build/dist
BIN ?=
MODULE_DIRS := trials budget carbon power schedule grid embedded_power
FMT_TARGETS := $(wildcard *.v) $(MODULE_DIRS) examples
VMOD_ROOT := $(CURDIR)/.build/vmodules
VMODULES_PATH := $(VMOD_ROOT):$(shell dirname '$(CURDIR)'):$(HOME)/.vmodules

COVERAGE_FILES := energy.v budget/budget.v carbon/carbon.v embedded_power/embedded_power.v \
	grid/grid.v power/power.v schedule/flow.v schedule/schedule.v trials/pareto.v trials/trials.v

.PHONY: vmod-shim tsan check check-ci check-imports check-docs ext-probe fmt vet test coverage lsan lint bridge-provenance drift-check drift-sweep drift-gate countergreen package clean

vmod-shim:
	@mkdir -p '$(VMOD_ROOT)'
	@ln -sfn '$(CURDIR)' '$(VMOD_ROOT)/energy'

check: check-imports check-docs ext-probe fmt vet test lsan lint bridge-provenance drift-check drift-sweep drift-gate

lint:
	@test -n '$(VLINT)' || { echo 'vlint not found in PATH' >&2; exit 2; }
	'$(VLINT)' check-config --config vlint.toml .
	'$(VLINT)' --config vlint.toml --fail-on-warn --check-suppressions .

countergreen: export CG_DIR_INPUT := $(COUNTERGREEN_DIR)
countergreen: export CG_CONFIG_INPUT := $(COUNTERGREEN_CONFIG)
countergreen: export CG_RUNNER_INPUT := $(COUNTERGREEN_RUNNER)
countergreen:
	@repo=$$(pwd -P); \
	for name in COUNTERGREEN_DIR COUNTERGREEN_CONFIG; do \
		case "$$name" in \
			COUNTERGREEN_DIR) input="$$CG_DIR_INPUT";; \
			COUNTERGREEN_CONFIG) input="$$CG_CONFIG_INPUT";; \
		esac; \
		if [[ -z "$$input" ]]; then echo "countergreen: $$name is required and must be outside the candidate repo" >&2; exit 2; fi; \
		if ! path=$$(realpath -e -- "$$input"); then echo "countergreen: invalid $$name: $$input" >&2; exit 2; fi; \
		case "$$path" in "$$repo"|"$$repo"/*) echo "countergreen: $$name must be outside the candidate repo" >&2; exit 2;; esac; \
		case "$$name" in COUNTERGREEN_DIR) cg_dir="$$path";; COUNTERGREEN_CONFIG) config="$$path";; esac; \
	done; \
	if ! replay=$$(realpath -e -- "$$cg_dir/scripts/review_replay.py") || \
	   [[ ! -f "$$config" || ! -f "$$replay" || "$$replay" == "$$repo/"* ]]; then \
		echo "countergreen: expected an external policy file and Countergreen replay script" >&2; exit 2; \
	fi; \
	cd -- "$$(dirname -- "$$config")"; \
	python3 -B "$$replay" $(COUNTERGREEN_ARGS) --config "$$config" \
		--runner "$$CG_RUNNER_INPUT" --repo-root "$$repo"

check-imports:
	python3 tools/check_imports.py

check-docs: vmod-shim
	V='$(V)' VMODULES='$(VMODULES_PATH)' python3 tools/check_docs.py --check-snippets

test: vmod-shim
	V='$(V)' VMODULES='$(VMODULES_PATH)' python3 tools/test.py

coverage: vmod-shim
	rm -rf -- .build/cover
	mkdir -p .build/cover
	VMODULES='$(VMODULES_PATH)' '$(V)' -coverage .build/cover test ./*_test.v $(MODULE_DIRS)
	'$(V)' cover --json .build/cover/report.json .build/cover
	@expected=(); for file in $(COVERAGE_FILES); do \
		path=$$(realpath -e -- "$$file"); expected+=(--expect "$$path"); \
	done; python3 tools/check_v_coverage.py .build/cover/report.json --fail-under 75 "$${expected[@]}"

fmt:
	'$(V)' fmt -verify $(FMT_TARGETS)

vet: vmod-shim
	V='$(V)' VMODULES='$(VMODULES_PATH)' python3 tools/test.py --vet-only

# Compile and run every module test binary AND public example directly under
# -gc none + ASan/LSan/UBSan to verify 0 leaks without instrumenting vtest.
lsan: vmod-shim
	@mkdir -p .build/lsan
	@mapfile -t test_files < <(find . \( -path './tools' -o -path './.build' -o -path './.vendor' -o -path './.drift*' -o -path './.toolchain' \) -prune -o -type f -name '*_test.v' -print | sed 's|^\./||' | sort); \
	if [ "$${#test_files[@]}" -eq 0 ]; then echo "no *_test.v files found" >&2; exit 1; fi; \
	for f in "$${test_files[@]}"; do \
		slug="$${f%.v}"; \
		slug="$${slug//\//_}"; \
		out=".build/lsan/$$slug"; \
		echo "[lsan] $$f"; \
		VMODULES='$(VMODULES_PATH)' '$(V)' -nocache -skip-running -gc none -cc gcc -cflags '-O0 -fsanitize=address,leak,undefined' -o "$$out" "$$f"; \
		ASAN_OPTIONS=detect_leaks=1:halt_on_error=1 LSAN_OPTIONS=exitcode=23 \
		UBSAN_OPTIONS=halt_on_error=1:print_stacktrace=1 "$$out"; \
	done
	@shopt -s nullglob; examples=(examples/*/main.v); \
	if [ "$${#examples[@]}" -eq 0 ]; then echo "no examples/*/main.v files found" >&2; exit 1; fi; \
	for f in "$${examples[@]}"; do \
		dir="$${f%/main.v}"; \
		out=".build/lsan/$${dir//\//_}"; \
		echo "[lsan] $$f"; \
		VMODULES='$(VMODULES_PATH)' '$(V)' -nocache -gc none -cc gcc -cflags '-O0 -fsanitize=address,leak,undefined' -o "$$out" "$$dir"; \
		ASAN_OPTIONS=detect_leaks=1:halt_on_error=1 LSAN_OPTIONS=exitcode=23 \
		UBSAN_OPTIONS=halt_on_error=1:print_stacktrace=1 "$$out" >/dev/null; \
	done

# Verify an external VMODULES consumer can import energy + all 7 submodules
# alongside vlib/benchmark, radoxv/bench, radoxv/embedded, and radoxv/flow.telemetry
# (zero shadowing, clean C codegen under -skip-unused), and execute cleanly under
# both default GC and -gc none + ASan/LSan/UBSan.
ext-probe: vmod-shim
	@tmp='$(CURDIR)/.build/ext-probe.'$$$$; mkdir -p "$$tmp"; \
	trap 'rm -rf "$$tmp"' EXIT; \
	printf 'module main\nimport benchmark\nimport bench\nimport embedded\nimport energy\nimport energy.trials\nimport energy.budget\nimport energy.carbon\nimport energy.power\nimport energy.schedule\nimport energy.grid\nimport energy.embedded_power\nfn main() {\n\t_ = benchmark.start\n\t_ = bench.version\n\t_ = embedded.version\n\t_ = energy.version\n\t_ = trials.IdleCalibrationPolicy.unset\n\t_ = budget.EnforcementKind.unset\n\t_ = carbon.AccountingMethod.unset\n\t_ = power.AccessMode.unset\n\t_ = schedule.FlexibilityKind.unset\n\t_ = grid.SignConvention.unset\n\t_ = embedded_power.SleepMode.unset\n}\n' > "$$tmp/shadow_probe.v"; \
	VMODULES='$(VMODULES_PATH)' '$(V)' -W -o "$$tmp/shadow_gc" "$$tmp/shadow_probe.v"; \
	"$$tmp/shadow_gc" >/dev/null; \
	VMODULES='$(VMODULES_PATH)' '$(V)' -W -nocache -gc none -cc gcc -cflags '-O0 -fsanitize=address,leak,undefined' -o "$$tmp/shadow_lsan" "$$tmp/shadow_probe.v"; \
	ASAN_OPTIONS=detect_leaks=1:halt_on_error=1 LSAN_OPTIONS=exitcode=23 UBSAN_OPTIONS=halt_on_error=1:print_stacktrace=1 "$$tmp/shadow_lsan" >/dev/null; \
	cp examples/basic/main.v "$$tmp/ext_probe.v"; \
	VMODULES='$(VMODULES_PATH)' '$(V)' -W -o "$$tmp/ext_gc" "$$tmp/ext_probe.v"; \
	"$$tmp/ext_gc" >/dev/null; \
	VMODULES='$(VMODULES_PATH)' '$(V)' -W -nocache -gc none -cc gcc -cflags '-O0 -fsanitize=address,leak,undefined' -o "$$tmp/ext_lsan" "$$tmp/ext_probe.v"; \
	ASAN_OPTIONS=detect_leaks=1:halt_on_error=1 LSAN_OPTIONS=exitcode=23 UBSAN_OPTIONS=halt_on_error=1:print_stacktrace=1 "$$tmp/ext_lsan" >/dev/null

bridge-provenance:
	sha256sum -c --quiet tools/drift/bridges/drift_v/PROVENANCE.sha256

drift-check:
	@test -n '$(DRIFT)' || { echo 'drift not found in PATH' >&2; exit 2; }
	'$(DRIFT)' check .drift

drift-sweep:
	@test -n '$(DRIFT)' || { echo 'drift not found in PATH' >&2; exit 2; }
	'$(DRIFT)' sweep .drift/contracts --root . --json >/dev/null

drift-gate: bridge-provenance vmod-shim
	@test -n '$(DRIFT)' || { echo 'drift not found in PATH' >&2; exit 2; }
	@rm -rf .build/events .build/mut-events .build/resolved
	@mkdir -p .build/resolved .build/events .build/mut-events
	'$(DRIFT)' show .drift/contracts --as json --out .build/resolved >/dev/null
	'$(DRIFT)' mutants .drift/contracts --out .build/mutants.json >/dev/null
	VJOBS=1 VMODULES='$(VMODULES_PATH):$(CURDIR)/tools/drift/bridges' DRIFT_CLI='$(DRIFT)' \
		DRIFT_RESOLVED=.build/resolved DRIFT_EVENTS=.build/events \
		DRIFT_MUTANTS=.build/mutants.json DRIFT_MUTATION_EVENTS=.build/mut-events \
		'$(V)' -W -gc none test tools/drift/tests
	'$(DRIFT)' gate .drift/contracts --events .build/events \
		--mutants .build/mutants.json --mutation-events .build/mut-events --explain


TSAN_TESTS := energy_test.v

tsan: vmod-shim
	@mkdir -p .build/tsan
	@for f in $(TSAN_TESTS); do \
		slug="$${f%.v}"; \
		slug="$${slug//\//_}"; \
		out=".build/tsan/$$slug"; \
		echo "[tsan] $$f"; \
		VMODULES='$(VMODULES_PATH)' '$(V)' -nocache -skip-running -gc none -cc gcc -cflags '-O0 -fsanitize=thread' -o "$$out" "$$f"; \
		TSAN_OPTIONS=halt_on_error=1 setarch "$$(uname -m)" -R "$$out"; \
	done

check-ci: check tsan

package:
	tools/package.sh energy '$(VERSION)' '$(EPOCH)' '$(OUT)' $(if $(BIN),'$(BIN)')

clean:
	rm -rf .build dist
