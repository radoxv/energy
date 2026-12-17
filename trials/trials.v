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
import kernels
import kernels.stats
import math

// Explicit upper bounds preventing unbounded benchmark allocations.
pub const max_warmup_runs = 1000
pub const max_measured_runs = 10_000
pub const max_idle_runs = 1000
pub const max_pareto_candidates = 1_000_000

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
pub const err_basis_mismatch = 170116
pub const err_latency_stat_mismatch = 170117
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

// has_statistical_ci reports whether u carries a populated statistical confidence interval.
pub fn (u Uncertainty) has_statistical_ci() bool {
	return u.method != .unset
}

// has_instrumentation_uncertainty reports whether u carries a known finite relative
// instrumentation uncertainty (false when instrumentation_rel is NaN/unknown).
pub fn (u Uncertainty) has_instrumentation_uncertainty() bool {
	return math.is_finite(u.instrumentation_rel) && u.instrumentation_rel >= 0.0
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
	ci_estimator          analysis.EstimatorKind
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
	n := r.samples.len
	if dst.len < n {
		return errors.new_literal(err_invalid_input, .invalid_input, 'destination buffer too small')
	}
	for i := 0; i < n; i++ {
		dst[i] = if basis == .gross {
			r.samples[i].gross_j_per_unit
		} else {
			r.samples[i].net_j_per_unit
		}
	}
	return n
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
	qualities    []bench.QualityObservation
	valid        bool
}

// new_baseline constructs an independent owning EnergyBaseline from report and recorded_at.
pub fn new_baseline(report &EnergyReport, recorded_at clock.Timestamp) !EnergyBaseline {
	if report == unsafe { nil } || !report.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'invalid or uninitialized energy report')
	}
	if !recorded_at.is_valid() {
		return errors.new_literal(err_invalid_input, .invalid_input, 'invalid recorded_at timestamp')
	}
	n := report.samples.len
	mut gross := []f64{len: n, cap: n}
	unsafe { gross.flags.set(.noslices) }
	mut net := []f64{len: n, cap: n}
	unsafe { net.flags.set(.noslices) }
	mut quals := []bench.QualityObservation{len: n, cap: n}
	unsafe { quals.flags.set(.noslices) }
	mut ok := false
	defer {
		if !ok {
			unsafe {
				gross.free()
				net.free()
				quals.free()
			}
		}
	}
	mut gm := stats.new_moments(kernels.NanPolicy.reject)!
	mut nm := stats.new_moments(kernels.NanPolicy.reject)!
	for i := 0; i < n; i++ {
		g := report.samples[i].gross_j_per_unit
		nv := report.samples[i].net_j_per_unit
		gross[i] = g
		net[i] = nv
		quals[i] = report.samples[i].quality
		gm.add(g) or {
			errors.destroy_error(err)
			return errors.new_literal(err_analysis_failed, .invalid_input, 'gross baseline moments overflow')
		}
		nm.add(nv) or {
			errors.destroy_error(err)
			return errors.new_literal(err_analysis_failed, .invalid_input, 'net baseline moments overflow')
		}
	}
	mean_gross := gm.mean() or {
		errors.destroy_error(err)
		return errors.new_literal(err_analysis_failed, .invalid_input, 'gross baseline mean failed')
	}
	mean_net := nm.mean() or {
		errors.destroy_error(err)
		return errors.new_literal(err_analysis_failed, .invalid_input, 'net baseline mean failed')
	}
	ok = true
	return EnergyBaseline{
		name:              report.name
		domain:            report.domain
		unit:              report.unit
		recorded_at:       recorded_at
		reference_quality: report.reference_quality
		mean_gross_j:      mean_gross
		mean_net_j:        mean_net
		gross_series:      gross
		net_series:        net
		qualities:         quals
		valid:             true
	}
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
		b.qualities.free()
	}
	b.gross_series = []f64{}
	b.net_series = []f64{}
	b.qualities = []bench.QualityObservation{}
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
	match ac.decision_rule {
		.welch_and_threshold {
			if ac.estimator != .mean || ac.bootstrap_seed.is_valid() || ac.bootstrap_resamples != 0 {
				return errors.new_literal(err_invalid_config, .invalid_input, 'welch_and_threshold requires .mean estimator, unset bootstrap_seed, and bootstrap_resamples == 0')
			}
		}
		.mann_whitney_and_threshold {
			if ac.estimator != .median || ac.bootstrap_seed.is_valid()
				|| ac.bootstrap_resamples != 0 {
				return errors.new_literal(err_invalid_config, .invalid_input, 'mann_whitney_and_threshold requires .median estimator, unset bootstrap_seed, and bootstrap_resamples == 0')
			}
		}
		.bootstrap_ci_and_threshold, .conservative_all {
			if !ac.bootstrap_seed.is_valid() {
				return errors.new_literal(err_invalid_config, .invalid_input, 'analysis_cfg bootstrap_seed must be valid')
			}
			if ac.bootstrap_resamples < 100
				|| ac.bootstrap_resamples > analysis.max_bootstrap_resamples {
				return errors.new_literal(err_invalid_config, .invalid_input, 'analysis_cfg bootstrap_resamples must be 100..max_bootstrap_resamples')
			}
		}
		.unset {
			return errors.new_literal(err_invalid_config, .invalid_input, 'analysis_cfg decision_rule must be set')
		}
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

fn check_trial_context(ctx &bctx.Context) ! {
	if ctx == unsafe { nil } || !ctx.is_initialized() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized trial context')
	}
	ctx.check() or {
		code := errors.code_of(err)
		errors.destroy_error(err)
		if code == bctx.err_canceled {
			return errors.new_literal(err_canceled, .canceled, 'trial context canceled')
		}
		if code == bctx.err_deadline_exceeded {
			return errors.new_literal(err_deadline_exceeded, .timeout, 'trial context deadline exceeded')
		}
		return errors.new_literal(err_invalid_input, .invalid_input, 'trial context check failed')
	}
}

fn map_workload_error(err IError) IError {
	code := errors.code_of(err)
	errors.destroy_error(err)
	if code == bctx.err_canceled || code == err_canceled {
		return errors.new_literal(err_canceled, .canceled, 'trial workload canceled')
	}
	if code == bctx.err_deadline_exceeded || code == err_deadline_exceeded {
		return errors.new_literal(err_deadline_exceeded, .timeout, 'trial workload deadline exceeded')
	}
	return errors.new_literal(err_workload_failed, .unavailable, 'trial workload failed')
}

// check_quality_equivalence verifies that a and b satisfy policy and max_delta.
pub fn check_quality_equivalence(a bench.QualityObservation, b bench.QualityObservation, policy bench.QualityEquivalencePolicy, max_delta f64) ! {
	if policy == .unset || policy == .unchecked_acknowledged {
		return errors.new_literal(err_invalid_config, .invalid_input, 'quality_policy must enforce quality equivalence')
	}
	if !math.is_finite(max_delta) || max_delta < 0.0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'max_delta must be finite and >= 0')
	}
	if !a.checked || !a.passed || !b.checked || !b.passed {
		return errors.new_literal(err_quality_mismatch, .conflict, 'both quality observations must be checked and passed')
	}
	match policy {
		.require_both_passed {
			validate_quality_observation_payload(a)!
			validate_quality_observation_payload(b)!
		}
		.require_digest_match {
			validate_quality_observation_payload(a)!
			validate_quality_observation_payload(b)!
			if !a.has_digest || !b.has_digest || a.output_digest != b.output_digest {
				return errors.new_literal(err_quality_mismatch, .conflict, 'quality output_digest mismatch')
			}
		}
		.require_score_within_tol {
			if !a.has_score || !b.has_score || !math.is_finite(a.score) || !math.is_finite(b.score) {
				return errors.new_literal(err_quality_mismatch, .conflict, 'quality score missing or non-finite')
			}
			diff := math.abs(a.score - b.score)
			if !math.is_finite(diff) || diff > max_delta {
				return errors.new_literal(err_quality_mismatch, .conflict, 'quality score delta exceeds max_delta')
			}
		}
		.unset, .unchecked_acknowledged {
			return errors.new_literal(err_invalid_config, .invalid_input, 'quality_policy must enforce quality equivalence')
		}
	}
}

// run_trial executes warmup, optional idle calibration, and measured energy trial
// runs under ctx, verifying positive denominators and passing quality on every run.
pub fn run_trial(ctx &bctx.Context, mut meter energy.Meter, cfg TrialConfig) !EnergyReport {
	cfg.validate()!
	check_trial_context(ctx)!
	if !meter.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized energy meter')
	}
	if !meter.domain().equals(cfg.scope_domain) {
		return errors.new_literal(err_domain_mismatch, .invalid_input, 'meter domain does not match trial scope_domain')
	}

	for _ in 0 .. cfg.warmup_runs {
		check_trial_context(ctx)!
		_ = cfg.workload_fn(ctx, cfg.user_data) or { return map_workload_error(err) }
	}

	mut is_direct := true
	mut idle_watts := 0.0
	mut delta_policy := energy.IdlePolicy.gross_no_idle_subtraction
	match cfg.idle_policy {
		.none_gross {
			idle_watts = 0.0
			delta_policy = .gross_no_idle_subtraction
		}
		.explicit_idle_watts {
			idle_watts = cfg.explicit_idle_watts
			delta_policy = .net_subtract_idle_clamped
		}
		.measured_idle_window {
			mut idle_moments := stats.new_moments(kernels.NanPolicy.reject)!
			zero_p := energy.new_power_watts(0.0)!
			for _ in 0 .. cfg.idle_runs {
				check_trial_context(ctx)!
				ir0 := meter.read() or {
					errors.destroy_error(err)
					return errors.new_literal(err_meter_failed, .unavailable, 'idle calibration meter read failed')
				}
				ir1 := meter.read() or {
					errors.destroy_error(err)
					return errors.new_literal(err_meter_failed, .unavailable, 'idle calibration meter read failed')
				}
				if ir0.quality == .model_estimated || ir1.quality == .model_estimated {
					if cfg.meter_quality_policy == .require_direct {
						return errors.new_literal(err_meter_not_direct, .unsupported, 'model_estimated meter reading rejected by require_direct policy')
					}
					is_direct = false
				}
				ies := energy.measure_delta(ir0, ir1, zero_p, 0.0, .gross_no_idle_subtraction) or {
					errors.destroy_error(err)
					return errors.new_literal(err_meter_failed, .unavailable, 'idle calibration measure_delta failed')
				}
				ip := ies.gross_average_power() or {
					errors.destroy_error(err)
					return errors.new_literal(err_meter_failed, .unavailable, 'idle calibration average power failed')
				}
				idle_moments.add(ip.watts()) or {
					errors.destroy_error(err)
					return errors.new_literal(err_analysis_failed, .invalid_input, 'idle calibration moments overflow')
				}
			}
			idle_watts = idle_moments.mean() or {
				errors.destroy_error(err)
				return errors.new_literal(err_analysis_failed, .invalid_input, 'idle calibration mean failed')
			}
			delta_policy = .net_subtract_idle_clamped
		}
		.unset {
			return errors.new_literal(err_invalid_config, .invalid_input, 'idle_policy must be set')
		}
	}
	idle_power := energy.new_power_watts(idle_watts)!

	mut samples := []TrialSample{cap: cfg.measured_runs}
	unsafe { samples.flags.set(.noslices) }
	mut gross_series := []f64{cap: cfg.measured_runs}
	unsafe { gross_series.flags.set(.noslices) }
	mut net_series := []f64{cap: cfg.measured_runs}
	unsafe { net_series.flags.set(.noslices) }
	mut ok := false
	defer {
		unsafe {
			gross_series.free()
			net_series.free()
			if !ok {
				samples.free()
			}
		}
	}

	mut power_moments := stats.new_moments(kernels.NanPolicy.reject)!
	mut max_gross_unc_rel := 0.0
	mut max_net_unc_rel := 0.0
	mut has_nan_net_unc := false
	mut ref_quality := bench.QualityObservation{}

	for i := 0; i < cfg.measured_runs; i++ {
		check_trial_context(ctx)!
		r0 := meter.read() or {
			errors.destroy_error(err)
			return errors.new_literal(err_meter_failed, .unavailable, 'trial meter start read failed')
		}
		work := cfg.workload_fn(ctx, cfg.user_data) or { return map_workload_error(err) }
		r1 := meter.read() or {
			errors.destroy_error(err)
			return errors.new_literal(err_meter_failed, .unavailable, 'trial meter end read failed')
		}
		if work == 0 {
			return errors.new_literal(err_invalid_denominator, .invalid_input, 'workload returned 0 functional units')
		}
		if cfg.meter_quality_policy == .require_direct
			&& (r0.quality == .model_estimated || r1.quality == .model_estimated) {
			return errors.new_literal(err_meter_not_direct, .unsupported, 'model_estimated meter reading rejected by require_direct policy')
		}
		es := energy.measure_delta(r0, r1, idle_power, cfg.idle_uncertainty_rel, delta_policy) or {
			errors.destroy_error(err)
			return errors.new_literal(err_meter_failed, .unavailable, 'trial measure_delta failed')
		}
		avg_p := es.average_power() or {
			errors.destroy_error(err)
			return errors.new_literal(err_meter_failed, .unavailable, 'trial average_power failed')
		}
		q := cfg.quality_fn(cfg.user_data) or {
			errors.destroy_error(err)
			return errors.new_literal(err_quality_failed, .conflict, 'trial quality callback failed')
		}
		if !q.checked || !q.passed {
			return errors.new_literal(err_quality_failed, .conflict, 'trial quality check failed')
		}
		validate_quality_observation_payload(q)!
		gross_j := es.gross_energy.joules()
		net_j := es.net_energy.joules()
		gross_jpu := gross_j / f64(work)
		net_jpu := net_j / f64(work)
		if !math.is_finite(gross_jpu) || !math.is_finite(net_jpu) {
			return errors.new_literal(err_analysis_failed, .invalid_input, 'non-finite J/unit')
		}
		avg_w := avg_p.watts()
		power_moments.add(avg_w) or {
			errors.destroy_error(err)
			return errors.new_literal(err_analysis_failed, .invalid_input, 'trial power moments overflow')
		}
		if es.quality != .direct_calibrated && es.quality != .direct_uncalibrated {
			is_direct = false
		}
		gross_u := if r0.uncertainty_rel > r1.uncertainty_rel {
			r0.uncertainty_rel
		} else {
			r1.uncertainty_rel
		}
		if gross_u > max_gross_unc_rel {
			max_gross_unc_rel = gross_u
		}
		if math.is_nan(es.uncertainty_rel) {
			has_nan_net_unc = true
		} else if !has_nan_net_unc && es.uncertainty_rel > max_net_unc_rel {
			max_net_unc_rel = es.uncertainty_rel
		}
		if i == 0 {
			ref_quality = q
		}
		samples << TrialSample{
			gross_joules:     gross_j
			net_joules:       net_j
			duration_ns:      es.duration_ns
			avg_power_watts:  avg_w
			verified_work:    work
			gross_j_per_unit: gross_jpu
			net_j_per_unit:   net_jpu
			quality:          q
			meter_quality:    es.quality
		}
		gross_series << gross_jpu
		net_series << net_jpu
	}

	gross_ci := analysis.confidence_interval(gross_series, cfg.ci_level, cfg.ci_estimator,
		cfg.ci_method, cfg.ci_seed, cfg.ci_resamples) or {
		errors.destroy_error(err)
		return errors.new_literal(err_analysis_failed, .invalid_input, 'gross confidence interval failed')
	}
	net_ci := analysis.confidence_interval(net_series, cfg.ci_level, cfg.ci_estimator,
		cfg.ci_method, cfg.ci_seed, cfg.ci_resamples) or {
		errors.destroy_error(err)
		return errors.new_literal(err_analysis_failed, .invalid_input, 'net confidence interval failed')
	}
	mean_power := power_moments.mean() or {
		errors.destroy_error(err)
		return errors.new_literal(err_analysis_failed, .invalid_input, 'mean power calculation failed')
	}
	net_unc_rel := if has_nan_net_unc { math.nan() } else { max_net_unc_rel }

	ok = true
	return EnergyReport{
		name:                  cfg.name
		domain:                cfg.scope_domain
		unit:                  cfg.unit
		idle_power_watts:      idle_watts
		idle_policy:           cfg.idle_policy
		warmup_runs:           cfg.warmup_runs
		ci_estimator:          cfg.ci_estimator
		gross_j_per_unit:      Uncertainty{
			estimate:            gross_ci.estimate
			lower:               gross_ci.lower
			upper:               gross_ci.upper
			confidence_level:    gross_ci.confidence_level
			method:              gross_ci.method
			instrumentation_rel: max_gross_unc_rel
		}
		net_j_per_unit:        Uncertainty{
			estimate:            net_ci.estimate
			lower:               net_ci.lower
			upper:               net_ci.upper
			confidence_level:    net_ci.confidence_level
			method:              net_ci.method
			instrumentation_rel: net_unc_rel
		}
		mean_power_watts:      mean_power
		quality_all_passed:    true
		reference_quality:     ref_quality
		is_direct_measurement: is_direct
		samples:               samples
		valid:                 true
	}
}

// compare_baseline compares candidate against base only after proving unit,
// domain (when required), and quality equivalence.
pub fn compare_baseline(base &EnergyBaseline, candidate &EnergyReport, cfg BaselineCompareConfig) !EnergyComparison {
	cfg.validate()!
	if base == unsafe { nil } || !base.is_valid() || candidate == unsafe { nil }
		|| !candidate.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'invalid or uninitialized baseline or candidate report')
	}
	if !base.unit.compatible_with(candidate.unit) {
		return errors.new_literal(err_unit_mismatch, .invalid_input, 'baseline and candidate functional units are incompatible')
	}
	domain_matched := base.domain.equals(candidate.domain)
	if cfg.domain_match_policy == .require_same_domain && !domain_matched {
		return errors.new_literal(err_domain_mismatch, .invalid_input, 'baseline and candidate energy domains do not match')
	}
	check_quality_equivalence(base.reference_quality, candidate.reference_quality, cfg.quality_policy,
		cfg.max_quality_delta)!
	for q in base.qualities {
		check_quality_equivalence(base.reference_quality, q, cfg.quality_policy, cfg.max_quality_delta)!
	}
	for s in candidate.samples {
		check_quality_equivalence(base.reference_quality, s.quality, cfg.quality_policy,
			cfg.max_quality_delta)!
	}

	if cfg.analysis_cfg.decision_rule == .bootstrap_ci_and_threshold
		|| cfg.analysis_cfg.decision_rule == .conservative_all {
		total_samples := u64(base.sample_count()) + u64(candidate.sample_count())
		if u64(cfg.analysis_cfg.bootstrap_resamples) > analysis.max_bootstrap_work / total_samples {
			return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'combined bootstrap work exceeds analysis.max_bootstrap_work')
		}
	}

	cand_n := candidate.sample_count()
	mut cand_series := []f64{len: cand_n, cap: cand_n}
	unsafe { cand_series.flags.set(.noslices) }
	defer {
		unsafe { cand_series.free() }
	}
	candidate.copy_j_per_unit_into(mut cand_series, cfg.energy_basis)!
	base_series := if cfg.energy_basis == .gross { base.gross_series } else { base.net_series }

	st := analysis.compare_samples(base_series, cand_series, cfg.analysis_cfg) or {
		errors.destroy_error(err)
		return errors.new_literal(err_analysis_failed, .invalid_input, 'baseline statistical comparison failed')
	}
	energy_ratio := if st.baseline_estimate > 0.0 {
		st.candidate_estimate / st.baseline_estimate
	} else {
		math.nan()
	}
	return EnergyComparison{
		stats:                st
		quality_equivalent:   true
		domain_matched:       domain_matched
		unit_matched:         true
		baseline_j_per_unit:  st.baseline_estimate
		candidate_j_per_unit: st.candidate_estimate
		energy_ratio:         energy_ratio
	}
}
