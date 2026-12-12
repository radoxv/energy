# Testing and Verification Strategy — `radoxv/energy`

Every change is gated through layered, deterministic verification covering
imports, documentation, external `VMODULES` coexistence, formatting, static
analysis, native unit/negative/boundary/law tests, manual-memory sanitizers,
Windows cross-check, and DRIFT behavioural contracts.

## 1. Local & CI Verification Gates

| Gate | Command | What It Verifies |
| --- | --- | --- |
| Import DAG | `make check-imports` | Strict Phase-07 per-module allow-list, bare-submodule rejection, forbidden-prefix audit, zero cycles |
| Documentation | `make check-docs` | `v.mod`/`energy.v` version parity, `.v-version`/`vlint.toml`/`README.md` parity, DRIFT counts, all 8 `docs/modules/*.md` links, broken-link check, `README.md` Quick Start `-W -gc none -check` |
| External consumer | `make ext-probe` | Side-by-side coexistence with `vlib/benchmark`, `radoxv/bench`, `radoxv/embedded`, and `energy.*`; runs `examples/basic` under GC and `-gc none` + ASan/LSan/UBSan |
| Format | `make fmt` | `v fmt -verify` across `energy.v`, all 7 submodule dirs, and `examples/` |
| Vet | `make vet` | `v vet` across **every** `.v` file including `*_test.v` (zero diagnostics) |
| Native tests & examples | `make test` | All unit, negative, boundary, and law tests (`*_test.v`) + `examples/basic` |
| Manual memory sanitizers | `make lsan` | Every `*_test.v` (compiled with `-skip-running`) and `examples/*/main.v` under `-gc none` + GCC ASan/LSan/UBSan (**0 leaks**) |
| Static policy linter | `make lint` | `vlint check-config` and `vlint --fail-on-warn --check-suppressions` (**0 diagnostics**) |
| Bridge provenance | `make bridge-provenance` | `sha256sum -c tools/drift/bridges/drift_v/PROVENANCE.sha256` |
| DRIFT contracts | `make drift-check`, `make drift-sweep`, `make drift-gate` | Schema/policy validation, complete `bind.code` coverage, fresh `-gc none` bridge execution + mutant kill gate across all 8 contracts / 96 cases |
| Windows cross-check | `v -os windows -check` / CI `windows-latest` | Cross-platform portability (zero POSIX-only leaks) |

## 2. Test Taxonomy (Executed in Phase 4)

> **Phase-3 status note:** During Phase 3 (interfaces & contracts), static
> checks (`check-imports`, `check-docs`, `fmt`, `vet`, `lint`, `drift-check`,
> `drift-sweep`, `bridge-provenance`, `v -W -gc none -check`, and
> `v -os windows -check`) run; runtime targets (`test`, `lsan`, `ext-probe`,
> `drift-gate`) become active once Phase 4 implementation and tests land.

1. **Unit & negative tests (`*_test.v`):** positive happy paths, `.unset` and
   zero-value fail-closed checks, NaN/`+-Inf`/negative/overflow/out-of-bounds
   rejections, error-atomicity state snapshots, capability revocation, stale
   timestamps, and idempotent `destroy()`.
2. **Law & independent-oracle tests (`*_laws_test.v`):** deterministic
   pinned-seed property suites verified against independent reference oracles
   listed in [`docs/laws.md`](laws.md) (never sharing internal SUT predicates).
3. **DRIFT bridge tests (`tools/drift/tests/energy_*_drift_test.v`):** execute
   all 96 declared contract cases and contract mutants against the real SUT
   under `-W -gc none`. Dev-only bridge code under `tools/drift/` is excluded
   from production `vlint` and `lsan` claims.
4. **Opt-in Countergreen test-adequacy replay (`make countergreen`):** run with
   external `COUNTERGREEN_DIR` and `COUNTERGREEN_CONFIG` (`v-hermetic.toml`,
   read-only `VMODULES`) outside the repository checkout. Never a blocking push
   gate and excluded from `make check`.

## 3. Claim Boundaries

- Passing native tests, sanitizers, and DRIFT gates validates software logic and
  memory safety over deterministic fixtures and fake providers; it never
  certifies physical sensor calibration, hardware power caps, real-time WCET,
  electrical safety, or regulatory GHG inventories.
- Note on shared CI: `v-library-ci.yml` executes `drift check .drift` and
  native checks; running `make drift-gate` / `tools/drift/run-drift.sh release`
  on the tagged candidate commit is an explicit pre-release prerequisite.
