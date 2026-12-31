# Changelog

All notable changes to `radoxv/energy` are documented in this file.

## [Unreleased]

- Require 75% line coverage per executable library source file in Linux CI.

- Split batch min-cost flow into private helpers for graph construction, augmentation, and schedule checks without changing results.

## 0.3.2

- Compute Pareto latency quantiles without heap scratch and exercise concurrent measurements under ThreadSanitizer.

## 0.3.1
- Hardened numeric scale invariance, provenance fail-closed guards, and primal
  feasibility/conservation checks across all 8 modules (`energy`, `budget`,
  `carbon`, `power`, `embedded_power`, `trials`, `grid`, `schedule`):
  - `energy`: compute `measure_delta` relative uncertainty via ratio-first
    `math.hypot((gross/net)*cal_u, (idle/net)*idle_u)` and original-factor
    zero-net checks to prevent overflow (`+Inf`/`NaN`) and subnormal underflow
    (`0.0`), and enforce fail-closed `.unavailable` / `.unset` quality checks
    in `EnergySample.average_power()` and `gross_average_power()`.
  - `energy.budget`: reject non-finite or out-of-physical-range `temp_celsius`
    in `ThermalState.is_fresh()` when `has_temp == true`.
  - `energy.carbon`: normalize `-0.0` to `+0.0` in `new_intensity()`,
    `compute_operational()`, and `compute_embodied()`, avoid underflow on
    extreme scales via exponent-scaled `math.frexp`/`math.ldexp` arithmetic in
    `compute_operational()` and `compute_embodied()`, and preserve exact raw
    extrema while normalizing extreme-scale moments in `aggregate_intensities()`
    (mapping any Welford moments failure to module-local `err_overflow`, `170311`).
  - `energy.power`: validate available `ThermalSensor` payloads in
    `PowerController.status()` and enforce controller `[min_cap_watts,
    max_cap_watts]` bounds, `enforced` equality, and scale-aware tolerance on
    provider responses in `restore_power_cap()`.
  - `energy.embedded_power`: fail closed to `resources.CostKind.unavailable`
    in `DevicePower.wake_cost()` when `!dp.is_valid()` (uninitialized, closed,
    or destroyed).
  - `energy.trials`: validate `QualityObservation.score` payloads in
    `run_trial()` and `check_quality_equivalence()` (`.require_both_passed` and
    `.require_digest_match`), and reject any non-zero `required_domain` field
    under `.allow_different_domain` in `ParetoConfig.validate()`.
  - `energy.grid`: use Neumaier compensated integration and ULP-floored
    scale-tight tolerances in `LoadConfig.validate()` so micro-loads cannot
    over-admit `required_kwh`, large loads stay tight, and exact multi-interval
    `.inflexible_base` loads are not falsely rejected.
  - `energy.schedule`: use ULP-floored scale-tight tolerance in
    `FlexibleJob.validate()`; compute exact IEEE-754 floored sub-interval and
    tranche capacities (`sub_cap_kwh_floor` via exact 128-bit integer comparator
    `cmp_cap_exact` / `sub_cap_signed_slack` across all finite `f64` and `u64`
    durations, including subnormals and `dt_sec > 2^53`) in both
    `plan_batch_lp()` and `plan_batch_flow()` / `plan_batch_flow_piecewise()` so
    every bound satisfies `cap_kwh <= (cap_kw * dt_sec) / 3600 < nextafter(cap_kwh, +Inf)`; harden `plan_batch_lp()` with
    overflow-safe compensated pre-solve capacity checks (exact binary64 slot
    capacity on dyadic products, e.g. `f64(0.1) + f64(0.2) > f64(0.3)` fails
    closed with `err_infeasible`, while per-job rated-power checks align with
    `FlexibleJob.validate()`'s `8*eps` rounding allowance), independent
    post-solve primal bound/sub-interval capacity and relative cost-sensitivity
    verification (`err_solver_failed`), zero positive-allocation dust dropping,
    and `NeumaierSum` conservation/cost totals; harden `plan_batch_flow()` /
    `plan_batch_flow_piecewise()` with 159-bit compensated cumulative sink usage
    (`sink_used`), overflow-safe exact binary64 pre-solve aggregate capacity
    checks, ULP-bounded sub-interval capacity and conservation checks, and
    per-job relative conservation tolerance
    `min(conservation_tol_kwh, 1e-9 * job.energy_kwh)`.

## 0.3.0

- Submodule `energy.schedule`: accelerated `Planner.choose` sliding-window
  cost/carbon evaluation with `O(S)` prefix-sum integrals, first-impediment
  pointers (`next_gap`, `next_miss`, `next_low`), zero-sort `O(S)` two-stream
  candidate merging, `O(log S)` binary-search window edges, lazy
  subtraction-free segment-tree fallback on floating-point cancellation, and
  exact direct recomputation on near-optimal candidates — preserving 100%
  bit-exact `ScheduleDecision`, observable error precedence (`gap` ->
  `err_invalid_forecast` -> `capacity`), and deterministic tie-breaking while
  replacing `O(S^2)` insertion sort in `sort_i64_asc` with `O(S log S)`
  in-place heapsort and raising `max_forecast_slots` to `16_384`.
- Submodule `energy.schedule`: preserved `plan_batch_lp` unchanged as reference
  and added opt-in specialized bipartite min-cost flow batch solvers
  (`plan_batch_flow` and `plan_batch_flow_piecewise`) over breakpoint-aligned
  `(jobs -> sub-intervals -> sink)` CSR networks supporting linear slot tariffs
  and convex piecewise-linear marginal `TariffTranche` blocks via cost-tiered
  incremental max-flow (direct 3-hop pushes + Dinic blocking flows executing an
  exact successive-shortest-augmenting-path sequence over zero-cost internal
  arcs) with Neumaier-compensated conservation verification and an exact
  single-pass `O(V + E)` BFS reduced-cost dual potential certificate over all
  positive residuals (`FlowOptimalityCheck`, `BatchFlowConfig`, `TariffTranche`,
  `max_flow_jobs = 512`, `max_flow_subintervals = 4096`,
  `max_flow_edges = 131_072`, `max_tariff_tranches_per_slot = 16`).
- Added unit, negative, boundary, adversarial numerical regression, and
  independent differential-oracle law tests (guaranteed-feasible bit-exact
  `Planner.choose` parity across non-uniform tariffs at `T = 64, 512, 4096`,
  subnormal underflow guard, `max_forecast_slots` boundary, 200 randomized
  feasible/infeasible `plan_batch_flow` vs `plan_batch_lp` parity cases within
  `<= 1e-9`, 25 randomized breakpoint-aligned mixed linear+piecewise LP oracle
  cases, dual verifier negative control, and beyond-LP scaling verification),
  plus 7 new DRIFT cases in `.drift/contracts/energy-schedule.toml` (8
  contracts / 110 cases total).

## 0.2.1

- Aligned `tools/package.sh` with the shared `v-library-release.yml` artifact
  layout so `.build/dist` emits only `energy-<version>.tar.gz` and
  `SHA256SUMS` (removing the extra `.tar.gz.sha256` sidecar).

## 0.2.0

- Submodule `energy.trials`: added deterministic `O(N log N)` 2D Pareto
  frontier extraction (`pareto_frontier_2d`) over normalized `(latency_ns,
  j_per_unit)` point estimates using an iterative bottom-up mergesort on
  `(latency_ns ASC, j_per_unit ASC, orig_idx ASC)` and a single linear
  running-minimum scan.
- Added explicit fail-closed `.unset`-first policies for Pareto analysis
  (`LatencyStatistic`, `ParetoDuplicatePolicy`, `ParetoQualityGatePolicy`,
  `ParetoQualityFilterAction`), explicit `energy_estimator` (`analysis.EstimatorKind`)
  on `EnergyReport`/`ParetoCandidate`/`ParetoConfig`/`ParetoPoint`/`ParetoFrontier`,
  two-sided repetition score bounds (`has_quality_score_range`, `quality_score_max`),
  `ParetoConfig.validate()`, `ParetoCandidate.validate()`, owning `ParetoFrontier`
  with idempotent `destroy()`, `Uncertainty.has_statistical_ci()` /
  `has_instrumentation_uncertainty()`, and the zero-leak out-parameter bridge
  `pareto_candidate_from_report_into` (value-preserving with `-0.0` normalized
  to `+0.0` and unknown `NaN` instrumentation uncertainty preserved as `NaN`;
  rejecting `.net` extraction from `.none_gross` reports and mixed bases,
  estimators, latency statistics, or incompatible `FunctionalUnit`s).
- Added error codes `err_basis_mismatch = 170116`,
  `err_latency_stat_mismatch = 170117`, and `max_pareto_candidates = 1_000_000`.
- Added unit, negative, boundary, and independent `O(N^2)` pairwise-dominance
  differential oracle tests (random grids, run boundaries, tied axes, exact
  duplicates, `-0.0` vs `+0.0`, and random input permutations), plus 7 new
  DRIFT cases in `.drift/contracts/energy-trials.toml` (8 contracts / 103
  cases total).
- Updated CI `v_deps` pins, enabled `attach_drift_evidence: true` in
  `.github/workflows/release.yml`, and excluded `.drift/` from source release
  tarballs built by `tools/package.sh`.

## 0.1.0

- Root module `energy` (`170000..170099`): validated `Energy`/`Power`
  (returning `NaN` when invalid), zero-heap `Tag`, `Domain`, acyclic
  `MeasureScope` over differential `EnergySample` returning provenance-preserving
  `ScopeTotal`, `CounterSpec` with `max_sample_interval_ns` and 64-bit-safe
  wrap delta, meter/generation-bound `Reading`, error-atomic `Meter`, and
  `observe.meters` export.
- Submodule `energy.trials` (`170100..170199`, V6 `energy.bench` P1):
  fail-closed `.unset`-first policies (`MeterQualityPolicy`,
  `DomainMatchPolicy`, `EnergyBasis`), `bench.analysis`-aligned CI/bootstrap
  validation, quality-equivalent baseline comparison rejecting unchecked or
  `.higher_is_better` configs.
- Submodule `energy.budget` (`170200..170299`, V6 `energy.budget`):
  `acquire()` / `settle()` / `release()` cooperative microjoule accounting
  with conservative ceiling/floor quantization, policy-owned thermal level &
  freshness gating, fail-closed `QualityFloorPolicy`, provenance-checked
  settlement, `Reservation.close()`, and honest `has_verified_hardware_enforcement() == false`.
- Submodule `energy.carbon` (`170300..170399`, V6 `energy.carbon`):
  overflow-safe `TimeWindow`, separate stale vs future-dated intensity checks,
  per-method `EmbodiedSpec` validation, GSF `SciReport` controlled solely by
  `?EmbodiedSpec`, and `kernels.stats.Moments` aggregation.
- Submodule `energy.power` (`170400..170499`, V6 `energy.power`): explicit
  `.read_only` / `.authorized_write` `PowerController` binding a trusted
  `security.capabilities.CapabilityRegistry` and canonical `required_scope`,
  `apply_*` / `restore_*` lifecycle, controller hardware bounds, and
  single-source `MeasurementQuality` `ThermalSensor`.
- Submodule `energy.schedule` (`170500..170599`, V6 `energy.schedule`):
  `energy.carbon`-tagged `Forecast`, overflow-safe `FlexibleJob` validation,
  strict stale-first / non-deferral precedence, fixed-offset `tasks.schedule`
  timezone validation, and bounded `linalg.optimize` LP `plan_batch_lp`.
- Submodule `energy.grid` (`170600..170699`, V6 `energy.grid`): borrowed
  `[]&Load` multi-interval LP `plan_dispatch` with per-load `LoadAllocation`
  and `energy.carbon` provenance, strictly separated `authorize_dispatch`
  (pure `DispatchPermit`) and `run_dispatch` over a bound `DispatchAuthority`.
- Submodule `energy.embedded_power` (`170700..170799`, V6 `embedded.power`):
  `embedded.board.Board` `.low_power_sleep` + rule capability gating,
  clock-domain-checked `WakeEvent`, `has_soc` `BatteryState` +
  `energy.power.ThermalSensor` bridge, and overflow-checked `(from, to)`
  `estimate_sleep_energy`.
- Full unit, negative, boundary, independent-oracle law suites (`*_test.v`,
  `*_laws_test.v`), runnable 8-module `examples/basic`, and 8 owner-approved
  DRIFT 0.3 contracts (96 cases). Native suites, `examples/basic`, and
  `ext-probe` are verified under `-gc none` with 0 leaks under GCC
  ASan/LSan/UBSan and 0 `vlint` diagnostics (dev-only `tools/drift/` bridge
  files are excluded from production LSan/vlint claims).

## [Unreleased]


- **Tooling (`vlint.toml`):** enable `vlint 0.3.6` rules `mem-spawn-stack-addr-leak = "error"` (`vlang/v#35004`) and `mem-uninit-voidptr-hazard = "warn"` (76/76 rules).
- **CI (`v_deps`):** sync pinned dependency refs to v0.2.2 (storage), v0.4.2 (bench), v0.4.0 (inspect).
