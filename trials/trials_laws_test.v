module trials

import base.context as bctx
import base.errors
import bench
import energy
import kernels.random
import math

struct LawStub {
mut:
	samples []energy.RawCounterSample
	idx     int
	work    u64
}

fn law_read(user_data voidptr) !energy.RawCounterSample {
	mut st := unsafe { &LawStub(user_data) }
	s := st.samples[st.idx]
	st.idx++
	return s
}

fn law_work(ctx &bctx.Context, user_data voidptr) !u64 {
	_ = ctx
	st := unsafe { &LawStub(user_data) }
	return st.work
}

fn law_qual(_ voidptr) !bench.QualityObservation {
	return bench.QualityObservation{
		checked: true
		passed:  true
	}
}

fn build_law_samples(n_pairs int, tick_step u64) []energy.RawCounterSample {
	mut arr := []energy.RawCounterSample{cap: n_pairs * 2}
	unsafe { arr.flags.set(.noslices) }
	mut t := u64(1_000_000_000)
	mut ticks := u64(100)
	for _ in 0 .. n_pairs {
		arr << energy.RawCounterSample{
			raw_ticks:       ticks
			mono_ns:         t
			clock_domain_id: 1
			quality:         .direct_calibrated
		}
		t += 1_000_000_000
		ticks += tick_step
		arr << energy.RawCounterSample{
			raw_ticks:       ticks
			mono_ns:         t
			clock_domain_id: 1
			quality:         .direct_calibrated
		}
		t += 1_000_000_000
	}
	return arr
}

fn run_law_trial(ctx &bctx.Context, d energy.Domain, unit bench.FunctionalUnit, tick_step u64, work u64, idle_w f64) !EnergyReport {
	samples := build_law_samples(4, tick_step)
	mut st := &LawStub{
		samples: samples
		work:    work
	}
	defer {
		unsafe {
			samples.free()
			free(st)
		}
	}
	mut m := energy.new_meter(energy.MeterConfig{
		domain:                      d
		counter:                     energy.CounterSpec{
			width_bits:             32
			max_raw:                u64(0xffffffff)
			joules_per_tick:        0.01
			wrap_policy:            .reject_wrap
			max_sample_interval_ns: 0
		}
		read_fn:                     law_read
		user_data:                   voidptr(st)
		clock_domain_id:             1
		calibration_uncertainty_rel: 0.01
	})!
	return run_trial(ctx, mut m, TrialConfig{
		name:                 bench.new_label('law-trial')!
		scope_domain:         d
		unit:                 unit
		measured_runs:        4
		idle_policy:          if idle_w == 0.0 {
			IdleCalibrationPolicy.none_gross
		} else {
			IdleCalibrationPolicy.explicit_idle_watts
		}
		explicit_idle_watts:  idle_w
		meter_quality_policy: .require_direct
		ci_level:             0.95
		ci_method:            .student_t
		ci_estimator:         .mean
		workload_fn:          law_work
		quality_fn:           law_qual
		user_data:            voidptr(st)
	})
}

fn test_law_functional_unit_scaling_invariance() ! {
	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	d := energy.new_domain(1, .package, 0, false)!
	u := bench.new_functional_unit(1, 'ops')!
	mut r1 := run_law_trial(&ctx, d, u, 100, 10, 0.0)!
	defer {
		r1.destroy()
	}
	mut r2 := run_law_trial(&ctx, d, u, 200, 20, 0.0)!
	defer {
		r2.destroy()
	}
	assert math.abs(r1.gross_j_per_unit.estimate - r2.gross_j_per_unit.estimate) < 1e-12
	assert math.abs(r1.net_j_per_unit.estimate - r2.net_j_per_unit.estimate) < 1e-12
}

fn test_law_idle_subtraction_monotonicity() ! {
	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	d := energy.new_domain(1, .package, 0, false)!
	u := bench.new_functional_unit(1, 'ops')!
	mut r0 := run_law_trial(&ctx, d, u, 100, 10, 0.0)!
	defer {
		r0.destroy()
	}
	mut r_low := run_law_trial(&ctx, d, u, 100, 10, 0.2)!
	defer {
		r_low.destroy()
	}
	mut r_high := run_law_trial(&ctx, d, u, 100, 10, 0.6)!
	defer {
		r_high.destroy()
	}
	assert r_low.net_j_per_unit.estimate <= r0.gross_j_per_unit.estimate
	assert r_high.net_j_per_unit.estimate <= r_low.net_j_per_unit.estimate
	assert r_high.net_j_per_unit.estimate >= 0.0
}

fn test_law_quality_equivalence_gate_soundness() ! {
	q1 := bench.QualityObservation{
		checked:       true
		passed:        true
		has_digest:    true
		output_digest: 100
		has_score:     true
		score:         0.90
	}
	q2 := bench.QualityObservation{
		checked:       true
		passed:        true
		has_digest:    true
		output_digest: 100
		has_score:     true
		score:         0.92
	}
	q_fail := bench.QualityObservation{
		checked: true
		passed:  false
	}
	check_quality_equivalence(q1, q2, .require_both_passed, 0.0)!
	check_quality_equivalence(q1, q2, .require_digest_match, 0.0)!
	check_quality_equivalence(q1, q2, .require_score_within_tol, 0.05)!

	if _ := check_quality_equivalence(q1, q2, .require_score_within_tol, 0.01) {
		assert false
	} else {
		assert errors.code_of(err) == err_quality_mismatch
		errors.destroy_error(err)
	}
	if _ := check_quality_equivalence(q1, q_fail, .require_both_passed, 0.0) {
		assert false
	} else {
		assert errors.code_of(err) == err_quality_mismatch
		errors.destroy_error(err)
	}
	if _ := check_quality_equivalence(q1, q2, .unchecked_acknowledged, 0.0) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
}

fn oracle_norm_zero(x f64) f64 {
	return if x == 0.0 { 0.0 } else { x }
}

fn oracle_quality_eligible(c ParetoCandidate, cfg ParetoConfig) bool {
	q := c.quality
	if !q.checked || !q.passed {
		return false
	}
	match cfg.quality_gate_policy {
		.require_passed {
			return true
		}
		.require_min_score {
			return q.has_score && math.is_finite(q.score) && q.score >= cfg.min_quality_score
		}
		.require_equivalent_to_reference {
			match cfg.equivalence_policy {
				.require_both_passed {
					return true
				}
				.require_digest_match {
					return q.has_digest && cfg.reference_quality.has_digest
						&& q.output_digest == cfg.reference_quality.output_digest
				}
				.require_score_within_tol {
					if !q.has_score || !cfg.reference_quality.has_score {
						return false
					}
					d := math.abs(q.score - cfg.reference_quality.score)
					if !math.is_finite(d) || d > cfg.max_quality_delta {
						return false
					}
					if c.has_quality_score_range {
						d_max := math.abs(c.quality_score_max - cfg.reference_quality.score)
						if !math.is_finite(d_max) || d_max > cfg.max_quality_delta {
							return false
						}
					}
					return true
				}
				else {
					return false
				}
			}
		}
		.unset {
			return false
		}
	}
}

fn oracle_dominates(a ParetoCandidate, b ParetoCandidate) bool {
	la := oracle_norm_zero(a.latency_ns)
	lb := oracle_norm_zero(b.latency_ns)
	ja := oracle_norm_zero(a.j_per_unit)
	jb := oracle_norm_zero(b.j_per_unit)
	return la <= lb && ja <= jb && (la < lb || ja < jb)
}

fn oracle_cmp_indices(cands []ParetoCandidate, a int, b int) int {
	la := oracle_norm_zero(cands[a].latency_ns)
	lb := oracle_norm_zero(cands[b].latency_ns)
	if la < lb {
		return -1
	}
	if la > lb {
		return 1
	}
	ja := oracle_norm_zero(cands[a].j_per_unit)
	jb := oracle_norm_zero(cands[b].j_per_unit)
	if ja < jb {
		return -1
	}
	if ja > jb {
		return 1
	}
	if a < b {
		return -1
	}
	if a > b {
		return 1
	}
	return 0
}

// Independent O(N^2) exhaustive pairwise dominance reference oracle.
fn oracle_pareto_indices_n2(cands []ParetoCandidate, cfg ParetoConfig) ([]int, int, int, int) {
	n := cands.len
	mut eligible := []int{cap: n}
	unsafe { eligible.flags.set(.noslices) }
	defer {
		unsafe { eligible.free() }
	}
	mut excluded := 0
	for i := 0; i < n; i++ {
		if oracle_quality_eligible(cands[i], cfg) {
			eligible << i
		} else {
			excluded++
		}
	}
	m := eligible.len
	mut nondom := []int{cap: m}
	unsafe { nondom.flags.set(.noslices) }
	defer {
		unsafe { nondom.free() }
	}
	mut dominated := 0
	for a_pos := 0; a_pos < m; a_pos++ {
		i := eligible[a_pos]
		mut is_dom := false
		for b_pos := 0; b_pos < m; b_pos++ {
			if a_pos == b_pos {
				continue
			}
			j := eligible[b_pos]
			if oracle_dominates(cands[j], cands[i]) {
				is_dom = true
				break
			}
		}
		if is_dom {
			dominated++
		} else {
			nondom << i
		}
	}

	mut kept := []int{cap: nondom.len}
	unsafe { kept.flags.set(.noslices) }
	mut deduped := 0
	if cfg.duplicate_policy == .keep_all {
		for idx in nondom {
			kept << idx
		}
	} else {
		for p := 0; p < nondom.len; p++ {
			i := nondom[p]
			li := oracle_norm_zero(cands[i].latency_ns)
			ji := oracle_norm_zero(cands[i].j_per_unit)
			mut seen_smaller_idx := false
			for q := 0; q < nondom.len; q++ {
				j := nondom[q]
				if j < i && oracle_norm_zero(cands[j].latency_ns) == li
					&& oracle_norm_zero(cands[j].j_per_unit) == ji {
					seen_smaller_idx = true
					break
				}
			}
			if seen_smaller_idx {
				deduped++
			} else {
				kept << i
			}
		}
	}
	// Independent selection sort by (latency_ns ASC, j_per_unit ASC, orig_idx ASC).
	for i := 0; i < kept.len; i++ {
		mut min_pos := i
		for j := i + 1; j < kept.len; j++ {
			if oracle_cmp_indices(cands, kept[j], kept[min_pos]) < 0 {
				min_pos = j
			}
		}
		if min_pos != i {
			tmp := kept[i]
			kept[i] = kept[min_pos]
			kept[min_pos] = tmp
		}
	}
	return kept, excluded, dominated, deduped
}

fn verify_against_oracle(cands []ParetoCandidate, cfg ParetoConfig) ! {
	expected, exp_excl, exp_dom, exp_dedup := oracle_pareto_indices_n2(cands, cfg)
	defer {
		unsafe { expected.free() }
	}
	mut f := pareto_frontier_2d(cands, cfg)!
	defer {
		f.destroy()
	}
	assert f.is_valid()
	assert f.input_count == cands.len
	assert f.excluded_by_quality == exp_excl
	assert f.evaluated_count == cands.len - exp_excl
	assert f.dominated_count == exp_dom
	assert f.deduplicated_count == exp_dedup
	assert f.len() == expected.len
	assert f.len() + f.dominated_count + f.deduplicated_count == f.evaluated_count
	assert f.evaluated_count + f.excluded_by_quality == f.input_count

	neg_zero_bits := math.f64_bits(-0.0)
	for i := 0; i < expected.len; i++ {
		pt := f.point_at(i) or {
			assert false
			ParetoPoint{}
		}
		exp_idx := expected[i]
		src := cands[exp_idx]
		assert pt.orig_idx == exp_idx
		assert pt.name.equals(src.name)
		assert pt.domain.equals(src.domain)
		assert pt.unit.compatible_with(src.unit)
		assert pt.energy_basis == src.energy_basis
		assert pt.energy_estimator == src.energy_estimator
		assert pt.latency_stat == src.latency_stat
		assert pt.is_direct_measurement == src.is_direct_measurement
		assert math.f64_bits(pt.latency_ns) == math.f64_bits(oracle_norm_zero(src.latency_ns))
		assert math.f64_bits(pt.j_per_unit) == math.f64_bits(oracle_norm_zero(src.j_per_unit))
		assert math.f64_bits(pt.latency_ns) != neg_zero_bits
		assert math.f64_bits(pt.j_per_unit) != neg_zero_bits

		// ADV-08: full bit-exact Uncertainty verification across all 6 fields
		assert pt.energy_uncertainty.method == src.energy_uncertainty.method
		if src.energy_uncertainty.method == .unset {
			assert math.f64_bits(pt.energy_uncertainty.estimate) == u64(0)
			assert math.f64_bits(pt.energy_uncertainty.lower) == u64(0)
			assert math.f64_bits(pt.energy_uncertainty.upper) == u64(0)
			assert math.f64_bits(pt.energy_uncertainty.confidence_level) == u64(0)
		} else {
			assert math.f64_bits(pt.energy_uncertainty.estimate) == math.f64_bits(oracle_norm_zero(src.energy_uncertainty.estimate))
			assert math.f64_bits(pt.energy_uncertainty.lower) == math.f64_bits(oracle_norm_zero(src.energy_uncertainty.lower))
			assert math.f64_bits(pt.energy_uncertainty.upper) == math.f64_bits(oracle_norm_zero(src.energy_uncertainty.upper))
			assert math.f64_bits(pt.energy_uncertainty.confidence_level) == math.f64_bits(oracle_norm_zero(src.energy_uncertainty.confidence_level))
		}
		if math.is_nan(src.energy_uncertainty.instrumentation_rel) {
			assert math.is_nan(pt.energy_uncertainty.instrumentation_rel)
		} else {
			assert math.f64_bits(pt.energy_uncertainty.instrumentation_rel) == math.f64_bits(oracle_norm_zero(src.energy_uncertainty.instrumentation_rel))
		}

		// ADV-08: full QualityObservation & repetition score range verification
		assert pt.quality.checked == src.quality.checked
		assert pt.quality.passed == src.quality.passed
		assert pt.quality.has_digest == src.quality.has_digest
		assert pt.quality.output_digest == src.quality.output_digest
		assert pt.quality.has_score == src.quality.has_score
		exp_q_score := if src.quality.has_score { oracle_norm_zero(src.quality.score) } else { 0.0 }
		assert math.f64_bits(pt.quality.score) == math.f64_bits(exp_q_score)
		assert pt.has_quality_score_range == src.has_quality_score_range
		exp_q_max := if src.has_quality_score_range {
			oracle_norm_zero(src.quality_score_max)
		} else {
			0.0
		}
		assert math.f64_bits(pt.quality_score_max) == math.f64_bits(exp_q_max)

		if i > 0 {
			prev := f.point_at(i - 1) or {
				assert false
				ParetoPoint{}
			}
			strict_tradeoff := prev.latency_ns < pt.latency_ns && prev.j_per_unit > pt.j_per_unit
			exact_dup := cfg.duplicate_policy == .keep_all && prev.latency_ns == pt.latency_ns
				&& prev.j_per_unit == pt.j_per_unit && prev.orig_idx < pt.orig_idx
			assert strict_tradeoff || exact_dup
		}
	}
}

fn law_label_from_idx(idx int) !bench.Label {
	mut buf := []u8{len: 8, cap: 8}
	unsafe { buf.flags.set(.noslices) }
	defer {
		unsafe { buf.free() }
	}
	buf[0] = u8(`c`)
	buf[1] = u8(`-`)
	mut v := idx
	for pos := 7; pos >= 2; pos-- {
		buf[pos] = u8(`0` + (v % 10))
		v /= 10
	}
	s := buf.bytestr()
	defer {
		unsafe { s.free() }
	}
	return bench.new_label(s)
}

fn run_random_oracle_size(n int, mut rng random.Rng, d energy.Domain, u bench.FunctionalUnit, q_ref bench.QualityObservation) ! {
	mut cands := []ParetoCandidate{cap: n}
	unsafe { cands.flags.set(.noslices) }
	defer {
		unsafe { cands.free() }
	}
	for i := 0; i < n; i++ {
		// Alternate coarse grid (ties/duplicates) and finer values
		r_lat := rng.next_u64()!
		r_j := rng.next_u64()!
		r_pass := rng.next_u64()!
		r_score := rng.next_u64()!
		r_dig := rng.next_u64()!
		lat := if (i & 1) == 0 {
			f64(r_lat % 12)
		} else {
			f64(r_lat % 1000) * 0.25
		}
		jpu := if (i & 1) == 0 {
			f64(r_j % 12)
		} else {
			f64(r_j % 1000) * 0.01
		}
		passed := (r_pass % 5) != 0
		score := 0.70 + f64(r_score % 30) * 0.01
		dig := if (r_dig % 3) == 0 { u64(101) } else { u64(100) }
		unc := if (i % 4) == 0 {
			Uncertainty{
				confidence_level:    -0.0
				instrumentation_rel: math.nan()
			}
		} else if (i % 4) == 1 {
			Uncertainty{
				estimate:            jpu
				lower:               if jpu == 0.0 { -0.0 } else { jpu - 0.05 }
				upper:               if jpu == 0.0 { -0.0 } else { jpu + 0.05 }
				confidence_level:    0.95
				method:              .student_t
				instrumentation_rel: if (i & 8) == 0 { -0.0 } else { 0.02 }
			}
		} else if (i % 4) == 2 {
			Uncertainty{
				estimate:            jpu
				lower:               jpu * 0.90
				upper:               jpu * 1.10
				confidence_level:    0.99
				method:              .bootstrap_percentile
				instrumentation_rel: 0.03
			}
		} else {
			Uncertainty{
				estimate:            jpu
				lower:               jpu
				upper:               jpu
				confidence_level:    0.90
				method:              .student_t
				instrumentation_rel: 0.0
			}
		}
		has_range := (i % 3) == 1
		score_max := if has_range { score + 0.04 } else { 0.0 }
		lbl := law_label_from_idx(i)!
		cands << ParetoCandidate{
			name:                    lbl
			domain:                  d
			unit:                    u
			energy_basis:            .net
			energy_estimator:        .mean
			latency_stat:            .median_ns_per_unit
			latency_ns:              lat
			j_per_unit:              jpu
			energy_uncertainty:      unc
			quality:                 bench.QualityObservation{
				checked:       true
				passed:        passed
				has_digest:    true
				output_digest: dig
				has_score:     true
				score:         score
			}
			has_quality_score_range: has_range
			quality_score_max:       score_max
			is_direct_measurement:   true
		}
	}

	// Snapshot coordinates to verify non-mutation of input slice
	mut snap_lat := []u64{len: n, cap: n}
	unsafe { snap_lat.flags.set(.noslices) }
	mut snap_j := []u64{len: n, cap: n}
	unsafe { snap_j.flags.set(.noslices) }
	defer {
		unsafe {
			snap_lat.free()
			snap_j.free()
		}
	}
	for i := 0; i < n; i++ {
		snap_lat[i] = math.f64_bits(cands[i].latency_ns)
		snap_j[i] = math.f64_bits(cands[i].j_per_unit)
	}

	cfgs := [
		ParetoConfig{
			energy_basis:          .net
			energy_estimator:      .mean
			latency_stat:          .median_ns_per_unit
			unit:                  u
			domain_match_policy:   .require_same_domain
			required_domain:       d
			meter_quality_policy:  .require_direct
			quality_gate_policy:   .require_passed
			quality_filter_action: .exclude_ineligible
			duplicate_policy:      .keep_all
		},
		ParetoConfig{
			energy_basis:          .net
			energy_estimator:      .mean
			latency_stat:          .median_ns_per_unit
			unit:                  u
			domain_match_policy:   .require_same_domain
			required_domain:       d
			meter_quality_policy:  .require_direct
			quality_gate_policy:   .require_passed
			quality_filter_action: .exclude_ineligible
			duplicate_policy:      .keep_first_by_index
		},
		ParetoConfig{
			energy_basis:          .net
			energy_estimator:      .mean
			latency_stat:          .median_ns_per_unit
			unit:                  u
			domain_match_policy:   .require_same_domain
			required_domain:       d
			meter_quality_policy:  .require_direct
			quality_gate_policy:   .require_min_score
			quality_filter_action: .exclude_ineligible
			min_quality_score:     0.85
			duplicate_policy:      .keep_all
		},
		ParetoConfig{
			energy_basis:          .net
			energy_estimator:      .mean
			latency_stat:          .median_ns_per_unit
			unit:                  u
			domain_match_policy:   .require_same_domain
			required_domain:       d
			meter_quality_policy:  .require_direct
			quality_gate_policy:   .require_equivalent_to_reference
			quality_filter_action: .exclude_ineligible
			reference_quality:     q_ref
			equivalence_policy:    .require_digest_match
			max_quality_delta:     0.0
			duplicate_policy:      .keep_first_by_index
		},
		ParetoConfig{
			energy_basis:          .net
			energy_estimator:      .mean
			latency_stat:          .median_ns_per_unit
			unit:                  u
			domain_match_policy:   .require_same_domain
			required_domain:       d
			meter_quality_policy:  .require_direct
			quality_gate_policy:   .require_equivalent_to_reference
			quality_filter_action: .exclude_ineligible
			reference_quality:     q_ref
			equivalence_policy:    .require_score_within_tol
			max_quality_delta:     0.08
			duplicate_policy:      .keep_all
		},
	]
	defer {
		unsafe { cfgs.free() }
	}
	for cfg in cfgs {
		verify_against_oracle(cands, cfg)!
	}
	for i := 0; i < n; i++ {
		assert math.f64_bits(cands[i].latency_ns) == snap_lat[i]
		assert math.f64_bits(cands[i].j_per_unit) == snap_j[i]
	}
}

fn test_law_pareto_differential_oracle_random_and_run_boundaries() ! {
	d := energy.new_domain(1, .package, 0, false)!
	u := bench.new_functional_unit(1, 'ops')!
	mut rng := random.seeded(random.seed_from_u64(8201), .pcg32_v1)!

	q_ref := bench.QualityObservation{
		checked:       true
		passed:        true
		has_digest:    true
		output_digest: 100
		has_score:     true
		score:         0.90
	}
	sizes := [0, 1, 2, 3, 15, 16, 17, 31, 32, 33, 64, 128]
	defer {
		unsafe { sizes.free() }
	}
	for n in sizes {
		run_random_oracle_size(n, mut rng, d, u, q_ref)!
	}
}

fn test_law_pareto_adversarial_geometries_and_signed_zero() ! {
	d := energy.new_domain(1, .package, 0, false)!
	u := bench.new_functional_unit(1, 'ops')!
	q_pass := bench.QualityObservation{
		checked: true
		passed:  true
	}
	cfg_keep := ParetoConfig{
		energy_basis:          .gross
		energy_estimator:      .mean
		latency_stat:          .p95_ns_per_unit
		unit:                  u
		domain_match_policy:   .require_same_domain
		required_domain:       d
		meter_quality_policy:  .require_direct
		quality_gate_policy:   .require_passed
		quality_filter_action: .exclude_ineligible
		duplicate_policy:      .keep_all
	}
	cfg_dedup := ParetoConfig{
		...cfg_keep
		duplicate_policy: .keep_first_by_index
	}

	// 1. All points strictly on frontier (reverse order in input)
	n_all := 40
	mut all_front := []ParetoCandidate{cap: n_all}
	unsafe { all_front.flags.set(.noslices) }
	defer {
		unsafe { all_front.free() }
	}
	for i := 0; i < n_all; i++ {
		lbl := law_label_from_idx(i)!
		all_front << ParetoCandidate{
			name:                  lbl
			domain:                d
			unit:                  u
			energy_basis:          .gross
			energy_estimator:      .mean
			latency_stat:          .p95_ns_per_unit
			latency_ns:            f64(n_all - i)
			j_per_unit:            f64(i + 1)
			quality:               q_pass
			is_direct_measurement: true
		}
	}
	verify_against_oracle(all_front, cfg_keep)!
	verify_against_oracle(all_front, cfg_dedup)!

	// 2. All points equal
	mut all_eq := []ParetoCandidate{cap: 33}
	unsafe { all_eq.flags.set(.noslices) }
	defer {
		unsafe { all_eq.free() }
	}
	for i := 0; i < 33; i++ {
		lbl := law_label_from_idx(i)!
		all_eq << ParetoCandidate{
			name:                  lbl
			domain:                d
			unit:                  u
			energy_basis:          .gross
			energy_estimator:      .mean
			latency_stat:          .p95_ns_per_unit
			latency_ns:            7.5
			j_per_unit:            1.25
			quality:               q_pass
			is_direct_measurement: true
		}
	}
	verify_against_oracle(all_eq, cfg_keep)!
	verify_against_oracle(all_eq, cfg_dedup)!

	// 3. Tied latency_ns, varying j_per_unit (with minimum ties)
	mut tied_lat := []ParetoCandidate{cap: 25}
	unsafe { tied_lat.flags.set(.noslices) }
	defer {
		unsafe { tied_lat.free() }
	}
	for i := 0; i < 25; i++ {
		lbl := law_label_from_idx(i)!
		tied_lat << ParetoCandidate{
			name:                  lbl
			domain:                d
			unit:                  u
			energy_basis:          .gross
			energy_estimator:      .mean
			latency_stat:          .p95_ns_per_unit
			latency_ns:            42.0
			j_per_unit:            f64((i % 5) + 1)
			quality:               q_pass
			is_direct_measurement: true
		}
	}
	verify_against_oracle(tied_lat, cfg_keep)!
	verify_against_oracle(tied_lat, cfg_dedup)!

	// 4. Tied j_per_unit, varying latency_ns (with minimum ties)
	mut tied_j := []ParetoCandidate{cap: 25}
	unsafe { tied_j.flags.set(.noslices) }
	defer {
		unsafe { tied_j.free() }
	}
	for i := 0; i < 25; i++ {
		lbl := law_label_from_idx(i)!
		tied_j << ParetoCandidate{
			name:                  lbl
			domain:                d
			unit:                  u
			energy_basis:          .gross
			energy_estimator:      .mean
			latency_stat:          .p95_ns_per_unit
			latency_ns:            f64((i % 5) + 1)
			j_per_unit:            3.0
			quality:               q_pass
			is_direct_measurement: true
		}
	}
	verify_against_oracle(tied_j, cfg_keep)!
	verify_against_oracle(tied_j, cfg_dedup)!

	// 5. -0.0 vs +0.0 matrix on both axes + adjacent representable f64 coordinates (1 ULP)
	nz := -0.0
	pz := 0.0
	x1 := 1.0
	x2 := math.nextafter(x1, 2.0)
	y1 := 1.0
	y2 := math.nextafter(y1, 2.0)
	pairs_lat := [nz, nz, pz, pz, nz, pz, x1, x2, x1, x2]
	pairs_j := [nz, pz, nz, pz, y1, y1, nz, nz, y2, y1]
	defer {
		unsafe {
			pairs_lat.free()
			pairs_j.free()
		}
	}
	mut z_cands := []ParetoCandidate{cap: pairs_lat.len}
	unsafe { z_cands.flags.set(.noslices) }
	defer {
		unsafe { z_cands.free() }
	}
	for i := 0; i < pairs_lat.len; i++ {
		lbl := law_label_from_idx(i)!
		z_cands << ParetoCandidate{
			name:                  lbl
			domain:                d
			unit:                  u
			energy_basis:          .gross
			energy_estimator:      .mean
			latency_stat:          .p95_ns_per_unit
			latency_ns:            pairs_lat[i]
			j_per_unit:            pairs_j[i]
			quality:               q_pass
			is_direct_measurement: true
		}
	}
	verify_against_oracle(z_cands, cfg_keep)!
	verify_against_oracle(z_cands, cfg_dedup)!

	// Separate adjacent-ULP strict trade-off pair (no (0,0) dominating it)
	mut ulp_cands := []ParetoCandidate{cap: 4}
	unsafe { ulp_cands.flags.set(.noslices) }
	defer {
		unsafe { ulp_cands.free() }
	}
	ulp_cands << ParetoCandidate{
		name:                  bench.new_label('ulp-a')!
		domain:                d
		unit:                  u
		energy_basis:          .gross
		energy_estimator:      .mean
		latency_stat:          .p95_ns_per_unit
		latency_ns:            x1
		j_per_unit:            y2
		quality:               q_pass
		is_direct_measurement: true
	}
	ulp_cands << ParetoCandidate{
		name:                  bench.new_label('ulp-b')!
		domain:                d
		unit:                  u
		energy_basis:          .gross
		energy_estimator:      .mean
		latency_stat:          .p95_ns_per_unit
		latency_ns:            x2
		j_per_unit:            y1
		quality:               q_pass
		is_direct_measurement: true
	}
	ulp_cands << ParetoCandidate{
		name:                  bench.new_label('ulp-dom')!
		domain:                d
		unit:                  u
		energy_basis:          .gross
		energy_estimator:      .mean
		latency_stat:          .p95_ns_per_unit
		latency_ns:            x2
		j_per_unit:            y2
		quality:               q_pass
		is_direct_measurement: true
	}
	verify_against_oracle(ulp_cands, cfg_keep)!
	verify_against_oracle(ulp_cands, cfg_dedup)!
}

fn run_exact_boundary_size(n int, d energy.Domain, u bench.FunctionalUnit, q_pass bench.QualityObservation, cfg_keep ParetoConfig, cfg_dedup ParetoConfig) ! {
	// 100% eligible fixture exercising reverse-sorted runs, interleaved keys straddling
	// insertion-run boundaries (16, 32, 64), and a minimum-energy point at index n - 1.
	mut cands := []ParetoCandidate{cap: n}
	unsafe { cands.flags.set(.noslices) }
	defer {
		unsafe { cands.free() }
	}
	for i := 0; i < n; i++ {
		lbl := law_label_from_idx(i)!
		mut lat := f64(((n - 1 - i) * 13 + 7) % (if n > 0 { n } else { 1 })) + 1.0
		mut jpu := f64(((i * 11 + 3) % (if n > 0 { n } else { 1 })) + 2)
		if i == 15 || i == 16 || i == 31 || i == 32 {
			// Equal keys straddling run boundaries
			lat = 5.0
			jpu = 5.0
		}
		if i == n - 1 {
			// Minimum-energy point in the final partial run
			lat = f64(n) + 10.0
			jpu = 0.5
		}
		cands << ParetoCandidate{
			name:                  lbl
			domain:                d
			unit:                  u
			energy_basis:          .net
			energy_estimator:      .mean
			latency_stat:          .mean_ns_per_unit
			latency_ns:            lat
			j_per_unit:            jpu
			quality:               q_pass
			is_direct_measurement: true
		}
	}
	mut fk := pareto_frontier_2d(cands, cfg_keep)!
	defer {
		fk.destroy()
	}
	assert fk.evaluated_count == n
	verify_against_oracle(cands, cfg_keep)!
	verify_against_oracle(cands, cfg_dedup)!
}

fn test_law_pareto_exact_mergesort_run_boundaries() ! {
	d := energy.new_domain(1, .package, 0, false)!
	u := bench.new_functional_unit(1, 'ops')!
	q_pass := bench.QualityObservation{
		checked: true
		passed:  true
	}
	cfg_keep := ParetoConfig{
		energy_basis:          .net
		energy_estimator:      .mean
		latency_stat:          .mean_ns_per_unit
		unit:                  u
		domain_match_policy:   .require_same_domain
		required_domain:       d
		meter_quality_policy:  .require_direct
		quality_gate_policy:   .require_passed
		quality_filter_action: .exclude_ineligible
		duplicate_policy:      .keep_all
	}
	cfg_dedup := ParetoConfig{
		...cfg_keep
		duplicate_policy: .keep_first_by_index
	}
	exact_sizes := [0, 1, 2, 15, 16, 17, 31, 32, 33, 63, 64, 65]
	defer {
		unsafe { exact_sizes.free() }
	}
	for n in exact_sizes {
		run_exact_boundary_size(n, d, u, q_pass, cfg_keep, cfg_dedup)!
	}
}

fn run_latency_rank_oracle(n int, mut rng random.Rng) ! {
	mut samples := []TrialSample{len: n}
	mut exp := []f64{len: n, cap: n}
	unsafe { exp.flags.set(.noslices) }
	defer {
		unsafe {
			samples.free()
			exp.free()
		}
	}
	for i := 0; i < n; i++ {
		r := rng.next_u64()!
		duration := if i % 7 == 0 { r % 5 } else { u64(n - i) * 100 + r % 100 }
		work := if i % 3 == 0 { max_u64 } else { u64(100) }
		samples[i] = TrialSample{
			duration_ns:   duration
			verified_work: work
		}
		exp[i] = f64(duration) / f64(work)
	}
	report := EnergyReport{
		samples: samples
	}
	// Independent selection sort reference
	for i := 0; i < n; i++ {
		mut min_pos := i
		for j := i + 1; j < n; j++ {
			if exp[j] < exp[min_pos] {
				min_pos = j
			}
		}
		if min_pos != i {
			tmp := exp[i]
			exp[i] = exp[min_pos]
			exp[min_pos] = tmp
		}
	}
	for i := 0; i < n; i++ {
		assert math.f64_bits(latency_at_rank(&report, i)) == math.f64_bits(exp[i])
	}
}

fn test_law_latency_rank_matches_sorted_oracle() ! {
	mut rng := random.seeded(random.seed_from_u64(8282), .pcg32_v1)!
	exact_sizes := [1, 2, 15, 16, 17, 31, 32, 33, 63, 64, 65]
	defer {
		unsafe { exact_sizes.free() }
	}
	for n in exact_sizes {
		run_latency_rank_oracle(n, mut rng)!
	}
}

fn test_law_pareto_permutation_invariance() ! {
	d := energy.new_domain(1, .package, 0, false)!
	u := bench.new_functional_unit(1, 'ops')!
	q_pass := bench.QualityObservation{
		checked: true
		passed:  true
	}
	cfg_keep := ParetoConfig{
		energy_basis:          .net
		energy_estimator:      .mean
		latency_stat:          .mean_ns_per_unit
		unit:                  u
		domain_match_policy:   .require_same_domain
		required_domain:       d
		meter_quality_policy:  .require_direct
		quality_gate_policy:   .require_passed
		quality_filter_action: .exclude_ineligible
		duplicate_policy:      .keep_all
	}
	cfg_dedup := ParetoConfig{
		...cfg_keep
		duplicate_policy: .keep_first_by_index
	}

	mut rng := random.seeded(random.seed_from_u64(9101), .pcg32_v1)!
	// ADV-02: Guaranteed surviving 4-level trade-off staircase with exact duplicates
	// at (10,60)x2, (20,40)x2, (40,20)x2, (60,10)x1 -> keep_all=7, keep_first=4, dedup=3.
	// All remaining 41 candidates lie strictly in the dominated region of one of the 4 steps.
	n := 48
	mut base_cands := []ParetoCandidate{cap: n}
	unsafe { base_cands.flags.set(.noslices) }
	defer {
		unsafe { base_cands.free() }
	}
	step_lats := [10.0, 10.0, 20.0, 20.0, 40.0, 40.0, 60.0]
	step_js := [60.0, 60.0, 40.0, 40.0, 20.0, 20.0, 10.0]
	anchor_lats := [10.0, 20.0, 40.0, 60.0]
	anchor_js := [60.0, 40.0, 20.0, 10.0]
	defer {
		unsafe {
			step_lats.free()
			step_js.free()
			anchor_lats.free()
			anchor_js.free()
		}
	}
	for i := 0; i < n; i++ {
		lbl := law_label_from_idx(i)!
		mut lat := 0.0
		mut jpu := 0.0
		if i < step_lats.len {
			lat = step_lats[i]
			jpu = step_js[i]
		} else {
			anchor := int(rng.next_u64()! % 4)
			a_lat := anchor_lats[anchor]
			a_j := anchor_js[anchor]
			d_lat := f64((rng.next_u64()! % 40) + 1)
			d_j := f64((rng.next_u64()! % 40) + 1)
			lat = a_lat + d_lat
			jpu = a_j + d_j
		}
		base_cands << ParetoCandidate{
			name:                  lbl
			domain:                d
			unit:                  u
			energy_basis:          .net
			energy_estimator:      .mean
			latency_stat:          .mean_ns_per_unit
			latency_ns:            lat
			j_per_unit:            jpu
			quality:               q_pass
			is_direct_measurement: true
		}
	}

	mut ref_keep := pareto_frontier_2d(base_cands, cfg_keep)!
	defer {
		ref_keep.destroy()
	}
	mut ref_dedup := pareto_frontier_2d(base_cands, cfg_dedup)!
	defer {
		ref_dedup.destroy()
	}
	// Precondition assertions preventing degenerate singleton frontier
	assert ref_keep.len() == 7
	assert ref_dedup.len() == 4
	assert ref_keep.len() > ref_dedup.len()
	assert ref_dedup.deduplicated_count == 3

	mut perm := []ParetoCandidate{len: n, cap: n}
	unsafe { perm.flags.set(.noslices) }
	defer {
		unsafe { perm.free() }
	}
	for _ in 0 .. 12 {
		for i := 0; i < n; i++ {
			perm[i] = base_cands[i]
		}
		for i := n - 1; i > 0; i-- {
			r_sw := rng.next_u64()!
			j := int(r_sw % u64(i + 1))
			tmp := perm[i]
			perm[i] = perm[j]
			perm[j] = tmp
		}
		verify_against_oracle(perm, cfg_keep)!
		verify_against_oracle(perm, cfg_dedup)!

		mut fk := pareto_frontier_2d(perm, cfg_keep)!
		assert fk.len() == ref_keep.len()
		for i := 0; i < fk.len(); i++ {
			a := fk.point_at(i) or {
				assert false
				ParetoPoint{}
			}
			b := ref_keep.point_at(i) or {
				assert false
				ParetoPoint{}
			}
			assert math.f64_bits(a.latency_ns) == math.f64_bits(b.latency_ns)
			assert math.f64_bits(a.j_per_unit) == math.f64_bits(b.j_per_unit)
		}
		// Verify exact multiset of surviving candidate names under .keep_all
		for ri := 0; ri < ref_keep.len(); ri++ {
			rb := ref_keep.point_at(ri) or {
				assert false
				ParetoPoint{}
			}
			mut found := false
			for fi := 0; fi < fk.len(); fi++ {
				fa := fk.point_at(fi) or {
					assert false
					ParetoPoint{}
				}
				if fa.name.equals(rb.name) {
					found = true
					break
				}
			}
			assert found
		}
		fk.destroy()

		mut fd := pareto_frontier_2d(perm, cfg_dedup)!
		assert fd.len() == ref_dedup.len()
		assert fd.deduplicated_count == 3
		for i := 0; i < fd.len(); i++ {
			a := fd.point_at(i) or {
				assert false
				ParetoPoint{}
			}
			b := ref_dedup.point_at(i) or {
				assert false
				ParetoPoint{}
			}
			assert math.f64_bits(a.latency_ns) == math.f64_bits(b.latency_ns)
			assert math.f64_bits(a.j_per_unit) == math.f64_bits(b.j_per_unit)
			// Verify smallest eligible input index in perm won the tie-break
			mut min_idx := perm.len
			for k := 0; k < perm.len; k++ {
				if perm[k].latency_ns == a.latency_ns && perm[k].j_per_unit == a.j_per_unit {
					if k < min_idx {
						min_idx = k
					}
				}
			}
			assert a.orig_idx == min_idx
		}
		fd.destroy()
	}
}
