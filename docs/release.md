# Release Checklist — `radoxv/energy`

1. **Toolchain & dependency pins:** verify `.v-version`, `tools/v-commit`,
   `vlint.toml`, `v.mod`, `energy.v` (`pub const version`), and
   `.github/workflows/ci.yml` (`v_deps` and immutable 40-char SHA for both
   `v-library-ci.yml` and `v-library-release.yml`) agree exactly.
2. **Local pre-flight:** pass `V_C_ERROR_BUG_REPORT_DISABLED=1 make check`
   (`check-imports`, `check-docs`, `ext-probe`, `fmt`, `vet`, `test`, `lsan`
   0 leaks, `lint` 0 diagnostics, `bridge-provenance`, `drift-check`,
   `drift-sweep`, `drift-gate`) plus `v -os windows -check`.
3. **Owner DRIFT approval & release-phase gate (external prerequisite):**
   obtain explicit owner approval on `.drift/config.toml` and all 8
   `.drift/contracts/energy-*.toml` files and verify fresh release-phase DRIFT
   evidence tied to the release commit before pushing the tag (the shared
   release workflow packages and attests the tag; it does not run DRIFT
   release-phase gating itself).
4. **Green CI on Linux & Windows:** confirm `ci / ci-gate` is green on `main`.
5. **Repository hardening:** apply branch/tag protection, topics, and
   discussions with `tools/harden-github-repo.sh --repo radoxv/energy --ci-check "ci / ci-gate" --topics "vlang,library,gc-none,energy,power,carbon,grid,budget" --discussions`.
6. **Reproducible source packaging:** run `make package` (which packages
   sources, examples, and docs with zero `.drift/` entries) and verify both
   inner and outer `SHA256SUMS` manifests under `.build/dist/`.
7. **Tagged release & SLSA attestation:** push the owner-authorized annotated
   tag `vX.Y.Z` so `.github/workflows/release.yml` (with
   `attach_drift_evidence: true`) publishes the GitHub Release with verified
   assets, attached DRIFT evidence, and SLSA provenance attestation.
8. **Evidence closeout:** verify HEAD release evidence with
   [Assertide](https://github.com/rad-ox/assertide) (`release-closeout.py` with
   `--trust-config`, `--release-tag-proof`, and `gh-attestation`). Never claim
   hardware calibration, real-time certification, or audited GHG compliance.
