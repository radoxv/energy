module trials

import base.errors
import bench
import bench.analysis
import energy
import kernels
import kernels.stats
import math

const pareto_sort_insertion_run = 16

struct ParetoSortKey {
	lat      f64
	jpu      f64
	orig_idx int
}

// LatencyStatistic selects which summary statistic of per-unit trial latency
// (duration_ns / verified_work, in ns/unit) defines the latency axis of a 2D
// Pareto frontier. Quantile variants (.median_ns_per_unit, .p95_ns_per_unit,
// .p99_ns_per_unit) use empirical Hyndman-Fan type-7 linear interpolation
// (bench.analysis.QuantileMethod.linear_r7) over the trial's measured samples;
// on small sample counts p95/p99 interpolate near the sample maximum.
// Zero value .unset fails closed.
pub enum LatencyStatistic {
	unset
	mean_ns_per_unit
	median_ns_per_unit
	p95_ns_per_unit
	p99_ns_per_unit
	max_ns_per_unit
}

// ParetoDuplicatePolicy controls how exact duplicate non-dominated points
// (identical normalized latency_ns and j_per_unit point estimates) are handled.
// Zero value .unset fails closed.
pub enum ParetoDuplicatePolicy {
	unset
	keep_all
	keep_first_by_index
}

// ParetoQualityGatePolicy selects the quality requirement applied to each
// candidate before 2D Pareto dominance evaluation. Zero value .unset fails closed.
pub enum ParetoQualityGatePolicy {
	unset
	require_passed
	require_min_score
	require_equivalent_to_reference
}

// ParetoQualityFilterAction controls whether candidates failing the configured
// quality gate are excluded from competing on the frontier or cause fail-closed
// rejection. Zero value .unset fails closed.
pub enum ParetoQualityFilterAction {
	unset
	exclude_ineligible
	reject_ineligible
}

// ParetoCandidate describes one workload candidate for 2D Pareto frontier
// extraction over point estimates (latency_ns, j_per_unit). Provenance fields
// (domain, unit, energy_basis, energy_estimator, latency_stat, quality,
// is_direct_measurement) and statistical/instrumentation Uncertainty are
// carried explicitly so gross/net bases, estimators, units, and latency
// statistics are never conflated.
// When extracted from a multi-repetition EnergyReport with per-repetition
// quality scores, has_quality_score_range is true, quality.score stores the
// minimum repetition score, and quality_score_max stores the maximum repetition
// score so both one-sided (.require_min_score) and two-sided
// (.require_score_within_tol) quality gates evaluate exact worst-case bounds
// across every repetition.
pub struct ParetoCandidate {
pub:
	name                    bench.Label
	domain                  energy.Domain
	unit                    bench.FunctionalUnit
	energy_basis            EnergyBasis
	energy_estimator        analysis.EstimatorKind
	latency_stat            LatencyStatistic
	latency_ns              f64
	j_per_unit              f64
	energy_uncertainty      Uncertainty
	quality                 bench.QualityObservation
	has_quality_score_range bool
	quality_score_max       f64
	is_direct_measurement   bool
}

// ParetoConfig configures fail-closed 2D Pareto frontier extraction over
// (latency_ns, j_per_unit) point estimates. Every policy enum must be set
// explicitly; zero values (.unset) fail closed.
pub struct ParetoConfig {
pub:
	energy_basis          EnergyBasis
	energy_estimator      analysis.EstimatorKind
	latency_stat          LatencyStatistic
	unit                  bench.FunctionalUnit
	domain_match_policy   DomainMatchPolicy
	required_domain       energy.Domain
	meter_quality_policy  MeterQualityPolicy
	quality_gate_policy   ParetoQualityGatePolicy
	quality_filter_action ParetoQualityFilterAction
	min_quality_score     f64
	reference_quality     bench.QualityObservation
	equivalence_policy    bench.QualityEquivalencePolicy
	max_quality_delta     f64
	duplicate_policy      ParetoDuplicatePolicy
}

// ParetoPoint is a single non-dominated candidate on the 2D Pareto frontier,
// preserving its 0-based input index (orig_idx), normalized point estimates
// (latency_ns, j_per_unit), provenance, quality observation (with optional
// repetition score range), and separate statistical/instrumentation Uncertainty
// (value-preserving with -0.0 normalized to +0.0, and unknown NaN
// instrumentation_rel preserved as NaN).
pub struct ParetoPoint {
pub:
	orig_idx                int
	name                    bench.Label
	domain                  energy.Domain
	unit                    bench.FunctionalUnit
	energy_basis            EnergyBasis
	energy_estimator        analysis.EstimatorKind
	latency_stat            LatencyStatistic
	latency_ns              f64
	j_per_unit              f64
	energy_uncertainty      Uncertainty
	quality                 bench.QualityObservation
	has_quality_score_range bool
	quality_score_max       f64
	is_direct_measurement   bool
}

// ParetoFrontier owns the ordered non-dominated 2D Pareto points returned by
// pareto_frontier_2d, sorted deterministically by (latency_ns ASC,
// j_per_unit ASC, orig_idx ASC). Dominance is evaluated strictly on point
// estimates (avoiding non-transitive epsilon comparators); statistical and
// instrumentation Uncertainty values are carried separately on each point.
// all_direct_measurements is true iff points.len > 0 and every surviving
// frontier point has is_direct_measurement == true (false for empty frontiers).
// Single owner; call destroy() idempotently under -gc none.
pub struct ParetoFrontier {
pub:
	energy_basis            EnergyBasis
	energy_estimator        analysis.EstimatorKind
	latency_stat            LatencyStatistic
	unit                    bench.FunctionalUnit
	duplicate_policy        ParetoDuplicatePolicy
	input_count             int
	evaluated_count         int
	excluded_by_quality     int
	dominated_count         int
	deduplicated_count      int
	all_direct_measurements bool
mut:
	points []ParetoPoint
	valid  bool
}

fn norm_zero_f64(x f64) f64 {
	return if x == 0.0 { 0.0 } else { x }
}

fn validate_quality_observation_payload(q bench.QualityObservation) ! {
	if !math.is_finite(q.score) {
		return errors.new_literal(err_invalid_input, .invalid_input, 'quality score payload must be finite')
	}
	if !q.has_score && q.score != 0.0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'absent quality score must have canonical 0.0 payload')
	}
}

fn is_zero_quality_observation(q bench.QualityObservation) bool {
	return !q.checked && !q.passed && !q.has_digest && q.output_digest == 0 && !q.has_score
		&& math.is_finite(q.score) && q.score == 0.0
}

fn canonicalize_uncertainty(u Uncertainty, norm_j f64) Uncertainty {
	if u.method == .unset {
		return Uncertainty{
			estimate:            0.0
			lower:               0.0
			upper:               0.0
			confidence_level:    0.0
			method:              .unset
			instrumentation_rel: if math.is_nan(u.instrumentation_rel) {
				u.instrumentation_rel
			} else {
				norm_zero_f64(u.instrumentation_rel)
			}
		}
	}
	return Uncertainty{
		estimate:            norm_j
		lower:               norm_zero_f64(u.lower)
		upper:               norm_zero_f64(u.upper)
		confidence_level:    norm_zero_f64(u.confidence_level)
		method:              u.method
		instrumentation_rel: if math.is_nan(u.instrumentation_rel) {
			u.instrumentation_rel
		} else {
			norm_zero_f64(u.instrumentation_rel)
		}
	}
}

fn canonicalize_quality(q bench.QualityObservation) bench.QualityObservation {
	return bench.QualityObservation{
		checked:       q.checked
		passed:        q.passed
		output_digest: q.output_digest
		has_digest:    q.has_digest
		score:         if q.has_score { norm_zero_f64(q.score) } else { 0.0 }
		has_score:     q.has_score
	}
}

fn validate_pareto_uncertainty(u Uncertainty, j_per_unit f64) ! {
	if !math.is_nan(u.instrumentation_rel) {
		if !math.is_finite(u.instrumentation_rel) || u.instrumentation_rel < 0.0 {
			return errors.new_literal(err_invalid_input, .invalid_input, 'instrumentation_rel must be NaN (unknown) or finite >= 0')
		}
	}
	if u.method == .unset {
		if !math.is_finite(u.estimate) || u.estimate != 0.0 || !math.is_finite(u.lower)
			|| u.lower != 0.0 || !math.is_finite(u.upper) || u.upper != 0.0
			|| !math.is_finite(u.confidence_level) || u.confidence_level != 0.0 {
			return errors.new_literal(err_invalid_input, .invalid_input, 'unset uncertainty method requires zero CI fields')
		}
		return
	}
	if !math.is_finite(u.estimate) || u.estimate < 0.0 || !math.is_finite(u.lower)
		|| !math.is_finite(u.upper) || u.lower > u.upper {
		return errors.new_literal(err_invalid_input, .invalid_input, 'invalid energy uncertainty interval')
	}
	if !math.is_finite(u.confidence_level) || u.confidence_level <= 0.5 || u.confidence_level >= 1.0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'uncertainty confidence_level must be in (0.5, 1.0)')
	}
	if math.f64_bits(norm_zero_f64(u.estimate)) != math.f64_bits(norm_zero_f64(j_per_unit)) {
		return errors.new_literal(err_invalid_input, .invalid_input, 'energy_uncertainty.estimate must match j_per_unit')
	}
}

fn validate_candidate_ref(c &ParetoCandidate) ! {
	if c.name.is_empty() {
		return errors.new_literal(err_invalid_input, .invalid_input, 'pareto candidate name must not be empty')
	}
	if !c.domain.is_valid() {
		return errors.new_literal(err_invalid_input, .invalid_input, 'invalid pareto candidate domain')
	}
	if !c.unit.is_valid() {
		return errors.new_literal(err_invalid_input, .invalid_input, 'invalid pareto candidate functional unit')
	}
	if c.energy_basis == .unset {
		return errors.new_literal(err_invalid_input, .invalid_input, 'pareto candidate energy_basis must be set')
	}
	if c.energy_estimator == .unset {
		return errors.new_literal(err_invalid_input, .invalid_input, 'pareto candidate energy_estimator must be set')
	}
	if c.latency_stat == .unset {
		return errors.new_literal(err_invalid_input, .invalid_input, 'pareto candidate latency_stat must be set')
	}
	if !math.is_finite(c.latency_ns) || c.latency_ns < 0.0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'pareto candidate latency_ns must be finite and >= 0')
	}
	if !math.is_finite(c.j_per_unit) || c.j_per_unit < 0.0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'pareto candidate j_per_unit must be finite and >= 0')
	}
	validate_quality_observation_payload(c.quality)!
	if !math.is_finite(c.quality_score_max) {
		return errors.new_literal(err_invalid_input, .invalid_input, 'pareto candidate quality_score_max must be finite')
	}
	if c.has_quality_score_range {
		if !c.quality.has_score || c.quality_score_max < c.quality.score {
			return errors.new_literal(err_invalid_input, .invalid_input, 'invalid quality score range')
		}
	} else if c.quality_score_max != 0.0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'quality_score_max must be 0.0 when has_quality_score_range is false')
	}
	validate_pareto_uncertainty(c.energy_uncertainty, c.j_per_unit)!
}

// validate verifies every structural, provenance, and numeric invariant of c
// fail-closed, rejecting NaN, Inf, negative values, and unset basis/estimator/stat enums.
pub fn (c ParetoCandidate) validate() ! {
	validate_candidate_ref(&c)!
}

// validate checks every ParetoConfig policy fail-closed before evaluating candidates.
pub fn (c ParetoConfig) validate() ! {
	if c.energy_basis == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'pareto energy_basis must be set')
	}
	if c.energy_estimator == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'pareto energy_estimator must be set')
	}
	if c.latency_stat == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'pareto latency_stat must be set')
	}
	if !c.unit.is_valid() {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid pareto functional unit')
	}
	match c.domain_match_policy {
		.unset {
			return errors.new_literal(err_invalid_config, .invalid_input, 'pareto domain_match_policy must be set')
		}
		.require_same_domain {
			if !c.required_domain.is_valid() {
				return errors.new_literal(err_invalid_config, .invalid_input, 'require_same_domain requires a valid required_domain')
			}
		}
		.allow_different_domain {
			if c.required_domain.id != 0 || c.required_domain.kind != .unset
				|| c.required_domain.parent_id != 0 || c.required_domain.has_parent {
				return errors.new_literal(err_invalid_config, .invalid_input, 'allow_different_domain forbids setting required_domain')
			}
		}
	}
	if c.meter_quality_policy == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'pareto meter_quality_policy must be set')
	}
	if c.quality_filter_action == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'pareto quality_filter_action must be set')
	}
	match c.quality_gate_policy {
		.unset {
			return errors.new_literal(err_invalid_config, .invalid_input, 'pareto quality_gate_policy must be set')
		}
		.require_passed {
			if !math.is_finite(c.min_quality_score) || c.min_quality_score != 0.0
				|| c.equivalence_policy != .unset || !math.is_finite(c.max_quality_delta)
				|| c.max_quality_delta != 0.0 || !is_zero_quality_observation(c.reference_quality) {
				return errors.new_literal(err_invalid_config, .invalid_input, 'require_passed forbids min_quality_score, reference_quality, or equivalence fields')
			}
		}
		.require_min_score {
			if !math.is_finite(c.min_quality_score) {
				return errors.new_literal(err_invalid_config, .invalid_input, 'min_quality_score must be finite')
			}
			if c.equivalence_policy != .unset || !math.is_finite(c.max_quality_delta)
				|| c.max_quality_delta != 0.0 || !is_zero_quality_observation(c.reference_quality) {
				return errors.new_literal(err_invalid_config, .invalid_input, 'require_min_score forbids reference_quality, equivalence_policy, or max_quality_delta')
			}
		}
		.require_equivalent_to_reference {
			if !math.is_finite(c.min_quality_score) || c.min_quality_score != 0.0 {
				return errors.new_literal(err_invalid_config, .invalid_input, 'require_equivalent_to_reference forbids min_quality_score')
			}
			if c.equivalence_policy == .unset || c.equivalence_policy == .unchecked_acknowledged {
				return errors.new_literal(err_invalid_config, .invalid_input, 'equivalence_policy must enforce quality equivalence')
			}
			if !math.is_finite(c.max_quality_delta) || c.max_quality_delta < 0.0 {
				return errors.new_literal(err_invalid_config, .invalid_input, 'max_quality_delta must be finite and >= 0')
			}
			validate_quality_observation_payload(c.reference_quality) or {
				errors.destroy_error(err)
				return errors.new_literal(err_invalid_config, .invalid_input, 'reference_quality score payload is invalid')
			}
			check_quality_equivalence(c.reference_quality, c.reference_quality, c.equivalence_policy,
				c.max_quality_delta) or {
				errors.destroy_error(err)
				return errors.new_literal(err_invalid_config, .invalid_input, 'reference_quality is invalid for configured equivalence_policy')
			}
		}
	}
	if c.duplicate_policy == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'pareto duplicate_policy must be set')
	}
}

fn sort_f64_ascending(mut a []f64) {
	n := a.len
	if n <= 1 {
		return
	}
	mut b := []f64{len: n, cap: n}
	unsafe { b.flags.set(.noslices) }
	defer {
		unsafe { b.free() }
	}
	mut start := 0
	for start < n {
		rem := n - start
		end := if rem > pareto_sort_insertion_run { start + pareto_sort_insertion_run } else { n }
		for i := start + 1; i < end; i++ {
			key := a[i]
			mut j := i
			for j > start && a[j - 1] > key {
				a[j] = a[j - 1]
				j--
			}
			a[j] = key
		}
		start = end
	}
	mut in_a := true
	mut width := pareto_sort_insertion_run
	for width < n {
		mut s := 0
		for s < n {
			rem := n - s
			mid := if rem > width { s + width } else { n }
			rem2 := n - mid
			end := if rem2 > width { mid + width } else { n }
			mut l := s
			mut r := mid
			mut k := s
			if in_a {
				for l < mid && r < end {
					if a[l] <= a[r] {
						b[k] = a[l]
						l++
					} else {
						b[k] = a[r]
						r++
					}
					k++
				}
				for l < mid {
					b[k] = a[l]
					l++
					k++
				}
				for r < end {
					b[k] = a[r]
					r++
					k++
				}
			} else {
				for l < mid && r < end {
					if b[l] <= b[r] {
						a[k] = b[l]
						l++
					} else {
						a[k] = b[r]
						r++
					}
					k++
				}
				for l < mid {
					a[k] = b[l]
					l++
					k++
				}
				for r < end {
					a[k] = b[r]
					r++
					k++
				}
			}
			s = end
		}
		in_a = !in_a
		if width >= n - width {
			break
		}
		width += width
	}
	if !in_a {
		for i := 0; i < n; i++ {
			a[i] = b[i]
		}
	}
}

// pareto_candidate_from_report_into extracts a zero-heap ParetoCandidate from a
// verified EnergyReport into dst using an explicit EnergyBasis (.gross or .net)
// and LatencyStatistic over per-unit trial durations (duration_ns / verified_work).
// Quantile statistics (.median_ns_per_unit, .p95_ns_per_unit, .p99_ns_per_unit)
// use empirical Hyndman-Fan type-7 linear interpolation
// (bench.analysis.QuantileMethod.linear_r7).
// Requesting basis == .net from a .none_gross report fails closed with
// err_basis_mismatch so unsubtracted gross figures are never labelled .net.
// Quality observations are aggregated across all repetitions without losing
// two-sided bounds: every repetition must be checked and passed, output_digest
// is preserved only when identical across all repetitions, and when all
// repetitions carry a finite score both the minimum (quality.score) and maximum
// (quality_score_max, with has_quality_score_range == true) are retained.
// Statistical and instrumentation Uncertainty values are validated before
// canonicalization (value-preserving with -0.0 normalized to +0.0, and unknown
// NaN instrumentation_rel preserved as NaN).
// On error, dst is left untouched. Using an out-parameter avoids V 0.5.3
// escape-analysis heap promotion of &EnergyReport when callers append dst to
// []ParetoCandidate under -gc none.
pub fn pareto_candidate_from_report_into(report &EnergyReport, mut dst ParetoCandidate, basis EnergyBasis, latency_stat LatencyStatistic) ! {
	if report == unsafe { nil } || !report.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'invalid or uninitialized energy report')
	}
	if basis == .unset {
		return errors.new_literal(err_invalid_input, .invalid_input, 'energy basis must be set')
	}
	if latency_stat == .unset {
		return errors.new_literal(err_invalid_input, .invalid_input, 'latency_stat must be set')
	}
	if basis == .net && report.idle_policy == .none_gross {
		return errors.new_literal(err_basis_mismatch, .invalid_input, 'cannot extract .net basis from a .none_gross report')
	}
	if report.ci_estimator == .unset {
		return errors.new_literal(err_invalid_input, .invalid_input, 'report ci_estimator must be set')
	}

	raw_unc := if basis == .gross { report.gross_j_per_unit } else { report.net_j_per_unit }
	if !math.is_finite(raw_unc.estimate) || raw_unc.estimate < 0.0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'report energy estimate must be finite and >= 0')
	}
	if raw_unc.method == .unset {
		return errors.new_literal(err_invalid_input, .invalid_input, 'report energy uncertainty method must be set')
	}
	validate_pareto_uncertainty(raw_unc, raw_unc.estimate)!

	n := report.samples.len
	first_q := report.samples[0].quality
	mut all_digest := first_q.has_digest
	mut digest_val := first_q.output_digest
	mut all_score := first_q.has_score
	mut min_score := if first_q.has_score { first_q.score } else { 0.0 }
	mut max_score := if first_q.has_score { first_q.score } else { 0.0 }

	mut lat_ns := 0.0
	match latency_stat {
		.mean_ns_per_unit {
			mut lm := stats.new_moments(kernels.NanPolicy.reject)!
			for i := 0; i < n; i++ {
				s := report.samples[i]
				if s.verified_work == 0 {
					return errors.new_literal(err_invalid_denominator, .invalid_input, 'sample verified_work must be > 0')
				}
				if !s.quality.checked || !s.quality.passed {
					return errors.new_literal(err_quality_failed, .conflict, 'report contains failed or unchecked quality repetition')
				}
				validate_quality_observation_payload(s.quality)!
				if s.quality.has_score {
					if all_score {
						if s.quality.score < min_score {
							min_score = s.quality.score
						}
						if s.quality.score > max_score {
							max_score = s.quality.score
						}
					}
				} else {
					all_score = false
				}
				if !s.quality.has_digest || s.quality.output_digest != digest_val {
					all_digest = false
				}
				v := f64(s.duration_ns) / f64(s.verified_work)
				if !math.is_finite(v) || v < 0.0 {
					return errors.new_literal(err_analysis_failed, .invalid_input, 'non-finite per-unit latency')
				}
				lm.add(v) or {
					errors.destroy_error(err)
					return errors.new_literal(err_analysis_failed, .invalid_input, 'latency moments overflow')
				}
			}
			lat_ns = lm.mean() or {
				errors.destroy_error(err)
				return errors.new_literal(err_analysis_failed, .invalid_input, 'latency mean failed')
			}
		}
		.max_ns_per_unit {
			mut max_v := 0.0
			for i := 0; i < n; i++ {
				s := report.samples[i]
				if s.verified_work == 0 {
					return errors.new_literal(err_invalid_denominator, .invalid_input, 'sample verified_work must be > 0')
				}
				if !s.quality.checked || !s.quality.passed {
					return errors.new_literal(err_quality_failed, .conflict, 'report contains failed or unchecked quality repetition')
				}
				validate_quality_observation_payload(s.quality)!
				if s.quality.has_score {
					if all_score {
						if s.quality.score < min_score {
							min_score = s.quality.score
						}
						if s.quality.score > max_score {
							max_score = s.quality.score
						}
					}
				} else {
					all_score = false
				}
				if !s.quality.has_digest || s.quality.output_digest != digest_val {
					all_digest = false
				}
				v := f64(s.duration_ns) / f64(s.verified_work)
				if !math.is_finite(v) || v < 0.0 {
					return errors.new_literal(err_analysis_failed, .invalid_input, 'non-finite per-unit latency')
				}
				if i == 0 || v > max_v {
					max_v = v
				}
			}
			lat_ns = max_v
		}
		.median_ns_per_unit, .p95_ns_per_unit, .p99_ns_per_unit {
			mut lat_buf := []f64{len: n, cap: n}
			unsafe { lat_buf.flags.set(.noslices) }
			defer {
				unsafe { lat_buf.free() }
			}
			for i := 0; i < n; i++ {
				s := report.samples[i]
				if s.verified_work == 0 {
					return errors.new_literal(err_invalid_denominator, .invalid_input, 'sample verified_work must be > 0')
				}
				if !s.quality.checked || !s.quality.passed {
					return errors.new_literal(err_quality_failed, .conflict, 'report contains failed or unchecked quality repetition')
				}
				validate_quality_observation_payload(s.quality)!
				if s.quality.has_score {
					if all_score {
						if s.quality.score < min_score {
							min_score = s.quality.score
						}
						if s.quality.score > max_score {
							max_score = s.quality.score
						}
					}
				} else {
					all_score = false
				}
				if !s.quality.has_digest || s.quality.output_digest != digest_val {
					all_digest = false
				}
				v := f64(s.duration_ns) / f64(s.verified_work)
				if !math.is_finite(v) || v < 0.0 {
					return errors.new_literal(err_analysis_failed, .invalid_input, 'non-finite per-unit latency')
				}
				lat_buf[i] = norm_zero_f64(v)
			}
			sort_f64_ascending(mut lat_buf)
			q := match latency_stat {
				.median_ns_per_unit { 0.50 }
				.p95_ns_per_unit { 0.95 }
				else { 0.99 }
			}
			lat_ns = analysis.quantile_sorted(lat_buf, q, .linear_r7) or {
				errors.destroy_error(err)
				return errors.new_literal(err_analysis_failed, .invalid_input, 'latency quantile failed')
			}
		}
		.unset {
			return errors.new_literal(err_invalid_input, .invalid_input, 'latency_stat must be set')
		}
	}

	norm_j := norm_zero_f64(raw_unc.estimate)
	unc := canonicalize_uncertainty(raw_unc, norm_j)
	agg_quality := bench.QualityObservation{
		checked:       true
		passed:        true
		output_digest: if all_digest { digest_val } else { u64(0) }
		has_digest:    all_digest
		score:         if all_score { norm_zero_f64(min_score) } else { 0.0 }
		has_score:     all_score
	}
	cand := ParetoCandidate{
		name:                    report.name
		domain:                  report.domain
		unit:                    report.unit
		energy_basis:            basis
		energy_estimator:        report.ci_estimator
		latency_stat:            latency_stat
		latency_ns:              norm_zero_f64(lat_ns)
		j_per_unit:              norm_j
		energy_uncertainty:      unc
		quality:                 agg_quality
		has_quality_score_range: all_score
		quality_score_max:       if all_score { norm_zero_f64(max_score) } else { 0.0 }
		is_direct_measurement:   report.is_direct_measurement
	}
	cand.validate()!
	dst = cand
}

@[inline]
fn pareto_key_leq(a ParetoSortKey, b ParetoSortKey) bool {
	if a.lat != b.lat {
		return a.lat < b.lat
	}
	if a.jpu != b.jpu {
		return a.jpu < b.jpu
	}
	return a.orig_idx <= b.orig_idx
}

fn candidate_passes_quality_gate(c &ParetoCandidate, cfg &ParetoConfig) ! {
	q := c.quality
	match cfg.quality_gate_policy {
		.require_passed {
			if !q.checked || !q.passed {
				return errors.new_literal(err_quality_failed, .conflict, 'pareto candidate quality check failed')
			}
		}
		.require_min_score {
			if !q.checked || !q.passed || !q.has_score || !math.is_finite(q.score)
				|| q.score < cfg.min_quality_score {
				return errors.new_literal(err_quality_failed, .conflict, 'pareto candidate quality score below min_quality_score')
			}
		}
		.require_equivalent_to_reference {
			check_quality_equivalence(cfg.reference_quality, q, cfg.equivalence_policy,
				cfg.max_quality_delta)!
			if cfg.equivalence_policy == .require_score_within_tol && c.has_quality_score_range {
				max_diff := math.abs(c.quality_score_max - cfg.reference_quality.score)
				if !math.is_finite(max_diff) || max_diff > cfg.max_quality_delta {
					return errors.new_literal(err_quality_mismatch, .conflict, 'quality score upper bound exceeds max_delta')
				}
			}
		}
		.unset {
			return errors.new_literal(err_invalid_config, .invalid_input, 'pareto quality_gate_policy must be set')
		}
	}
}

// pareto_frontier_2d computes the exact 2D Pareto frontier (minimizing both
// latency_ns and j_per_unit point estimates) in O(N log N) time using a
// deterministic iterative mergesort on (latency_ns ASC, j_per_unit ASC,
// orig_idx ASC) followed by a single linear running-minimum scan.
//
// Validation runs fail-closed across every input candidate before filtering or
// sorting: NaN/Inf/negative coordinates, mixed EnergyBasis (gross vs net),
// mixed energy_estimator (mean vs median), mixed LatencyStatistic, incompatible
// FunctionalUnit, mismatched Domain (when required), disallowed estimated
// meters, and invalid Uncertainty or quality payloads are always rejected.
// Dominance compares normalized point estimates strictly (-0.0 normalized to
// +0.0, no non-transitive epsilon comparator); exact duplicates follow
// cfg.duplicate_policy (.keep_all or .keep_first_by_index).
pub fn pareto_frontier_2d(candidates []ParetoCandidate, cfg ParetoConfig) !ParetoFrontier {
	cfg.validate()!
	if candidates.len > max_pareto_candidates {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'candidate count exceeds max_pareto_candidates')
	}
	if candidates.len == 0 {
		return ParetoFrontier{
			energy_basis:            cfg.energy_basis
			energy_estimator:        cfg.energy_estimator
			latency_stat:            cfg.latency_stat
			unit:                    cfg.unit
			duplicate_policy:        cfg.duplicate_policy
			input_count:             0
			evaluated_count:         0
			excluded_by_quality:     0
			dominated_count:         0
			deduplicated_count:      0
			all_direct_measurements: false
			points:                  []ParetoPoint{}
			valid:                   true
		}
	}

	mut a := []ParetoSortKey{cap: candidates.len}
	unsafe { a.flags.set(.noslices) }
	defer {
		unsafe { a.free() }
	}

	mut excluded := 0
	for i := 0; i < candidates.len; i++ {
		c := &candidates[i]
		validate_candidate_ref(c)!
		if c.energy_basis != cfg.energy_basis || c.energy_estimator != cfg.energy_estimator {
			return errors.new_literal(err_basis_mismatch, .invalid_input, 'candidate energy_basis or energy_estimator does not match pareto config')
		}
		if c.latency_stat != cfg.latency_stat {
			return errors.new_literal(err_latency_stat_mismatch, .invalid_input, 'candidate latency_stat does not match pareto config')
		}
		if !c.unit.compatible_with(cfg.unit) {
			return errors.new_literal(err_unit_mismatch, .invalid_input, 'candidate functional unit is incompatible with pareto config')
		}
		if cfg.domain_match_policy == .require_same_domain && !c.domain.equals(cfg.required_domain) {
			return errors.new_literal(err_domain_mismatch, .invalid_input, 'candidate domain does not match required_domain')
		}
		if cfg.meter_quality_policy == .require_direct && !c.is_direct_measurement {
			return errors.new_literal(err_meter_not_direct, .unsupported, 'estimated candidate rejected by require_direct policy')
		}
		candidate_passes_quality_gate(c, &cfg) or {
			if cfg.quality_filter_action == .reject_ineligible {
				return err
			}
			errors.destroy_error(err)
			excluded++
			continue
		}
		a << ParetoSortKey{
			lat:      norm_zero_f64(c.latency_ns)
			jpu:      norm_zero_f64(c.j_per_unit)
			orig_idx: i
		}
	}

	m := a.len
	if m == 0 {
		return ParetoFrontier{
			energy_basis:            cfg.energy_basis
			energy_estimator:        cfg.energy_estimator
			latency_stat:            cfg.latency_stat
			unit:                    cfg.unit
			duplicate_policy:        cfg.duplicate_policy
			input_count:             candidates.len
			evaluated_count:         0
			excluded_by_quality:     excluded
			dominated_count:         0
			deduplicated_count:      0
			all_direct_measurements: false
			points:                  []ParetoPoint{}
			valid:                   true
		}
	}

	mut b := []ParetoSortKey{len: m, cap: m}
	unsafe { b.flags.set(.noslices) }
	defer {
		unsafe { b.free() }
	}

	// Deterministic O(m log m) iterative bottom-up mergesort with insertion-sort runs
	// over cache-compact 24-byte ParetoSortKey records.
	mut start := 0
	for start < m {
		rem := m - start
		end := if rem > pareto_sort_insertion_run { start + pareto_sort_insertion_run } else { m }
		for i := start + 1; i < end; i++ {
			key := a[i]
			mut j := i
			for j > start && !pareto_key_leq(a[j - 1], key) {
				a[j] = a[j - 1]
				j--
			}
			a[j] = key
		}
		start = end
	}

	mut in_a := true
	mut width := pareto_sort_insertion_run
	for width < m {
		mut s := 0
		for s < m {
			rem := m - s
			mid := if rem > width { s + width } else { m }
			rem2 := m - mid
			end := if rem2 > width { mid + width } else { m }
			mut l := s
			mut r := mid
			mut k := s
			if in_a {
				for l < mid && r < end {
					if pareto_key_leq(a[l], a[r]) {
						b[k] = a[l]
						l++
					} else {
						b[k] = a[r]
						r++
					}
					k++
				}
				for l < mid {
					b[k] = a[l]
					l++
					k++
				}
				for r < end {
					b[k] = a[r]
					r++
					k++
				}
			} else {
				for l < mid && r < end {
					if pareto_key_leq(b[l], b[r]) {
						a[k] = b[l]
						l++
					} else {
						a[k] = b[r]
						r++
					}
					k++
				}
				for l < mid {
					a[k] = b[l]
					l++
					k++
				}
				for r < end {
					a[k] = b[r]
					r++
					k++
				}
			}
			s = end
		}
		in_a = !in_a
		if width >= m - width {
			break
		}
		width += width
	}

	// Single linear O(m) running-minimum scan; write kept keys into the inactive buffer.
	mut kept_len := 0
	mut has_kept := false
	mut best_j := 0.0
	mut last_lat := 0.0
	mut dominated := 0
	mut deduplicated := 0
	for k := 0; k < m; k++ {
		key := if in_a { a[k] } else { b[k] }
		mut keep := false
		if !has_kept {
			keep = true
			has_kept = true
			best_j = key.jpu
			last_lat = key.lat
		} else if key.jpu < best_j {
			keep = true
			best_j = key.jpu
			last_lat = key.lat
		} else if key.jpu == best_j && key.lat == last_lat {
			if cfg.duplicate_policy == .keep_all {
				keep = true
			} else {
				deduplicated++
			}
		} else {
			dominated++
		}
		if keep {
			if in_a {
				b[kept_len] = key
			} else {
				a[kept_len] = key
			}
			kept_len++
		}
	}

	mut points := []ParetoPoint{cap: kept_len}
	unsafe { points.flags.set(.noslices) }
	mut all_direct := kept_len > 0
	for k := 0; k < kept_len; k++ {
		key := if in_a { b[k] } else { a[k] }
		c := &candidates[key.orig_idx]
		norm_unc := canonicalize_uncertainty(c.energy_uncertainty, key.jpu)
		if !c.is_direct_measurement {
			all_direct = false
		}
		points << ParetoPoint{
			orig_idx:                key.orig_idx
			name:                    c.name
			domain:                  c.domain
			unit:                    c.unit
			energy_basis:            c.energy_basis
			energy_estimator:        c.energy_estimator
			latency_stat:            c.latency_stat
			latency_ns:              key.lat
			j_per_unit:              key.jpu
			energy_uncertainty:      norm_unc
			quality:                 canonicalize_quality(c.quality)
			has_quality_score_range: c.has_quality_score_range
			quality_score_max:       if c.has_quality_score_range {
				norm_zero_f64(c.quality_score_max)
			} else {
				0.0
			}
			is_direct_measurement:   c.is_direct_measurement
		}
	}

	return ParetoFrontier{
		energy_basis:            cfg.energy_basis
		energy_estimator:        cfg.energy_estimator
		latency_stat:            cfg.latency_stat
		unit:                    cfg.unit
		duplicate_policy:        cfg.duplicate_policy
		input_count:             candidates.len
		evaluated_count:         m
		excluded_by_quality:     excluded
		dominated_count:         dominated
		deduplicated_count:      deduplicated
		all_direct_measurements: all_direct
		points:                  points
		valid:                   true
	}
}

// is_valid reports whether f is a live initialized ParetoFrontier.
pub fn (f &ParetoFrontier) is_valid() bool {
	return f.valid
}

// len returns the number of non-dominated points on f (0 if uninitialized/destroyed).
pub fn (f &ParetoFrontier) len() int {
	if !f.valid {
		return 0
	}
	return f.points.len
}

// is_empty reports whether f is a valid frontier containing zero points.
// Fails closed (returns false) on uninitialized or destroyed values.
pub fn (f &ParetoFrontier) is_empty() bool {
	return f.valid && f.points.len == 0
}

// point_at returns the ParetoPoint at index, or none if f is invalid or index is out of range.
pub fn (f &ParetoFrontier) point_at(index int) ?ParetoPoint {
	if !f.valid || index < 0 || index >= f.points.len {
		return none
	}
	return f.points[index]
}

// copy_points_into copies all frontier points into caller-provided dst without allocating.
pub fn (f &ParetoFrontier) copy_points_into(mut dst []ParetoPoint) !int {
	if !f.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized pareto frontier')
	}
	n := f.points.len
	if dst.len < n {
		return errors.new_literal(err_invalid_input, .invalid_input, 'destination buffer too small')
	}
	for i := 0; i < n; i++ {
		dst[i] = f.points[i]
	}
	return n
}

// destroy releases owned frontier storage idempotently under -gc none.
pub fn (mut f ParetoFrontier) destroy() {
	if !f.valid {
		return
	}
	f.valid = false
	unsafe { f.points.free() }
	f.points = []ParetoPoint{}
}
