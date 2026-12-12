// Module trials implements V6 surface energy.bench (P1): quality-equivalent
// workload energy benchmarking (J/op, J/task) over radoxv/bench FunctionalUnit,
// QualityObservation, and bench.analysis confidence intervals and comparisons.
// Named energy.trials to avoid shadowing radoxv/bench and vlib/benchmark.
module trials

import base.clock
import base.context as bctx
import base.errors
import bench
import bench.analysis
import check
import energy
import math

// Explicit upper bounds preventing unbounded benchmark allocations.
pub const max_warmup_runs = 1000
pub const max_measured_runs = 10_000
pub const max_idle_runs = 1000

// Local stable error codes for module energy.trials (170100..170199).
pub const err_invalid_config = 170101
pub const err_uninitialized = 170102
pub const err_invalid_input = 170103
pub const err_canceled = 170104
pub const err_deadline_exceeded = 170105
pub const err_invalid_denominator = 170106
pub const err_quality_failed = 170107
pub const err_quality_mismatch = 170108
pub const err_unit_mismatch = 170109
pub const err_domain_mismatch = 170110
pub const err_meter_not_direct = 170111
pub const err_workload_failed = 170112
pub const err_meter_failed = 170113
pub const err_analysis_failed = 170114
pub const err_limit_exceeded = 170115
pub const err_not_implemented = 170199

// TrialWorkloadFn runs one workload batch and returns the verified functional
// unit count produced (must be > 0). Zero-boxing callback; user_data is last.
pub type TrialWorkloadFn = fn (&bctx.Context, voidptr) !u64

// TrialQualityFn verifies output quality/SLO equivalence for a completed workload batch.
// Zero-boxing callback.
pub type TrialQualityFn = fn (voidptr) !bench.QualityObservation

// IdleCalibrationPolicy controls how idle baseline power is established for a trial.
// Zero value .unset fails closed.
pub enum IdleCalibrationPolicy {
	unset
	none_gross
	explicit_idle_watts
	measured_idle_window
}

// MeterQualityPolicy controls whether model_estimated meter samples are permitted in a trial.
// Zero value .unset fails closed (no permissive default).
pub enum MeterQualityPolicy {
	unset
	require_direct
	allow_estimated
}

// DomainMatchPolicy controls whether baseline comparison requires identical energy.Domain.
// Zero value .unset fails closed.
pub enum DomainMatchPolicy {
	unset
	require_same_domain
	allow_different_domain
}

// EnergyBasis selects whether baseline comparison or copy_j_per_unit_into operates on
// gross or net (idle-subtracted) J/unit. Zero value .unset fails closed.
pub enum EnergyBasis {
	unset
	gross
	net
}

// TrialConfig configures an energy benchmark trial with explicit warmup, idle
// calibration, meter provenance policy, quality verification, and statistical CI method
// aligned with pinned bench.analysis constraints.
pub struct TrialConfig {
pub:
	name                 bench.Label
	scope_domain         energy.Domain
	unit                 bench.FunctionalUnit
	warmup_runs          int
	measured_runs        int
	idle_policy          IdleCalibrationPolicy
	explicit_idle_watts  f64
	idle_runs            int
	idle_uncertainty_rel f64
	meter_quality_policy MeterQualityPolicy
	ci_level             f64
	ci_method            analysis.CiMethod
	ci_estimator         analysis.EstimatorKind
	ci_seed              check.Seed
	ci_resamples         int
	workload_fn          TrialWorkloadFn = unsafe { nil }
	quality_fn           TrialQualityFn  = unsafe { nil }
	user_data            voidptr
}

// validate checks every TrialConfig invariant fail-closed against pinned bench.analysis
// constraints before running any workload.
pub fn (c TrialConfig) validate() ! {
	if c.name.is_empty() {
		return errors.new_literal(err_invalid_config, .invalid_input, 'trial name must not be empty')
	}
	if !c.scope_domain.is_valid() {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid trial scope_domain')
	}
	if !c.unit.is_valid() {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid trial functional unit')
	}
	if c.warmup_runs < 0 || c.warmup_runs > max_warmup_runs {
		return errors.new_literal(err_invalid_config, .invalid_input, 'warmup_runs out of bounds')
	}
	if c.measured_runs < 2 || c.measured_runs > max_measured_runs {
		return errors.new_literal(err_invalid_config, .invalid_input, 'measured_runs must be 2..max_measured_runs')
	}
	if c.meter_quality_policy == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'meter_quality_policy must be set')
	}
	match c.idle_policy {
		.unset {
			return errors.new_literal(err_invalid_config, .invalid_input, 'idle_policy must be set')
		}
		.none_gross {
			if !math.is_finite(c.explicit_idle_watts) || c.explicit_idle_watts != 0.0
				|| c.idle_runs != 0 {
				return errors.new_literal(err_invalid_config, .invalid_input, 'none_gross forbids idle watts or idle_runs')
			}
		}
		.explicit_idle_watts {
			if !math.is_finite(c.explicit_idle_watts) || c.explicit_idle_watts < 0.0 {
				return errors.new_literal(err_invalid_config, .invalid_input, 'explicit_idle_watts must be finite and >= 0')
			}
			if c.idle_runs != 0 {
				return errors.new_literal(err_invalid_config, .invalid_input, 'explicit_idle_watts requires idle_runs == 0')
			}
		}
		.measured_idle_window {
			if !math.is_finite(c.explicit_idle_watts) || c.explicit_idle_watts != 0.0 {
				return errors.new_literal(err_invalid_config, .invalid_input, 'measured_idle_window requires explicit_idle_watts == 0')
			}
			if c.idle_runs < 1 || c.idle_runs > max_idle_runs {
				return errors.new_literal(err_invalid_config, .invalid_input, 'measured_idle_window requires idle_runs 1..max_idle_runs')
			}
		}
	}
	if !math.is_finite(c.idle_uncertainty_rel) || c.idle_uncertainty_rel < 0.0
		|| c.idle_uncertainty_rel > 1.0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'idle_uncertainty_rel must be in [0, 1]')
	}
	if !math.is_finite(c.ci_level) || c.ci_level <= 0.5 || c.ci_level >= 1.0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'ci_level must be in (0.5, 1.0)')
	}
	if c.ci_method == .unset || c.ci_estimator == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'ci_method and ci_estimator must be set')
	}
	if c.ci_method == .student_t {
		if c.ci_estimator != .mean || c.ci_seed.is_valid() || c.ci_resamples != 0 {
			return errors.new_literal(err_invalid_config, .invalid_input, 'student_t requires .mean estimator, unset seed, and ci_resamples == 0')
		}
	} else if c.ci_method == .bootstrap_percentile {
		if !c.ci_seed.is_valid() {
			return errors.new_literal(err_invalid_config, .invalid_input, 'bootstrap_percentile requires a valid ci_seed')
		}
		if c.ci_resamples < 100 || c.ci_resamples > analysis.max_bootstrap_resamples {
			return errors.new_literal(err_invalid_config, .invalid_input, 'ci_resamples must be 100..max_bootstrap_resamples')
		}
		if u64(c.measured_runs) > analysis.max_bootstrap_work / u64(c.ci_resamples) {
			return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'bootstrap work exceeds analysis.max_bootstrap_work')
		}
	}
	if c.workload_fn == unsafe { nil } || c.quality_fn == unsafe { nil } {
		return errors.new_literal(err_invalid_config, .invalid_input, 'workload_fn and quality_fn must not be nil')
	}
}

// Uncertainty pairs a statistical confidence interval with explicit instrumentation
// calibration uncertainty (never conflating repeatability noise with calibration error).
pub struct Uncertainty {
pub:
	estimate            f64
	lower               f64
	upper               f64
	confidence_level    f64
	method              analysis.CiMethod
	instrumentation_rel f64
}

// TrialSample records one measured trial repetition with verified work denominator
// and quality observation.
pub struct TrialSample {
pub:
	gross_joules     f64
	net_joules       f64
	duration_ns      u64
	avg_power_watts  f64
	verified_work    u64
	gross_j_per_unit f64
	net_j_per_unit   f64
	quality          bench.QualityObservation
	meter_quality    energy.MeasurementQuality
}

// EnergyReport owns all measured TrialSamples and summary statistics for a trial.
// Single owner; call destroy() idempotently under -gc none.
pub struct EnergyReport {
pub:
	name                  bench.Label
	domain                energy.Domain
	unit                  bench.FunctionalUnit
	idle_power_watts      f64
	idle_policy           IdleCalibrationPolicy
	warmup_runs           int
	gross_j_per_unit      Uncertainty
	net_j_per_unit        Uncertainty
	mean_power_watts      f64
	quality_all_passed    bool
	reference_quality     bench.QualityObservation
	is_direct_measurement bool
mut:
	samples []TrialSample
	valid   bool
}

// is_valid reports whether r is a live initialized EnergyReport.
pub fn (r &EnergyReport) is_valid() bool {
	return r.valid && r.samples.len > 0
}

// sample_count returns the number of measured TrialSamples in r.
pub fn (r &EnergyReport) sample_count() int {
	return r.samples.len
}

// sample_at returns the TrialSample at index, or none if out of range.
pub fn (r &EnergyReport) sample_at(index int) ?TrialSample {
	if !r.valid || index < 0 || index >= r.samples.len {
		return none
	}
	return r.samples[index]
}

// copy_j_per_unit_into copies per-sample J/unit values into caller-provided dst
// according to explicit basis (.gross or .net).
pub fn (r &EnergyReport) copy_j_per_unit_into(mut dst []f64, basis EnergyBasis) !int {
	if !r.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized energy report')
	}
	if basis == .unset {
		return errors.new_literal(err_invalid_input, .invalid_input, 'energy basis must be set')
	}
	_ = dst
	return errors.new_literal(err_not_implemented, .unsupported, 'not implemented')
}

// destroy releases owned sample storage idempotently under -gc none.
pub fn (mut r EnergyReport) destroy() {
	if !r.valid {
		return
	}
	r.valid = false
	unsafe { r.samples.free() }
	r.samples = []TrialSample{}
}

// EnergyBaseline stores a verified EnergyReport snapshot with timestamp and quality
// reference for quality-equivalent regression checks. Single owner; call destroy().
pub struct EnergyBaseline {
pub:
	name              bench.Label
	domain            energy.Domain
	unit              bench.FunctionalUnit
	recorded_at       clock.Timestamp
	reference_quality bench.QualityObservation
	mean_gross_j      f64
	mean_net_j        f64
mut:
	gross_series []f64
	net_series   []f64
	valid        bool
}

// new_baseline constructs an independent owning EnergyBaseline from report and recorded_at.
pub fn new_baseline(report &EnergyReport, recorded_at clock.Timestamp) !EnergyBaseline {
	_ = report
	_ = recorded_at
	return errors.new_literal(err_not_implemented, .unsupported, 'not implemented')
}

// is_valid reports whether b is a live initialized EnergyBaseline.
pub fn (b &EnergyBaseline) is_valid() bool {
	return b.valid && b.net_series.len > 0
}

// sample_count returns the number of stored baseline samples.
pub fn (b &EnergyBaseline) sample_count() int {
	return b.net_series.len
}

// destroy releases owned series buffers idempotently under -gc none.
pub fn (mut b EnergyBaseline) destroy() {
	if !b.valid {
		return
	}
	b.valid = false
	unsafe {
		b.gross_series.free()
		b.net_series.free()
	}
	b.gross_series = []f64{}
	b.net_series = []f64{}
}

// BaselineCompareConfig configures quality-equivalent statistical comparison
// between an EnergyBaseline and a candidate EnergyReport.
pub struct BaselineCompareConfig {
pub:
	analysis_cfg        analysis.CompareConfig
	quality_policy      bench.QualityEquivalencePolicy
	max_quality_delta   f64
	energy_basis        EnergyBasis
	domain_match_policy DomainMatchPolicy
}

// validate verifies BaselineCompareConfig fail-closed, rejecting unchecked quality
// comparisons and higher_is_better direction on J/unit energy cost metrics.
pub fn (c BaselineCompareConfig) validate() ! {
	if c.quality_policy == .unset || c.quality_policy == .unchecked_acknowledged {
		return errors.new_literal(err_invalid_config, .invalid_input, 'quality_policy must enforce quality equivalence')
	}
	if !math.is_finite(c.max_quality_delta) || c.max_quality_delta < 0.0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'max_quality_delta must be finite and >= 0')
	}
	if c.energy_basis == .unset || c.domain_match_policy == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'energy_basis and domain_match_policy must be set')
	}
	ac := c.analysis_cfg
	if ac.direction != .lower_is_better {
		return errors.new_literal(err_invalid_config, .invalid_input, 'energy comparison requires direction == .lower_is_better')
	}
	if ac.estimator == .unset || ac.decision_rule == .unset || ac.quantile_method == .unset
		|| ac.outlier_policy == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'analysis_cfg policies must be set')
	}
	if !math.is_finite(ac.alpha) || ac.alpha <= 0.0 || ac.alpha >= 0.5 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'analysis_cfg alpha must be in (0, 0.5)')
	}
	if !math.is_finite(ac.min_effect_ratio) || ac.min_effect_ratio < 0.0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'analysis_cfg min_effect_ratio must be finite and >= 0')
	}
	if ac.min_samples < 2 || ac.min_samples > max_measured_runs {
		return errors.new_literal(err_invalid_config, .invalid_input, 'analysis_cfg min_samples must be 2..max_measured_runs')
	}
	if !ac.bootstrap_seed.is_valid() {
		return errors.new_literal(err_invalid_config, .invalid_input, 'analysis_cfg bootstrap_seed must be valid')
	}
	if ac.bootstrap_resamples < 100 || ac.bootstrap_resamples > analysis.max_bootstrap_resamples {
		return errors.new_literal(err_invalid_config, .invalid_input, 'analysis_cfg bootstrap_resamples must be 100..max_bootstrap_resamples')
	}
}

// EnergyComparison captures the quality-gated statistical comparison result.
pub struct EnergyComparison {
pub:
	stats                analysis.ComparisonStats
	quality_equivalent   bool
	domain_matched       bool
	unit_matched         bool
	baseline_j_per_unit  f64
	candidate_j_per_unit f64
	energy_ratio         f64
}

// check_quality_equivalence verifies that a and b satisfy policy and max_delta.
pub fn check_quality_equivalence(a bench.QualityObservation, b bench.QualityObservation, policy bench.QualityEquivalencePolicy, max_delta f64) ! {
	_ = a
	_ = b
	_ = policy
	_ = max_delta
	return errors.new_literal(err_not_implemented, .unsupported, 'not implemented')
}

// run_trial executes warmup, optional idle calibration, and measured energy trial
// runs under ctx, verifying positive denominators and passing quality on every run.
pub fn run_trial(ctx &bctx.Context, mut meter energy.Meter, cfg TrialConfig) !EnergyReport {
	cfg.validate()!
	_ = ctx
	_ = meter
	return errors.new_literal(err_not_implemented, .unsupported, 'not implemented')
}

// compare_baseline compares candidate against base only after proving unit,
// domain (when required), and quality equivalence.
pub fn compare_baseline(base &EnergyBaseline, candidate &EnergyReport, cfg BaselineCompareConfig) !EnergyComparison {
	cfg.validate()!
	_ = base
	_ = candidate
	return errors.new_literal(err_not_implemented, .unsupported, 'not implemented')
}
