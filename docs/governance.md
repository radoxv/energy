# DRIFT Governance — Owner Activation (`radoxv/energy`)

Pinned upstream DRIFT revision is recorded in [`tools/drift/revision`](../tools/drift/revision)
and CLI version in [`tools/drift/cli-version`](../tools/drift/cli-version).
Vendored bridge integrity is verified by `make bridge-provenance`.

1. **Owner-only contract approval:** draft contracts in `.drift/contracts/energy-*.toml`
   and `.drift/config.toml` remain unapproved until the repository owner reviews
   the review packet and seals `[approval]` with `drift approve`. Automated
   agents never approve contracts or alter trust roots.
2. **Protected checks:** enable branch protection and required status check
   `ci / ci-gate` via `tools/harden-github-repo.sh` before release.
3. **Trusted evidence boundary:** native PR CI verifies builds, tests, LSan,
   `vlint`, bridge provenance, and `drift check .drift`. Independent release
   qualification uses owner-pinned CLI binaries (`tools/drift/cli.sha256`) and
   fresh event/mutant shards generated via `tools/drift/run-drift.sh release`.
4. **Trust-root files:** protect `.drift/config.toml`, `.drift/profiles/`,
   `.drift/contracts/`, `tools/drift/bridges/drift_v/PROVENANCE.sha256`,
   `tools/drift/cli-version`, `tools/drift/revision`, `tools/v-commit`, and
   `.github/workflows/` under owner review.
