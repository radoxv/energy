# Agent guide — `radoxv/energy`

V library (compiler baseline pinned in `.v-version` and `tools/v-commit`).
Support default GC and `-gc none`. Runtime dependencies are strictly limited to
those declared in `v.mod` and enforced by `tools/check_imports.py`.

## Read only what the change needs

1. Start with the target module and nearby tests. When DRIFT is active, use
   `drift recall query` to locate the relevant seam. Do not bulk-read `docs/` or all contracts.
2. Public API → `docs/api-design.md` and `docs/modules/<mod>.md`.
3. Manual memory (`-gc none`) or ownership → `docs/ownership-lifetime.md`.
4. Covered behaviour → only the affected `.drift/contracts/energy-*.toml` and the DRIFT skill.
5. V compiler or `vlib` bugs → follow the [upstream V guide](https://github.com/radoxv/.github/blob/main/docs/upstream-v.md).

## Hard invariants

- Keep imports strictly acyclic across the 8 modules (`energy` + `trials`,
  `budget`, `carbon`, `power`, `schedule`, `grid`, `embedded_power`) and reject
  unexpected dependencies with `make check-imports`. Never introduce top-level
  submodule names that shadow `vlib` or `VMODULES` (`bench`, `benchmark`, `embedded`, `log`, `io`).
- Fail closed on `.unset`, invalid zero values, non-finite floats, stale data,
  and out-of-bounds inputs; never partially mutate state on rejection.
- Unavailable measurements must never fabricate `0`; estimation must never be
  conflated with measurement; power writes and grid actuation must remain
  capability-gated (`security.capabilities`) and simulated-first.
- Keep unsafe code confined and document lifetimes. Under `-gc none`, make
  every owning type's `destroy()` idempotent and zero-leak under `make lsan`.
  Set `V_C_ERROR_BUG_REPORT_DISABLED=1` for V checks.
- Never weaken checks or oracles. Preserve negative cases and failing seeds;
  report missing or blocked evidence. Never fabricate observations or reuse
  stale evidence.
- Never run `drift approve` on the owner's behalf. Do not edit trust roots or
  workflows without explicit owner approval.
- Update `CHANGELOG.md` under `## [Unreleased]` or use the `skip-changelog` label.
  On green code PRs, consider a [Countergreen](https://github.com/rad-ox/countergreen)
  test-adequacy review before merge and an [Assertide](https://github.com/rad-ox/assertide)
  evidence-bound check on completion/release handoffs.

## Verify

- `make check-imports`, `make check-docs`, `make ext-probe`, `make fmt`, `make vet`, `make test`, `make lsan`, `make lint`.
- `make bridge-provenance`, `make drift-check`, `make drift-sweep`, `make drift-gate`.
- `make check` runs all verification gates together.
- Start with checks closest to the change; report exactly what passed, failed, or was not run.
