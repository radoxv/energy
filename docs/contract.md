# Behavioural Contracts and DRIFT Assurance — `radoxv/energy`

[DRIFT](https://github.com/rad-ox/drift) schema `0.3` is the sole authoritative
behavioural contract source for `radoxv/energy`. Documentation (`README.md`,
`docs/modules/*.md`) explains the design and never overrides approved contracts.

## 1. Assurance Perimeter

- Area configuration: [`.drift/config.toml`](../.drift/config.toml) (`pack = "core@1"`, `proof = "verified"`, owner-sealed `[approval]`).
- Typed domain profile: [`.drift/profiles/energy-api@1.toml`](../.drift/profiles/energy-api@1.toml).
- Vendored V test bridge: `tools/drift/bridges/drift_v/` verified by `PROVENANCE.sha256` (`make bridge-provenance`).
- Bridge test drivers: `tools/drift/tests/energy_*_drift_test.v` (dev-only; authored and executed in Phase 4 after owner contract approval; never imported by production modules).
- **8 contracts / 96 declared cases** (12 cases per module, all `<= 12` cases per contract, explicit `scope.indirect = "none"`, verified structurally by `drift check .drift` and `drift sweep .drift/contracts --root . --json`).

## 2. Contract Registry

| Contract ID | File | Surface | Bound Code | Declared Cases |
| --- | --- | --- | --- | --- |
| `energy-core` | `.drift/contracts/energy-core.toml` | `energy` | `energy.v` | 12 |
| `energy-trials` | `.drift/contracts/energy-trials.toml` | `energy.trials` (V6 `energy.bench`) | `trials/*.v` | 12 |
| `energy-budget` | `.drift/contracts/energy-budget.toml` | `energy.budget` | `budget/*.v` | 12 |
| `energy-carbon` | `.drift/contracts/energy-carbon.toml` | `energy.carbon` | `carbon/*.v` | 12 |
| `energy-power` | `.drift/contracts/energy-power.toml` | `energy.power` | `power/*.v` | 12 |
| `energy-schedule` | `.drift/contracts/energy-schedule.toml` | `energy.schedule` | `schedule/*.v` | 12 |
| `energy-grid` | `.drift/contracts/energy-grid.toml` | `energy.grid` | `grid/*.v` | 12 |
| `energy-embedded-power` | `.drift/contracts/energy-embedded-power.toml` | `energy.embedded_power` (V6 `embedded.power`) | `embedded_power/*.v` | 12 |

## 3. Claim Limits

- `verified` establishes that bound DRIFT cases passed against fresh observed
  events and killed contract mutants; it is not a universal proof of correctness
  or hardware safety certification.
- Every error case asserts `writes = []`, exact decimal `error_code` (`170000..170799`),
  and canonical `base.errors.Code` `category`—never fragile message text.
- Agents never run `drift approve` on the owner's behalf; owner review and
  approval are required before sealing `.drift/config.toml` and `.drift/contracts/*.toml`.
