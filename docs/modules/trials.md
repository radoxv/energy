# Module Specification — `energy.trials` (Layer 1, V6 `energy.bench` P1)

- **V6 Surface:** `energy.bench` (P1) — named `energy.trials` to avoid shadowing `radoxv/bench` and `vlib/benchmark`
- **Error Range:** `170100..170199`
- **Runtime Imports:** `energy`, `base.clock`, `base.context as bctx`, `base.errors`, `bench`, `bench.analysis`, `check`, `kernels`, `kernels.stats`, `math`
- **DRIFT Contract:** [`.drift/contracts/energy-trials.toml`](../../.drift/contracts/energy-trials.toml) (12 cases)

## 1. Purpose & Honest Boundaries

Measures workload energy cost per verified functional unit (`J/op`, `J/task`)
at **fixed equivalent quality/SLO**, with explicit warmup, idle calibration,
repeatability statistics (`bench.analysis`), and quality-gated baseline
comparisons.

- **Boundary:** missing or zero functional-unit work fails closed (`err_invalid_denominator`), never reporting `0 J/unit`.
- **Boundary:** quality checks failing or not matching `QualityEquivalencePolicy` block reporting and baseline comparison (`err_quality_failed`, `err_quality_mismatch`).
- **Boundary:** statistical confidence intervals (`Uncertainty.lower..upper`) quantify run-to-run variance and are reported separately from `instrumentation_rel` (meter calibration uncertainty).

## 2. Public Types & Functions

- **Error codes:** `err_invalid_config = 170101`, `err_uninitialized = 170102`,
  `err_invalid_input = 170103`, `err_canceled = 170104`,
  `err_deadline_exceeded = 170105`, `err_invalid_denominator = 170106`,
  `err_quality_failed = 170107`, `err_quality_mismatch = 170108`,
  `err_unit_mismatch = 170109`, `err_domain_mismatch = 170110`,
  `err_meter_not_direct = 170111`, `err_workload_failed = 170112`,
  `err_meter_failed = 170113`, `err_analysis_failed = 170114`,
  `err_limit_exceeded = 170115`
- **Constants:** `max_warmup_runs = 1000`, `max_measured_runs = 10_000`, `max_idle_runs = 1000`
- **Callbacks (zero-boxing):**
  - `TrialWorkloadFn = fn (&bctx.Context, voidptr) !u64`
  - `TrialQualityFn = fn (voidptr) !bench.QualityObservation`
- **Enums (`.unset = 0`):**
  - `IdleCalibrationPolicy`: `unset`, `none_gross`, `explicit_idle_watts`, `measured_idle_window`
  - `MeterQualityPolicy`: `unset`, `require_direct`, `allow_estimated`
  - `DomainMatchPolicy`: `unset`, `require_same_domain`, `allow_different_domain`
  - `EnergyBasis`: `unset`, `gross`, `net`
- **Configs (with `.validate() !` aligned to pinned `bench.analysis`):**
  - `TrialConfig` (`name`, `scope_domain`, `unit`, `warmup_runs`, `measured_runs`, `idle_policy`, `explicit_idle_watts`, `idle_runs`, `idle_uncertainty_rel`, `meter_quality_policy`, `ci_level` in `(0.5, 1.0)`, `ci_method`, `ci_estimator`, `ci_seed`, `ci_resamples`, `workload_fn`, `quality_fn`, `user_data`)
  - `BaselineCompareConfig` (`analysis_cfg` requiring `.lower_is_better`, `quality_policy` rejecting `.unchecked_acknowledged`, `max_quality_delta`, `energy_basis`, `domain_match_policy`)
- **Outputs:**
  - `Uncertainty` (`estimate`, `lower`, `upper`, `confidence_level`, `method`, `instrumentation_rel`)
  - `TrialSample` (`gross_joules`, `net_joules`, `duration_ns`, `avg_power_watts`, `verified_work`, `gross_j_per_unit`, `net_j_per_unit`, `quality`, `meter_quality`)
  - `EnergyReport` (owning; `is_valid`, `sample_count`, `sample_at`, `copy_j_per_unit_into(mut dst []f64, basis EnergyBasis) !int`, `destroy`)
  - `EnergyBaseline` (owning; `new_baseline(report &EnergyReport, recorded_at clock.Timestamp) !EnergyBaseline`, `is_valid`, `sample_count`, `destroy`)
  - `EnergyComparison` (`stats analysis.ComparisonStats`, `quality_equivalent`, `domain_matched`, `unit_matched`, `baseline_j_per_unit`, `candidate_j_per_unit`, `energy_ratio`)
- **Operations:**
  - `run_trial(ctx &bctx.Context, mut meter energy.Meter, cfg TrialConfig) !EnergyReport`
  - `compare_baseline(base &EnergyBaseline, candidate &EnergyReport, cfg BaselineCompareConfig) !EnergyComparison`
  - `check_quality_equivalence(a bench.QualityObservation, b bench.QualityObservation, policy bench.QualityEquivalencePolicy, max_delta f64) !`
