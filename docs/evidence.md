# Evidence and Reproducibility — `radoxv/energy`

`tools/drift/run-drift.sh` allocates a fresh `.drift-work/run.<UTC>.<PID>`
directory per invocation (`umask 077`). Resolved views, event shards, contract
mutant plans, mutation event shards, compiler version, Git revision, and exit
code remain isolated per run.

## 1. Reproducible Evidence Capture

- Verify vendored bridge integrity before running tests:
  `make bridge-provenance`.
- Authenticate the DRIFT CLI binary independently and pin its SHA-256 hex digest
  in `tools/drift/cli.sha256` before running `tools/drift/run-drift.sh`.
- Never mix shards across runs or reuse stale `.build/events` outputs after
  source or contract edits.
- All property/law tests and `energy.trials` bootstrap confidence intervals use
  explicit pinned `check.Seed` values so failures and intervals are bitwise
  reproducible on the same toolchain.

## 2. Pilot vs Release Gate

- `bash tools/drift/run-drift.sh pilot` (or `make drift-gate`) runs the local
  verification gate with contract mutant sensitivity.
- `bash tools/drift/run-drift.sh release` invokes `--phase release` against
  owner-approved contracts and fresh evidence shards.
- Release completion claims are verified with
  [Assertide](https://github.com/rad-ox/assertide) against HEAD CI runs,
  published tag proof, and GitHub SLSA attestations (`action_authority: "none"`).
