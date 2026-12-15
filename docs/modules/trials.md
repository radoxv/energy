# Module Specification — `energy.trials` (Layer 1, V6 `energy.bench` P1)

- **V6 Surface:** `energy.bench` (P1) — named `energy.trials` to avoid shadowing `radoxv/bench` and `vlib/benchmark`
- **Error Range:** `170100..170199`
- **Runtime Imports:** `energy`, `base.clock`, `base.context as bctx`, `base.errors`, `bench`, `bench.analysis`, `check`, `kernels`, `kernels.stats`, `math`
- **DRIFT Contract:** [`.drift/contracts/energy-trials.toml`](../../.drift/contracts/energy-trials.toml) (19 cases)

## 1. Purpose & Honest Boundaries

Measures workload energy cost per verified functional unit (`J/op`, `J/task`)
at **fixed equivalent quality/SLO**, with explicit warmup, idle calibration,
repeatability statistics (`bench.analysis`), quality-gated baseline
comparisons, and deterministic `O(N log N)` 2D Pareto frontier extraction over
`(latency_ns, j_per_unit)` point estimates.

- **Boundary:** missing or zero functional-unit work fails closed (`err_invalid_denominator`), never reporting `0 J/unit`.
- **Boundary:** quality checks failing or not matching `QualityEquivalencePolicy` block reporting and baseline comparison (`err_quality_failed`, `err_quality_mismatch`), and are explicitly filtered (`.exclude_ineligible`) or rejected (`.reject_ineligible`) before 2D Pareto dominance evaluation so low-quality candidates cannot dominate valid candidates.
- **Boundary:** statistical confidence intervals (`Uncertainty.lower..upper`) quantify run-to-run variance and are reported separately from `instrumentation_rel` (meter calibration uncertainty, where `NaN` denotes unknown instrumentation uncertainty and is preserved as `NaN` while finite `-0.0` fields are normalized to `+0.0`).
- **Boundary:** 2D Pareto dominance compares normalized point estimates (`-0.0` normalized to `+0.0`) strictly without non-transitive epsilon comparators; exact duplicates follow `ParetoDuplicatePolicy` (`.keep_all` vs `.keep_first_by_index` breaking ties deterministically on `orig_idx`). Mixed `EnergyBasis`, `energy_estimator` (`analysis.EstimatorKind`), `LatencyStatistic`, or incompatible `FunctionalUnit`s fail closed; requesting `.net` from a `.none_gross` `EnergyReport` fails closed with `err_basis_mismatch`.
- **Boundary:** `LatencyStatistic` quantiles (`.median_ns_per_unit`, `.p95_ns_per_unit`, `.p99_ns_per_unit`) use empirical Hyndman-Fan type-7 linear interpolation (`bench.analysis.QuantileMethod.linear_r7`); on small `measured_runs` counts p95/p99 interpolate near the sample maximum. Multi-repetition report extraction preserves both minimum (`quality.score`) and maximum (`quality_score_max`, `has_quality_score_range == true`) repetition scores so two-sided `.require_score_within_tol` checks remain exact across all repetitions.

## 2. Public Types & Functions

- **Error codes:** `err_invalid_config = 170101`, `err_uninitialized = 170102`,
  `err_invalid_input = 170103`, `err_canceled = 170104`,
  `err_deadline_exceeded = 170105`, `err_invalid_denominator = 170106`,
  `err_quality_failed = 170107`, `err_quality_mismatch = 170108`,
  `err_unit_mismatch = 170109`, `err_domain_mismatch = 170110`,
  `err_meter_not_direct = 170111`, `err_workload_failed = 170112`,
  `err_meter_failed = 170113`, `err_analysis_failed = 170114`,
  `err_limit_exceeded = 170115`, `err_basis_mismatch = 170116`,
  `err_latency_stat_mismatch = 170117`
- **Constants:** `max_warmup_runs = 1000`, `max_measured_runs = 10_000`, `max_idle_runs = 1000`, `max_pareto_candidates = 1_000_000`
- **Callbacks (zero-boxing):**
  - `TrialWorkloadFn = fn (&bctx.Context, voidptr) !u64`
  - `TrialQualityFn = fn (voidptr) !bench.QualityObservation`
- **Enums (`.unset = 0`):**
  - `IdleCalibrationPolicy`: `unset`, `none_gross`, `explicit_idle_watts`, `measured_idle_window`
  - `MeterQualityPolicy`: `unset`, `require_direct`, `allow_estimated`
  - `DomainMatchPolicy`: `unset`, `require_same_domain`, `allow_different_domain`
  - `EnergyBasis`: `unset`, `gross`, `net`
  - `LatencyStatistic`: `unset`, `mean_ns_per_unit`, `median_ns_per_unit`, `p95_ns_per_unit`, `p99_ns_per_unit`, `max_ns_per_unit`
  - `ParetoDuplicatePolicy`: `unset`, `keep_all`, `keep_first_by_index`
  - `ParetoQualityGatePolicy`: `unset`, `require_passed`, `require_min_score`, `require_equivalent_to_reference`
  - `ParetoQualityFilterAction`: `unset`, `exclude_ineligible`, `reject_ineligible`
- **Configs (with `.validate() !` aligned to pinned `bench.analysis`):**
  - `TrialConfig` (`name`, `scope_domain`, `unit`, `warmup_runs`, `measured_runs`, `idle_policy`, `explicit_idle_watts`, `idle_runs`, `idle_uncertainty_rel`, `meter_quality_policy`, `ci_level` in `(0.5, 1.0)`, `ci_method`, `ci_estimator`, `ci_seed`, `ci_resamples`, `workload_fn`, `quality_fn`, `user_data`)
  - `BaselineCompareConfig` (`analysis_cfg` requiring `.lower_is_better`, `quality_policy` rejecting `.unchecked_acknowledged`, `max_quality_delta`, `energy_basis`, `domain_match_policy`)
  - `ParetoConfig` (`energy_basis`, `energy_estimator`, `latency_stat`, `unit`, `domain_match_policy`, `required_domain`, `meter_quality_policy`, `quality_gate_policy`, `quality_filter_action`, `min_quality_score`, `reference_quality`, `equivalence_policy`, `max_quality_delta`, `duplicate_policy`)
- **Outputs & Candidate Values:**
  - `Uncertainty` (`estimate`, `lower`, `upper`, `confidence_level`, `method`, `instrumentation_rel`; `has_statistical_ci()`, `has_instrumentation_uncertainty()`)
  - `TrialSample` (`gross_joules`, `net_joules`, `duration_ns`, `avg_power_watts`, `verified_work`, `gross_j_per_unit`, `net_j_per_unit`, `quality`, `meter_quality`)
  - `EnergyReport` (owning; carries `ci_estimator`, `is_valid`, `sample_count`, `sample_at`, `copy_j_per_unit_into(mut dst []f64, basis EnergyBasis) !int`, `destroy`)
  - `EnergyBaseline` (owning; `new_baseline(report &EnergyReport, recorded_at clock.Timestamp) !EnergyBaseline`, `is_valid`, `sample_count`, `destroy`)
  - `EnergyComparison` (`stats analysis.ComparisonStats`, `quality_equivalent`, `domain_matched`, `unit_matched`, `baseline_j_per_unit`, `candidate_j_per_unit`, `energy_ratio`)
  - `ParetoCandidate` (zero-heap value; `name`, `domain`, `unit`, `energy_basis`, `energy_estimator`, `latency_stat`, `latency_ns`, `j_per_unit`, `energy_uncertainty`, `quality`, `has_quality_score_range`, `quality_score_max`, `is_direct_measurement`; `validate() !`)
  - `ParetoPoint` (zero-heap value; `orig_idx` plus normalized `ParetoCandidate` fields and preserved `energy_uncertainty`)
  - `ParetoFrontier` (owning; `energy_basis`, `energy_estimator`, `latency_stat`, `all_direct_measurements` [true iff non-empty and every surviving point is direct], `is_valid`, `len`, `is_empty` [fail-closed on invalid/destroyed], `point_at`, `copy_points_into(mut dst []ParetoPoint) !int`, idempotent `destroy`)
- **Operations:**
  - `run_trial(ctx &bctx.Context, mut meter energy.Meter, cfg TrialConfig) !EnergyReport`
  - `compare_baseline(base &EnergyBaseline, candidate &EnergyReport, cfg BaselineCompareConfig) !EnergyComparison`
  - `check_quality_equivalence(a bench.QualityObservation, b bench.QualityObservation, policy bench.QualityEquivalencePolicy, max_delta f64) !`
  - `pareto_candidate_from_report_into(report &EnergyReport, mut dst ParetoCandidate, basis EnergyBasis, latency_stat LatencyStatistic) !`
  - `pareto_frontier_2d(candidates []ParetoCandidate, cfg ParetoConfig) !ParetoFrontier`
