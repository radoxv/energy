# Architecture and Acyclic Import DAG — `radoxv/energy`

`radoxv/energy` sits in **Phase 07 (Specialist / Vertical)** of the V6
industrial ecosystem DAG. It implements all eight assigned energy, carbon,
power, scheduling, grid, and embedded-power surfaces through **8 one-level V
modules** (root `energy` + 7 submodules) with zero `vlib` or `VMODULES` name
collisions and a strictly acyclic runtime import graph.

## 1. Repository Layout & Surface Mapping

Root-level V module layout (`v.mod` with `name: 'energy'` alongside `energy.v`
and seven submodule directories) guarantees identical import paths inside the
repository and from external `VMODULES` consumers (`make ext-probe`):

| Layer | V Module | Path | V6 Surface | Error Range | Spec |
| --- | --- | --- | --- | --- | --- |
| 0 | `energy` | `energy.v` | `energy` (P2) | `170000..170099` | [docs/modules/energy.md](modules/energy.md) |
| 1 | `energy.trials` | `trials/` | `energy.bench` (P1) | `170100..170199` | [docs/modules/trials.md](modules/trials.md) |
| 1 | `energy.budget` | `budget/` | `energy.budget` (P2) | `170200..170299` | [docs/modules/budget.md](modules/budget.md) |
| 1 | `energy.carbon` | `carbon/` | `energy.carbon` (P2) | `170300..170399` | [docs/modules/carbon.md](modules/carbon.md) |
| 1 | `energy.power` | `power/` | `energy.power` (P2) | `170400..170499` | [docs/modules/power.md](modules/power.md) |
| 2 | `energy.schedule` | `schedule/` | `energy.schedule` (P2) | `170500..170599` | [docs/modules/schedule.md](modules/schedule.md) |
| 2 | `energy.grid` | `grid/` | `energy.grid` (P2) | `170600..170699` | [docs/modules/grid.md](modules/grid.md) |
| 2 | `energy.embedded_power` | `embedded_power/` | `embedded.power` (P2) | `170700..170799` | [docs/modules/embedded_power.md](modules/embedded_power.md) |

Reserved error-code headroom within the V6 registry block (`170000..171999`):
`170800..171999`.

## 2. Strictly Acyclic DAG (Internal & External)

Production runtime imports flow strictly downward across three internal layers
and are enforced by `python3 tools/check_imports.py` (per-module allow-list,
bare-submodule rejection, forbidden-prefix rejection, and DFS cycle detection):

```text
radoxv/energy (Phase 07 — Specialist / Vertical):
  Layer 2:  energy.schedule       ──► energy, energy.carbon,
                                      base.{clock,context,errors}, linalg.optimize,
                                      tasks.schedule, vlib:{math}
            energy.grid           ──► energy, energy.carbon,
                                      base.{clock,context,errors}, flow.telemetry,
                                      kernels.units, linalg.optimize,
                                      security, security.capabilities, vlib:{math}
            energy.embedded_power ──► energy, energy.power,
                                      base.{errors,resources}, embedded,
                                      embedded.board, kernels.units, vlib:{math}
  Layer 1:  energy.trials         ──► energy, base.{clock,context,errors},
                                      bench, bench.analysis, check, kernels,
                                      kernels.stats, vlib:{math}
            energy.budget         ──► energy, base.{context,errors,resources},
                                      vlib:{math}
            energy.carbon         ──► energy, base.{clock,errors},
                                      kernels, kernels.stats, kernels.units, vlib:{math}
            energy.power          ──► energy, base.errors,
                                      kernels.{cpu,units},
                                      security, security.capabilities, vlib:{math}
  Layer 0:  energy                ──► base.{clock,errors}, kernels.units,
                                      observe.meters, vlib:{math,sync.stdatomic,time}
```

### Runtime vs Dev Import Separation

| Relation kind | Modules / artifacts | Enters runtime DAG? |
| --- | --- | --- |
| `runtime_import` | Edges listed above (`energy.*`, `base.*`, `bench*`, `check`, `embedded*`, `flow.telemetry`, `kernels*`, `linalg.optimize`, `observe*`, `security*`, `tasks.schedule`, `math`, `time`) | Yes |
| `test_import` | `*_test.v` and `*_laws_test.v` files across root and all 7 submodules | No (test build only) |
| `tool` | `tools/*.py`, `vlint`, `drift`, `tools/drift/bridges/drift_v`, `tools/drift/tests/` | No |
| `concept` | Hardware RAPL/IPMI drivers, external utility tariff feeds, physical grid SCADA actuators | No |

Forbidden in production: `drift_v`, `log` (`vlib/log`), and all lateral or
upper-layer repositories (`wire`, `iot`, `ai`, `app`, `query`, `compute`,
`search`, `geometry`, `observations`, `quantum`, `robotics`, `science`,
`simulation`, `syncdata`).

## 3. Key Architectural Decisions

### A. Zero Shadowing: `energy.trials` and `energy.embedded_power`
1. **Why `energy.trials` (V6 `energy.bench`):** placing a top-level `bench/`
   directory inside `radoxv/energy` shadows the upstream `radoxv/bench`
   `VMODULES` dependency (`import bench` resolves locally and fails). Placing a
   top-level `benchmark/` directory collides with `vlib/benchmark`
   (`vlint` `build-submodule-vlib-conflict`). Naming the submodule `trials/`
   (`import energy.trials`, `module trials`) avoids both collisions while
   matching the domain's primary abstraction (`TrialConfig`, `run_trial`,
   `EnergyReport`, `EnergyBaseline`).
2. **Why `energy.embedded_power` (V6 `embedded.power`):** placing a top-level
   `embedded/` directory inside `radoxv/energy` shadows `radoxv/embedded`.
   `embedded_power/` (`import energy.embedded_power`, `module embedded_power`)
   preserves the V6 surface identity with zero resolver conflict (mirroring
   `security.privacy_compute`).

### B. Progressive Ecosystem Dogfooding
Every cross-cutting primitive is reused directly from its canonical owner:

| Concern | Reused Upstream Owner | Where Used |
| --- | --- | --- |
| Structured errors & categories | `base.errors` (`new_literal`, `destroy_error`, `Code`) | All 8 modules |
| Clocks & RFC3339 timestamps | `base.clock` (`Timestamp`) | `energy`, `trials`, `carbon`, `schedule`, `grid` |
| Cancellation & deadlines | `base.context as bctx` (`Context`) | `trials`, `budget`, `schedule`, `grid` |
| Resource budgets, limits & cost provenance | `base.resources` (`Limits`, `Budget`, `Lease`, `Cost`, `CostKind`) | `budget`, `embedded_power` |
| Dimensional units & quantities | `kernels.units` (`Unit`, `Quantity`, `unit_joule`, `unit_watt`, `unit_celsius`, `unit_hertz`) | `energy`, `carbon`, `power`, `grid`, `embedded_power` |
| Streaming moments & CPU topology | `kernels.stats` (`Moments`), `kernels.cpu` (`Topology`, `topology`) | `trials`, `carbon`, `power` |
| Functional units, quality & CI statistics | `bench` (`FunctionalUnit`, `QualityObservation`, `QualityEquivalencePolicy`, `Label`), `bench.analysis` (`confidence_interval`, `compare_samples`), `check.Seed` | `trials` |
| Metric instrumentation | `observe.meters` (`MeterRegistry`, `GaugeHandle`, `Label`) | `energy` |
| Telemetry samples & quality gating | `flow.telemetry` (`Sample`, `SampleQuality`, `QualityPolicy`) | `grid` |
| Capability authorization | `security.capabilities` (`CapabilityRegistry`, `CapabilityToken`, `right_write`, `right_exec`) | `power`, `grid` |
| Linear programming solver | `linalg.optimize` (`Problem`, `Solver`, `strict_lp_config`, `Solution`) | `schedule`, `grid` |
| Civil schedule & timezone specs | `tasks.schedule` (`TimezoneSpec`, `DstPolicy`) | `schedule` |
| Board capabilities & power states | `embedded` (`PowerState`), `embedded.board` (`Board`, `CapabilityKind`) | `embedded_power` |

### C. Honest Epistemic & Safety Boundaries
- `energy` does not ship OS-privileged RAPL/ACPI/MSR C drivers directly; hardware
  meters, DVFS governors, thermal sensors, grid actuators, and MCU sleep hooks
  cross explicit zero-boxing `(fn_ptr, user_data voidptr)` provider boundaries.
- Cooperative budgets (`energy.budget`) cannot physically stop hardware power
  draw; hard physical caps exist only behind an authorized external power-cap
  provider (`energy.power`).
- Grid optimization (`energy.grid`) always outputs simulated plans first;
  physical actuation requires explicit external capability authorization and
  remains outside the library's safety interlock boundary.
- Carbon SCI accounting (`energy.carbon`) is a deterministic calculation over
  caller-supplied factors and allocation assumptions—never a certified GHG
  audit or compliance attestation.
