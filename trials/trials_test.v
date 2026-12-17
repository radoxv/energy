module trials

import base.clock
import base.context as bctx
import base.errors
import bench
import bench.analysis
import check
import energy
import kernels.random
import math

struct StubTrialState {
mut:
	samples      []energy.RawCounterSample
	idx          int
	work_values  []u64
	work_idx     int
	warmup_count int
	qualities    []bench.QualityObservation
	qual_idx     int
}

fn stub_trial_read(user_data voidptr) !energy.RawCounterSample {
	mut st := unsafe { &StubTrialState(user_data) }
	if st.idx >= st.samples.len {
		return errors.new_literal(energy.err_provider_failed, .unavailable, 'no more stub samples')
	}
	s := st.samples[st.idx]
	st.idx++
	return s
}

fn stub_trial_workload(ctx &bctx.Context, user_data voidptr) !u64 {
	_ = ctx
	mut st := unsafe { &StubTrialState(user_data) }
	if st.work_idx < 0 {
		st.warmup_count++
		st.work_idx++
		return u64(10)
	}
	if st.work_idx >= st.work_values.len {
		return u64(10)
	}
	w := st.work_values[st.work_idx]
	st.work_idx++
	return w
}

fn stub_trial_quality(user_data voidptr) !bench.QualityObservation {
	mut st := unsafe { &StubTrialState(user_data) }
	if st.qual_idx >= st.qualities.len {
		return bench.QualityObservation{
			checked: true
			passed:  true
		}
	}
	q := st.qualities[st.qual_idx]
	st.qual_idx++
	return q
}

fn make_trial_meter(d energy.Domain, st &StubTrialState) !energy.Meter {
	return energy.new_meter(energy.MeterConfig{
		domain:                      d
		counter:                     energy.CounterSpec{
			width_bits:             32
			max_raw:                u64(0xffffffff)
			joules_per_tick:        0.01
			wrap_policy:            .reject_wrap
			max_sample_interval_ns: 0
		}
		read_fn:                     stub_trial_read
		user_data:                   voidptr(st)
		clock_domain_id:             1
		calibration_uncertainty_rel: 0.02
	})
}

fn make_pair_samples(n_pairs int, start_ns u64, dt_ns u64, tick_step u64, qual energy.MeasurementQuality) []energy.RawCounterSample {
	mut arr := []energy.RawCounterSample{cap: n_pairs * 2}
	unsafe { arr.flags.set(.noslices) }
	mut t := start_ns
	mut ticks := u64(100)
	for _ in 0 .. n_pairs {
		arr << energy.RawCounterSample{
			raw_ticks:       ticks
			mono_ns:         t
			clock_domain_id: 1
			quality:         qual
		}
		t += dt_ns
		ticks += tick_step
		arr << energy.RawCounterSample{
			raw_ticks:       ticks
			mono_ns:         t
			clock_domain_id: 1
			quality:         qual
		}
		t += dt_ns
	}
	return arr
}

fn test_run_trial_student_t_and_bootstrap_min_runs() ! {
	d := energy.new_domain(1, .package, 0, false)!
	unit := bench.new_functional_unit(1, 'ops')!
	name := bench.new_label('trial-min')!
	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}

	// measured_runs == 2 with .student_t and .explicit_idle_watts
	// Each run: 100 ticks * 0.01 = 1.0 J gross over 1s (1.0 W), idle 0.2 W => 0.8 J net, work=10 => 0.08 J/op
	samples_t := make_pair_samples(2, 1_000_000_000, 1_000_000_000, 100, .direct_calibrated)
	mut work_t := []u64{len: 2, init: u64(10)}
	unsafe { work_t.flags.set(.noslices) }
	mut st_t := StubTrialState{
		samples:     samples_t
		work_values: work_t
		work_idx:    -2 // 2 warmup runs
	}
	defer {
		unsafe {
			samples_t.free()
			work_t.free()
		}
	}
	mut m_t := make_trial_meter(d, &st_t)!
	cfg_t := TrialConfig{
		name:                 name
		scope_domain:         d
		unit:                 unit
		warmup_runs:          2
		measured_runs:        2
		idle_policy:          .explicit_idle_watts
		explicit_idle_watts:  0.2
		idle_uncertainty_rel: 0.01
		meter_quality_policy: .require_direct
		ci_level:             0.95
		ci_method:            .student_t
		ci_estimator:         .mean
		workload_fn:          stub_trial_workload
		quality_fn:           stub_trial_quality
		user_data:            voidptr(&st_t)
	}
	mut rep_t := run_trial(&ctx, mut m_t, cfg_t)!
	defer {
		rep_t.destroy()
		rep_t.destroy() // idempotent
		assert !rep_t.is_valid()
	}
	assert rep_t.is_valid()
	assert rep_t.sample_count() == 2
	assert st_t.warmup_count == 2
	assert math.abs(rep_t.gross_j_per_unit.estimate - 0.1) < 1e-12
	assert math.abs(rep_t.net_j_per_unit.estimate - 0.08) < 1e-12
	assert rep_t.quality_all_passed
	assert rep_t.is_direct_measurement

	// copy_j_per_unit_into
	mut buf := []f64{len: 2, cap: 2}
	unsafe { buf.flags.set(.noslices) }
	defer {
		unsafe { buf.free() }
	}
	n_copied := rep_t.copy_j_per_unit_into(mut buf, .net)!
	assert n_copied == 2
	assert math.abs(buf[0] - 0.08) < 1e-12

	mut small := []f64{len: 1, cap: 1}
	unsafe { small.flags.set(.noslices) }
	defer {
		unsafe { small.free() }
	}
	if _ := rep_t.copy_j_per_unit_into(mut small, .gross) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}
	if _ := rep_t.copy_j_per_unit_into(mut buf, .unset) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}

	// measured_runs == 2 with .bootstrap_percentile and .measured_idle_window
	// 1 idle pair (40 ticks = 0.4 J / 1s = 0.4 W) + 2 measured pairs (100 ticks = 1.0 J gross => 0.6 J net)
	samples_b := make_pair_samples(3, 1_000_000_000, 1_000_000_000, 100, .direct_uncalibrated)
	mut work_b := []u64{len: 2, init: u64(10)}
	unsafe { work_b.flags.set(.noslices) }
	mut st_b := StubTrialState{
		samples:     samples_b
		work_values: work_b
	}
	defer {
		unsafe {
			samples_b.free()
			work_b.free()
		}
	}
	st_b.samples[1] = energy.RawCounterSample{
		raw_ticks:       140
		mono_ns:         2_000_000_000
		clock_domain_id: 1
		quality:         .direct_uncalibrated
	}
	// Fix subsequent ticks to be monotonic from 140
	st_b.samples[2] = energy.RawCounterSample{
		raw_ticks:       200
		mono_ns:         st_b.samples[2].mono_ns
		clock_domain_id: 1
		quality:         .direct_uncalibrated
	}
	st_b.samples[3] = energy.RawCounterSample{
		raw_ticks:       300
		mono_ns:         st_b.samples[3].mono_ns
		clock_domain_id: 1
		quality:         .direct_uncalibrated
	}
	st_b.samples[4] = energy.RawCounterSample{
		raw_ticks:       400
		mono_ns:         st_b.samples[4].mono_ns
		clock_domain_id: 1
		quality:         .direct_uncalibrated
	}
	st_b.samples[5] = energy.RawCounterSample{
		raw_ticks:       500
		mono_ns:         st_b.samples[5].mono_ns
		clock_domain_id: 1
		quality:         .direct_uncalibrated
	}
	mut m_b := make_trial_meter(d, &st_b)!
	seed := check.new_seed(11, 22, random.Algorithm.pcg32_v1)!
	cfg_b := TrialConfig{
		name:                 name
		scope_domain:         d
		unit:                 unit
		warmup_runs:          0
		measured_runs:        2
		idle_policy:          .measured_idle_window
		idle_runs:            1
		idle_uncertainty_rel: 0.01
		meter_quality_policy: .require_direct
		ci_level:             0.95
		ci_method:            .bootstrap_percentile
		ci_estimator:         .median
		ci_seed:              seed
		ci_resamples:         100
		workload_fn:          stub_trial_workload
		quality_fn:           stub_trial_quality
		user_data:            voidptr(&st_b)
	}
	mut rep_b := run_trial(&ctx, mut m_b, cfg_b)!
	defer {
		rep_b.destroy()
	}
	assert rep_b.is_valid()
	assert math.abs(rep_b.idle_power_watts - 0.4) < 1e-12
	assert math.abs(rep_b.net_j_per_unit.estimate - 0.06) < 1e-12
	assert rep_b.is_direct_measurement
}

fn test_run_trial_negative_cases() ! {
	d := energy.new_domain(1, .package, 0, false)!
	unit := bench.new_functional_unit(1, 'ops')!
	name := bench.new_label('neg-trial')!
	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}

	// 1. .unset meter_quality_policy
	mut st_empty := StubTrialState{}
	mut m_empty := make_trial_meter(d, &st_empty)!
	cfg_unset := TrialConfig{
		name:          name
		scope_domain:  d
		unit:          unit
		measured_runs: 2
		idle_policy:   .none_gross
		ci_level:      0.95
		ci_method:     .student_t
		ci_estimator:  .mean
		workload_fn:   stub_trial_workload
		quality_fn:    stub_trial_quality
	}
	if mut r := run_trial(&ctx, mut m_empty, cfg_unset) {
		r.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	// 2. zero denominator
	samples_z := make_pair_samples(2, 1_000_000_000, 1_000_000_000, 50, .direct_calibrated)
	mut work_z := []u64{len: 2, cap: 2}
	unsafe { work_z.flags.set(.noslices) }
	defer {
		unsafe {
			samples_z.free()
			work_z.free()
		}
	}
	work_z[0] = 0
	work_z[1] = 10
	mut st_z := StubTrialState{
		samples:     samples_z
		work_values: work_z
	}
	mut m_z := make_trial_meter(d, &st_z)!
	cfg_base := TrialConfig{
		name:                 name
		scope_domain:         d
		unit:                 unit
		measured_runs:        2
		idle_policy:          .none_gross
		meter_quality_policy: .require_direct
		ci_level:             0.95
		ci_method:            .student_t
		ci_estimator:         .mean
		workload_fn:          stub_trial_workload
		quality_fn:           stub_trial_quality
		user_data:            voidptr(&st_z)
	}
	if mut r := run_trial(&ctx, mut m_z, cfg_base) {
		r.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_denominator
		errors.destroy_error(err)
	}

	// 3. quality fail
	samples_q := make_pair_samples(2, 1_000_000_000, 1_000_000_000, 50, .direct_calibrated)
	mut work_q := []u64{len: 2, init: u64(5)}
	unsafe { work_q.flags.set(.noslices) }
	mut quals := []bench.QualityObservation{cap: 1}
	unsafe { quals.flags.set(.noslices) }
	defer {
		unsafe {
			samples_q.free()
			work_q.free()
			quals.free()
		}
	}
	quals << bench.QualityObservation{
		checked: true
		passed:  false
	}
	mut st_q := StubTrialState{
		samples:     samples_q
		work_values: work_q
		qualities:   quals
	}
	mut m_q := make_trial_meter(d, &st_q)!
	cfg_q := TrialConfig{
		...cfg_base
		user_data: voidptr(&st_q)
	}
	if mut r := run_trial(&ctx, mut m_q, cfg_q) {
		r.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_quality_failed
		errors.destroy_error(err)
	}

	// 4. estimated meter rejected under .require_direct, allowed under .allow_estimated
	samples_e1 := make_pair_samples(2, 1_000_000_000, 1_000_000_000, 50, .model_estimated)
	mut work_e := []u64{len: 2, init: u64(5)}
	unsafe { work_e.flags.set(.noslices) }
	defer {
		unsafe {
			samples_e1.free()
			work_e.free()
		}
	}
	mut st_e1 := StubTrialState{
		samples:     samples_e1
		work_values: work_e
	}
	mut m_e1 := make_trial_meter(d, &st_e1)!
	cfg_e1 := TrialConfig{
		...cfg_base
		user_data: voidptr(&st_e1)
	}
	if mut r := run_trial(&ctx, mut m_e1, cfg_e1) {
		r.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_meter_not_direct
		errors.destroy_error(err)
	}

	samples_e2 := make_pair_samples(2, 1_000_000_000, 1_000_000_000, 50, .model_estimated)
	defer {
		unsafe { samples_e2.free() }
	}
	mut st_e2 := StubTrialState{
		samples:     samples_e2
		work_values: work_e
	}
	mut m_e2 := make_trial_meter(d, &st_e2)!
	cfg_e2 := TrialConfig{
		...cfg_base
		meter_quality_policy: .allow_estimated
		user_data:            voidptr(&st_e2)
	}
	mut rep_e2 := run_trial(&ctx, mut m_e2, cfg_e2)!
	defer {
		rep_e2.destroy()
	}
	assert !rep_e2.is_direct_measurement

	// 5. canceled context
	mut cctx, mut cancel := bctx.with_cancel_bounded(mut ctx, 4, 4)!
	defer {
		cancel.close()
		cctx.destroy()
	}
	cancel.cancel()
	if mut r := run_trial(&cctx, mut m_empty, cfg_base) {
		r.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_canceled
		errors.destroy_error(err)
	}
}

fn build_synthetic_report(ctx &bctx.Context, d energy.Domain, unit bench.FunctionalUnit, ticks_per_run u64, q bench.QualityObservation) !EnergyReport {
	name := bench.new_label('syn')!
	samples := make_pair_samples(4, 1_000_000_000, 1_000_000_000, ticks_per_run, .direct_calibrated)
	mut work := []u64{len: 4, init: u64(10)}
	unsafe { work.flags.set(.noslices) }
	mut quals := []bench.QualityObservation{cap: 4}
	unsafe { quals.flags.set(.noslices) }
	defer {
		unsafe {
			samples.free()
			work.free()
			quals.free()
		}
	}
	for _ in 0 .. 4 {
		quals << q
	}
	mut st := &StubTrialState{
		samples:     samples
		work_values: work
		qualities:   quals
	}
	defer {
		unsafe { free(st) }
	}
	mut m := make_trial_meter(d, st)!
	return run_trial(ctx, mut m, TrialConfig{
		name:                 name
		scope_domain:         d
		unit:                 unit
		measured_runs:        4
		idle_policy:          .none_gross
		meter_quality_policy: .require_direct
		ci_level:             0.95
		ci_method:            .student_t
		ci_estimator:         .mean
		workload_fn:          stub_trial_workload
		quality_fn:           stub_trial_quality
		user_data:            voidptr(st)
	})
}

fn test_compare_baseline_gates_and_destroy() ! {
	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	d1 := energy.new_domain(1, .package, 0, false)!
	d2 := energy.new_domain(2, .package, 0, false)!
	u1 := bench.new_functional_unit(1, 'ops')!
	u2 := bench.new_functional_unit(1, 'reqs')!
	q_ok := bench.QualityObservation{
		checked:       true
		passed:        true
		has_digest:    true
		output_digest: 42
		has_score:     true
		score:         0.95
	}
	mut base_rep := build_synthetic_report(&ctx, d1, u1, 100, q_ok)!
	defer {
		base_rep.destroy()
	}
	ts := clock.now_utc()
	mut base := new_baseline(&base_rep, ts)!
	defer {
		base.destroy()
		base.destroy() // idempotent
		assert !base.is_valid()
	}
	assert base.is_valid()
	assert base.sample_count() == 4

	mut cand_rep := build_synthetic_report(&ctx, d1, u1, 50, q_ok)!
	defer {
		cand_rep.destroy()
	}
	seed := check.new_seed(1, 2, random.Algorithm.pcg32_v1)!
	cmp_cfg := BaselineCompareConfig{
		analysis_cfg:        analysis.CompareConfig{
			direction:           .lower_is_better
			estimator:           .mean
			decision_rule:       .bootstrap_ci_and_threshold
			quantile_method:     .linear_r7
			outlier_policy:      .none
			alpha:               0.05
			min_effect_ratio:    0.1
			min_samples:         4
			bootstrap_seed:      seed
			bootstrap_resamples: 200
		}
		quality_policy:      .require_digest_match
		max_quality_delta:   0.0
		energy_basis:        .net
		domain_match_policy: .require_same_domain
	}
	cmp := compare_baseline(&base, &cand_rep, cmp_cfg)!
	assert cmp.stats.verdict == .improved
	assert math.abs(cmp.energy_ratio - 0.5) < 1e-12
	assert cmp.quality_equivalent && cmp.domain_matched && cmp.unit_matched

	// Reject unchecked quality and higher_is_better
	bad_q_cfg := BaselineCompareConfig{
		...cmp_cfg
		quality_policy: .unchecked_acknowledged
	}
	if _ := compare_baseline(&base, &cand_rep, bad_q_cfg) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	bad_dir_cfg := BaselineCompareConfig{
		...cmp_cfg
		analysis_cfg: analysis.CompareConfig{
			...cmp_cfg.analysis_cfg
			direction: .higher_is_better
		}
	}
	if _ := compare_baseline(&base, &cand_rep, bad_dir_cfg) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	// Unit mismatch
	mut cand_unit := build_synthetic_report(&ctx, d1, u2, 50, q_ok)!
	defer {
		cand_unit.destroy()
	}
	if _ := compare_baseline(&base, &cand_unit, cmp_cfg) {
		assert false
	} else {
		assert errors.code_of(err) == err_unit_mismatch
		errors.destroy_error(err)
	}

	// Domain mismatch
	mut cand_dom := build_synthetic_report(&ctx, d2, u1, 50, q_ok)!
	defer {
		cand_dom.destroy()
	}
	if _ := compare_baseline(&base, &cand_dom, cmp_cfg) {
		assert false
	} else {
		assert errors.code_of(err) == err_domain_mismatch
		errors.destroy_error(err)
	}

	// Quality mismatch
	q_diff := bench.QualityObservation{
		checked:       true
		passed:        true
		has_digest:    true
		output_digest: 99
		has_score:     true
		score:         0.50
	}
	mut cand_q := build_synthetic_report(&ctx, d1, u1, 50, q_diff)!
	defer {
		cand_q.destroy()
	}
	if _ := compare_baseline(&base, &cand_q, cmp_cfg) {
		assert false
	} else {
		assert errors.code_of(err) == err_quality_mismatch
		errors.destroy_error(err)
	}
}

fn test_all_repetition_quality_welch_mann_whitney_and_idle_provenance() ! {
	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	d := energy.new_domain(1, .package, 0, false)!
	unit := bench.new_functional_unit(1, 'ops')!
	name := bench.new_label('post-rev')!
	q_ok := bench.QualityObservation{
		checked:       true
		passed:        true
		has_digest:    true
		output_digest: 42
		has_score:     true
		score:         0.95
	}
	q_diff := bench.QualityObservation{
		checked:       true
		passed:        true
		has_digest:    true
		output_digest: 99
		has_score:     true
		score:         0.95
	}

	mut base_rep := build_synthetic_report(&ctx, d, unit, 100, q_ok)!
	defer {
		base_rep.destroy()
	}
	ts := clock.now_utc()
	mut base := new_baseline(&base_rep, ts)!
	defer {
		base.destroy()
	}

	// 1. Quality mismatch ONLY on the final repetition of candidate -> err_quality_mismatch
	samples_last := make_pair_samples(4, 1_000_000_000, 1_000_000_000, 50, .direct_calibrated)
	mut work_last := []u64{len: 4, init: u64(10)}
	unsafe { work_last.flags.set(.noslices) }
	mut quals_last := []bench.QualityObservation{cap: 4}
	unsafe { quals_last.flags.set(.noslices) }
	defer {
		unsafe {
			samples_last.free()
			work_last.free()
			quals_last.free()
		}
	}
	quals_last << q_ok
	quals_last << q_ok
	quals_last << q_ok
	quals_last << q_diff
	mut st_last := StubTrialState{
		samples:     samples_last
		work_values: work_last
		qualities:   quals_last
	}
	mut m_last := make_trial_meter(d, &st_last)!
	mut cand_last := run_trial(&ctx, mut m_last, TrialConfig{
		name:                 name
		scope_domain:         d
		unit:                 unit
		measured_runs:        4
		idle_policy:          .none_gross
		meter_quality_policy: .require_direct
		ci_level:             0.95
		ci_method:            .student_t
		ci_estimator:         .mean
		workload_fn:          stub_trial_workload
		quality_fn:           stub_trial_quality
		user_data:            voidptr(&st_last)
	})!
	defer {
		cand_last.destroy()
	}
	welch_cfg := BaselineCompareConfig{
		analysis_cfg:        analysis.CompareConfig{
			direction:           .lower_is_better
			estimator:           .mean
			decision_rule:       .welch_and_threshold
			quantile_method:     .linear_r7
			outlier_policy:      .none
			alpha:               0.05
			min_effect_ratio:    0.1
			min_samples:         4
			bootstrap_seed:      check.Seed{}
			bootstrap_resamples: 0
		}
		quality_policy:      .require_digest_match
		max_quality_delta:   0.0
		energy_basis:        .net
		domain_match_policy: .require_same_domain
	}
	if _ := compare_baseline(&base, &cand_last, welch_cfg) {
		assert false
	} else {
		assert errors.code_of(err) == err_quality_mismatch
		errors.destroy_error(err)
	}

	// 2. Positive compare_baseline for .welch_and_threshold and .mann_whitney_and_threshold
	mut cand_ok := build_synthetic_report(&ctx, d, unit, 50, q_ok)!
	defer {
		cand_ok.destroy()
	}
	cmp_welch := compare_baseline(&base, &cand_ok, welch_cfg)!
	assert cmp_welch.stats.verdict == .improved
	assert math.abs(cmp_welch.energy_ratio - 0.5) < 1e-12

	mw_cfg := BaselineCompareConfig{
		analysis_cfg:        analysis.CompareConfig{
			direction:           .lower_is_better
			estimator:           .median
			decision_rule:       .mann_whitney_and_threshold
			quantile_method:     .linear_r7
			outlier_policy:      .none
			alpha:               0.05
			min_effect_ratio:    0.1
			min_samples:         4
			bootstrap_seed:      check.Seed{}
			bootstrap_resamples: 0
		}
		quality_policy:      .require_digest_match
		max_quality_delta:   0.0
		energy_basis:        .net
		domain_match_policy: .require_same_domain
	}
	cmp_mw := compare_baseline(&base, &cand_ok, mw_cfg)!
	assert cmp_mw.stats.verdict == .improved
	assert math.abs(cmp_mw.energy_ratio - 0.5) < 1e-12

	// 3. .measured_idle_window with .model_estimated idle reads + .direct_calibrated workload reads
	mut samples_idle := []energy.RawCounterSample{cap: 6}
	unsafe { samples_idle.flags.set(.noslices) }
	mut work_idle := []u64{len: 2, init: u64(10)}
	unsafe { work_idle.flags.set(.noslices) }
	defer {
		unsafe {
			samples_idle.free()
			work_idle.free()
		}
	}
	samples_idle << energy.RawCounterSample{
		raw_ticks:       100
		mono_ns:         1_000_000_000
		clock_domain_id: 1
		quality:         .model_estimated
	}
	samples_idle << energy.RawCounterSample{
		raw_ticks:       120
		mono_ns:         2_000_000_000
		clock_domain_id: 1
		quality:         .model_estimated
	}
	samples_idle << energy.RawCounterSample{
		raw_ticks:       200
		mono_ns:         3_000_000_000
		clock_domain_id: 1
		quality:         .direct_calibrated
	}
	samples_idle << energy.RawCounterSample{
		raw_ticks:       300
		mono_ns:         4_000_000_000
		clock_domain_id: 1
		quality:         .direct_calibrated
	}
	samples_idle << energy.RawCounterSample{
		raw_ticks:       400
		mono_ns:         5_000_000_000
		clock_domain_id: 1
		quality:         .direct_calibrated
	}
	samples_idle << energy.RawCounterSample{
		raw_ticks:       500
		mono_ns:         6_000_000_000
		clock_domain_id: 1
		quality:         .direct_calibrated
	}
	mut st_idle := StubTrialState{
		samples:     samples_idle
		work_values: work_idle
	}
	mut m_idle := make_trial_meter(d, &st_idle)!
	mut rep_idle := run_trial(&ctx, mut m_idle, TrialConfig{
		name:                 name
		scope_domain:         d
		unit:                 unit
		measured_runs:        2
		idle_policy:          .measured_idle_window
		idle_runs:            1
		idle_uncertainty_rel: 0.01
		meter_quality_policy: .allow_estimated
		ci_level:             0.95
		ci_method:            .student_t
		ci_estimator:         .mean
		workload_fn:          stub_trial_workload
		quality_fn:           stub_trial_quality
		user_data:            voidptr(&st_idle)
	})!
	defer {
		rep_idle.destroy()
	}
	assert !rep_idle.is_direct_measurement
}

fn make_pareto_cand(name_str string, d energy.Domain, u bench.FunctionalUnit, basis EnergyBasis, stat LatencyStatistic, lat f64, jpu f64, q bench.QualityObservation, direct bool, unc Uncertainty) !ParetoCandidate {
	return ParetoCandidate{
		name:                  bench.new_label(name_str)!
		domain:                d
		unit:                  u
		energy_basis:          basis
		energy_estimator:      .mean
		latency_stat:          stat
		latency_ns:            lat
		j_per_unit:            jpu
		energy_uncertainty:    unc
		quality:               q
		is_direct_measurement: direct
	}
}

fn assert_pareto_cand_exact_eq(a ParetoCandidate, b ParetoCandidate) {
	assert a.name.equals(b.name)
	assert a.domain.equals(b.domain)
	assert a.unit.compatible_with(b.unit)
	assert a.energy_basis == b.energy_basis
	assert a.energy_estimator == b.energy_estimator
	assert a.latency_stat == b.latency_stat
	assert math.f64_bits(a.latency_ns) == math.f64_bits(b.latency_ns)
	assert math.f64_bits(a.j_per_unit) == math.f64_bits(b.j_per_unit)
	assert a.energy_uncertainty.method == b.energy_uncertainty.method
	assert math.f64_bits(a.energy_uncertainty.estimate) == math.f64_bits(b.energy_uncertainty.estimate)
	assert math.f64_bits(a.energy_uncertainty.lower) == math.f64_bits(b.energy_uncertainty.lower)
	assert math.f64_bits(a.energy_uncertainty.upper) == math.f64_bits(b.energy_uncertainty.upper)
	assert math.f64_bits(a.energy_uncertainty.confidence_level) == math.f64_bits(b.energy_uncertainty.confidence_level)
	if math.is_nan(a.energy_uncertainty.instrumentation_rel) {
		assert math.is_nan(b.energy_uncertainty.instrumentation_rel)
	} else {
		assert math.f64_bits(a.energy_uncertainty.instrumentation_rel) == math.f64_bits(b.energy_uncertainty.instrumentation_rel)
	}
	assert a.quality.checked == b.quality.checked && a.quality.passed == b.quality.passed
	assert a.quality.has_digest == b.quality.has_digest
		&& a.quality.output_digest == b.quality.output_digest
	assert a.quality.has_score == b.quality.has_score
		&& math.f64_bits(a.quality.score) == math.f64_bits(b.quality.score)
	assert a.has_quality_score_range == b.has_quality_score_range
		&& math.f64_bits(a.quality_score_max) == math.f64_bits(b.quality_score_max)
	assert a.is_direct_measurement == b.is_direct_measurement
}

fn test_pareto_frontier_2d_empty_single_ties_duplicates_and_destroy() ! {
	d := energy.new_domain(1, .package, 0, false)!
	u := bench.new_functional_unit(1, 'ops')!
	q_pass := bench.QualityObservation{
		checked: true
		passed:  true
	}
	cfg_keep := ParetoConfig{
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
	}
	cfg_dedup := ParetoConfig{
		...cfg_keep
		duplicate_policy: .keep_first_by_index
	}

	// 0. Zero-value ParetoFrontier fails closed
	mut zero_f := ParetoFrontier{}
	assert !zero_f.is_valid()
	assert !zero_f.is_empty()
	assert zero_f.len() == 0
	assert zero_f.point_at(0) == none
	mut dst0 := []ParetoPoint{len: 1, cap: 1}
	unsafe { dst0.flags.set(.noslices) }
	defer {
		unsafe { dst0.free() }
	}
	if _ := zero_f.copy_points_into(mut dst0) {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
	zero_f.destroy()

	// 1. Empty input -> valid empty frontier
	empty_cands := []ParetoCandidate{}
	mut f_empty := pareto_frontier_2d(empty_cands, cfg_keep)!
	defer {
		f_empty.destroy()
		f_empty.destroy()
		assert !f_empty.is_valid()
		assert !f_empty.is_empty()
	}
	assert f_empty.is_valid()
	assert f_empty.is_empty()
	assert f_empty.len() == 0
	assert f_empty.input_count == 0
	assert f_empty.evaluated_count == 0
	assert !f_empty.all_direct_measurements
	assert f_empty.point_at(0) == none
	copied_empty := f_empty.copy_points_into(mut dst0)!
	assert copied_empty == 0

	// 2. Single candidate
	mut single := []ParetoCandidate{cap: 1}
	unsafe { single.flags.set(.noslices) }
	defer {
		unsafe { single.free() }
	}
	single << make_pareto_cand('solo', d, u, .net, .median_ns_per_unit, 12.5, 0.4, q_pass,
		true, Uncertainty{})!
	mut f_single := pareto_frontier_2d(single, cfg_keep)!
	defer {
		f_single.destroy()
	}
	assert f_single.is_valid()
	assert !f_single.is_empty()
	assert f_single.len() == 1
	assert f_single.all_direct_measurements
	p0 := f_single.point_at(0) or {
		assert false
		ParetoPoint{}
	}
	assert p0.orig_idx == 0
	assert p0.name.equals_str('solo')
	assert f_single.point_at(-1) == none
	assert f_single.point_at(1) == none
	mut empty_dst := []ParetoPoint{}
	if _ := f_single.copy_points_into(mut empty_dst) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}
	n_cp := f_single.copy_points_into(mut dst0)!
	assert n_cp == 1
	assert dst0[0].orig_idx == 0

	// 3. Tied latency with distinct j_per_unit, tied j_per_unit with distinct latency,
	//    exact duplicates, and -0.0 vs +0.0 normalization
	neg_zero := -0.0
	mut cands := []ParetoCandidate{cap: 8}
	unsafe { cands.flags.set(.noslices) }
	defer {
		unsafe { cands.free() }
	}
	cands << make_pareto_cand('lat10-hi', d, u, .net, .median_ns_per_unit, 10.0, 5.0, q_pass,
		true, Uncertainty{})! // idx 0: dominated by idx 1 (same lat, lower j)
	cands << make_pareto_cand('lat10-lo-a', d, u, .net, .median_ns_per_unit, 10.0, 2.0, q_pass,
		true, Uncertainty{})! // idx 1: frontier
	cands << make_pareto_cand('lat10-lo-b', d, u, .net, .median_ns_per_unit, 10.0, 2.0, q_pass,
		true, Uncertainty{})! // idx 2: exact duplicate of idx 1
	cands << make_pareto_cand('lat20-tie-j', d, u, .net, .median_ns_per_unit, 20.0, 2.0,
		q_pass, true, Uncertainty{})! // idx 3: dominated by idx 1 (same j, higher lat)
	cands << make_pareto_cand('lat20-best', d, u, .net, .median_ns_per_unit, 20.0, 1.0, q_pass,
		true, Uncertainty{})! // idx 4: frontier
	cands << make_pareto_cand('zero-neg', d, u, .net, .median_ns_per_unit, neg_zero, 4.0,
		q_pass, true, Uncertainty{})! // idx 5: frontier (lat=0, j=4)
	cands << make_pareto_cand('zero-pos', d, u, .net, .median_ns_per_unit, 0.0, 4.0, q_pass,
		true, Uncertainty{})! // idx 6: exact duplicate of idx 5
	cands << make_pareto_cand('lat30-zero-j', d, u, .net, .median_ns_per_unit, 30.0, neg_zero,
		q_pass, true, Uncertainty{})! // idx 7: frontier (lat=30, j=+0.0)

	mut f_keep := pareto_frontier_2d(cands, cfg_keep)!
	defer {
		f_keep.destroy()
		f_keep.destroy() // idempotent double-destroy on non-empty frontier
		assert !f_keep.is_valid()
		assert !f_keep.is_empty()
		assert f_keep.len() == 0
	}
	assert f_keep.len() == 6
	assert f_keep.dominated_count == 2
	assert f_keep.deduplicated_count == 0
	// Non-zero undersized dst buffer fails closed without mutating dst[0]
	mut small_dst := []ParetoPoint{len: 1, cap: 1}
	unsafe { small_dst.flags.set(.noslices) }
	defer {
		unsafe { small_dst.free() }
	}
	small_dst[0] = ParetoPoint{
		orig_idx: 99
	}
	if _ := f_keep.copy_points_into(mut small_dst) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}
	assert small_dst[0].orig_idx == 99
	// Expected order: idx 5 (0,4), idx 6 (0,4), idx 1 (10,2), idx 2 (10,2), idx 4 (20,1), idx 7 (30,0)
	expected_keep := [5, 6, 1, 2, 4, 7]
	defer {
		unsafe { expected_keep.free() }
	}
	for i := 0; i < expected_keep.len; i++ {
		pt := f_keep.point_at(i) or {
			assert false
			ParetoPoint{}
		}
		assert pt.orig_idx == expected_keep[i]
		assert math.f64_bits(pt.latency_ns) != math.f64_bits(neg_zero)
		assert math.f64_bits(pt.j_per_unit) != math.f64_bits(neg_zero)
	}

	mut f_dedup := pareto_frontier_2d(cands, cfg_dedup)!
	defer {
		f_dedup.destroy()
	}
	assert f_dedup.len() == 4
	assert f_dedup.dominated_count == 2
	assert f_dedup.deduplicated_count == 2
	expected_dedup := [5, 1, 4, 7]
	defer {
		unsafe { expected_dedup.free() }
	}
	for i := 0; i < expected_dedup.len; i++ {
		pt := f_dedup.point_at(i) or {
			assert false
			ParetoPoint{}
		}
		assert pt.orig_idx == expected_dedup[i]
	}
}

fn build_variable_duration_report(ctx &bctx.Context, d energy.Domain, u bench.FunctionalUnit, label_str string, dts []u64, tick_step u64, idle_w f64, quals []bench.QualityObservation, meter_q energy.MeasurementQuality) !EnergyReport {
	n := dts.len
	mut samples := []energy.RawCounterSample{cap: n * 2}
	unsafe { samples.flags.set(.noslices) }
	mut work := []u64{len: n, init: u64(10)}
	unsafe { work.flags.set(.noslices) }
	defer {
		unsafe {
			samples.free()
			work.free()
		}
	}
	mut t := u64(1_000_000_000)
	mut ticks := u64(100)
	for i := 0; i < n; i++ {
		samples << energy.RawCounterSample{
			raw_ticks:       ticks
			mono_ns:         t
			clock_domain_id: 1
			quality:         meter_q
		}
		t += dts[i]
		ticks += tick_step
		samples << energy.RawCounterSample{
			raw_ticks:       ticks
			mono_ns:         t
			clock_domain_id: 1
			quality:         meter_q
		}
		t += 1_000_000_000
	}
	mut st := &StubTrialState{
		samples:     samples
		work_values: work
		qualities:   quals
	}
	defer {
		unsafe { free(st) }
	}
	mut m := make_trial_meter(d, st)!
	return run_trial(ctx, mut m, TrialConfig{
		name:                 bench.new_label(label_str)!
		scope_domain:         d
		unit:                 u
		measured_runs:        n
		idle_policy:          if idle_w == 0.0 {
			IdleCalibrationPolicy.none_gross
		} else {
			IdleCalibrationPolicy.explicit_idle_watts
		}
		explicit_idle_watts:  idle_w
		idle_uncertainty_rel: 0.01
		meter_quality_policy: if meter_q == .model_estimated {
			MeterQualityPolicy.allow_estimated
		} else {
			MeterQualityPolicy.require_direct
		}
		ci_level:             0.95
		ci_method:            .student_t
		ci_estimator:         .mean
		workload_fn:          stub_trial_workload
		quality_fn:           stub_trial_quality
		user_data:            voidptr(st)
	})
}

fn test_pareto_frontier_2d_report_bridge_uncertainty_and_quality_filters() ! {
	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	d1 := energy.new_domain(1, .package, 0, false)!
	d2 := energy.new_domain(2, .package, 0, false)!
	u := bench.new_functional_unit(1, 'ops')!

	// Variable durations (work=10): per-unit latencies = [100, 200, 300, 1000] ns/op
	// mean = 400, median = 250, p95 = 895, p99 = 979, max = 1000
	dts := [u64(1000), u64(2000), u64(3000), u64(10000)]
	defer {
		unsafe { dts.free() }
	}
	mut quals_var := []bench.QualityObservation{cap: 4}
	unsafe { quals_var.flags.set(.noslices) }
	defer {
		unsafe { quals_var.free() }
	}
	quals_var << bench.QualityObservation{
		checked:       true
		passed:        true
		has_digest:    true
		output_digest: 55
		has_score:     true
		score:         0.96
	}
	quals_var << bench.QualityObservation{
		checked:       true
		passed:        true
		has_digest:    true
		output_digest: 55
		has_score:     true
		score:         0.92
	}
	quals_var << bench.QualityObservation{
		checked:       true
		passed:        true
		has_digest:    true
		output_digest: 56 // differs -> aggregate clears has_digest
		has_score:     true
		score:         0.98
	}
	quals_var << bench.QualityObservation{
		checked:       true
		passed:        true
		has_digest:    true
		output_digest: 55
		has_score:     true
		score:         0.94
	}
	mut rep_var := build_variable_duration_report(&ctx, d1, u, 'var-rep', dts, 200, 0.0,
		quals_var, .direct_calibrated)!
	defer {
		rep_var.destroy()
	}

	mut c_mean := ParetoCandidate{}
	mut c_med := ParetoCandidate{}
	mut c_p95 := ParetoCandidate{}
	mut c_p99 := ParetoCandidate{}
	mut c_max := ParetoCandidate{}
	pareto_candidate_from_report_into(&rep_var, mut c_mean, .gross, .mean_ns_per_unit)!
	pareto_candidate_from_report_into(&rep_var, mut c_med, .gross, .median_ns_per_unit)!
	pareto_candidate_from_report_into(&rep_var, mut c_p95, .gross, .p95_ns_per_unit)!
	pareto_candidate_from_report_into(&rep_var, mut c_p99, .gross, .p99_ns_per_unit)!
	pareto_candidate_from_report_into(&rep_var, mut c_max, .gross, .max_ns_per_unit)!

	assert math.abs(c_mean.latency_ns - 400.0) < 1e-9
	assert math.abs(c_med.latency_ns - 250.0) < 1e-9
	assert math.abs(c_p95.latency_ns - 895.0) < 1e-9
	assert math.abs(c_p99.latency_ns - 979.0) < 1e-9
	assert math.abs(c_max.latency_ns - 1000.0) < 1e-9
	assert !c_mean.quality.has_digest
	assert c_mean.quality.has_score && math.abs(c_mean.quality.score - 0.92) < 1e-12
	assert c_mean.has_quality_score_range && math.abs(c_mean.quality_score_max - 0.98) < 1e-12
	assert c_mean.energy_estimator == .mean
	assert c_mean.energy_uncertainty.has_statistical_ci()
	assert c_mean.energy_uncertainty.has_instrumentation_uncertainty()

	// ADV-01 regression: report with repetition scores [0.96, 0.92, 0.98, 0.94] has min=0.92, max=0.98.
	// Against reference score 0.92 with tolerance 0.01, upper bound 0.98 violates equivalence across all 5 stats!
	q_ref_092 := bench.QualityObservation{
		checked:   true
		passed:    true
		has_score: true
		score:     0.92
	}
	q_ref_098 := bench.QualityObservation{
		checked:   true
		passed:    true
		has_score: true
		score:     0.98
	}
	q_ref_095 := bench.QualityObservation{
		checked:   true
		passed:    true
		has_score: true
		score:     0.95
	}
	stat_cands := [c_mean, c_med, c_p95, c_p99, c_max]
	defer {
		unsafe { stat_cands.free() }
	}
	mut single_buf := []ParetoCandidate{len: 1, cap: 1}
	unsafe { single_buf.flags.set(.noslices) }
	defer {
		unsafe { single_buf.free() }
	}
	for sc in stat_cands {
		single_buf[0] = sc
		cfg_upper_excl := ParetoConfig{
			energy_basis:          .gross
			energy_estimator:      .mean
			latency_stat:          sc.latency_stat
			unit:                  u
			domain_match_policy:   .require_same_domain
			required_domain:       d1
			meter_quality_policy:  .require_direct
			quality_gate_policy:   .require_equivalent_to_reference
			quality_filter_action: .exclude_ineligible
			reference_quality:     q_ref_092
			equivalence_policy:    .require_score_within_tol
			max_quality_delta:     0.01
			duplicate_policy:      .keep_all
		}
		mut fu := pareto_frontier_2d(single_buf, cfg_upper_excl)!
		assert fu.is_empty() && fu.excluded_by_quality == 1
		fu.destroy()
		if mut fr := pareto_frontier_2d(single_buf, ParetoConfig{
			...cfg_upper_excl
			quality_filter_action: .reject_ineligible
		}) {
			fr.destroy()
			assert false
		} else {
			assert errors.code_of(err) == err_quality_mismatch
			errors.destroy_error(err)
		}
		// Lower-bound violation: ref=0.98, tol=0.01 fails because min_score=0.92
		mut fl := pareto_frontier_2d(single_buf, ParetoConfig{
			...cfg_upper_excl
			reference_quality: q_ref_098
		})!
		assert fl.is_empty() && fl.excluded_by_quality == 1
		fl.destroy()
		// Exact tolerance boundary: ref=0.95, tol=0.031 covers both 0.92 and 0.98
		mut fb := pareto_frontier_2d(single_buf, ParetoConfig{
			...cfg_upper_excl
			reference_quality: q_ref_095
			max_quality_delta: 0.031
		})!
		assert fb.len() == 1
		fb.destroy()
	}

	// Report with net energy clamped to 0.0 => unknown NaN instrumentation_rel preserved verbatim
	dts_clamp := [u64(1_000_000_000), u64(1_000_000_000)]
	defer {
		unsafe { dts_clamp.free() }
	}
	mut quals_ok := []bench.QualityObservation{cap: 2}
	unsafe { quals_ok.flags.set(.noslices) }
	defer {
		unsafe { quals_ok.free() }
	}
	q_ref := bench.QualityObservation{
		checked:       true
		passed:        true
		has_digest:    true
		output_digest: 777
		has_score:     true
		score:         0.95
	}
	quals_ok << q_ref
	quals_ok << q_ref
	// 50 ticks * 0.01 = 0.5 J gross over 1s, idle = 1.0 W => net clamped to 0.0 J => instrumentation_rel = NaN
	mut rep_nan_unc := build_variable_duration_report(&ctx, d1, u, 'clamped-net', dts_clamp,
		50, 1.0, quals_ok, .direct_calibrated)!
	defer {
		rep_nan_unc.destroy()
	}
	mut c_nan_unc := ParetoCandidate{}
	pareto_candidate_from_report_into(&rep_nan_unc, mut c_nan_unc, .net, .mean_ns_per_unit)!
	assert c_nan_unc.j_per_unit == 0.0
	assert math.is_nan(c_nan_unc.energy_uncertainty.instrumentation_rel)
	assert !c_nan_unc.energy_uncertainty.has_instrumentation_uncertainty()
	assert c_nan_unc.energy_uncertainty.has_statistical_ci()
	assert c_nan_unc.quality.has_digest && c_nan_unc.quality.output_digest == 777

	// Quality filter: fast/cheap low-score candidate excluded and CANNOT dominate high-score point
	mut q_cands := []ParetoCandidate{cap: 4}
	unsafe { q_cands.flags.set(.noslices) }
	defer {
		unsafe { q_cands.free() }
	}
	q_low := bench.QualityObservation{
		checked:       true
		passed:        true
		has_digest:    true
		output_digest: 999
		has_score:     true
		score:         0.70
	}
	q_hi := bench.QualityObservation{
		checked:       true
		passed:        true
		has_digest:    true
		output_digest: 777
		has_score:     true
		score:         0.93
	}
	q_cands << make_pareto_cand('low-q-cheat', d1, u, .net, .mean_ns_per_unit, 1.0, 0.001,
		q_low, true, Uncertainty{})!
	q_cands << make_pareto_cand('good-fast', d1, u, .net, .mean_ns_per_unit, 50_000_000.0,
		0.20, q_hi, true, Uncertainty{})!
	q_cands << c_nan_unc // lat=1e8 ns/op, j=0.0, score=0.95, NaN instrumentation_rel
	q_cands << make_pareto_cand('good-dom', d1, u, .net, .mean_ns_per_unit, 150_000_000.0,
		0.10, q_hi, true, Uncertainty{})! // dominated by c_nan_unc

	cfg_min_q := ParetoConfig{
		energy_basis:          .net
		energy_estimator:      .mean
		latency_stat:          .mean_ns_per_unit
		unit:                  u
		domain_match_policy:   .require_same_domain
		required_domain:       d1
		meter_quality_policy:  .require_direct
		quality_gate_policy:   .require_min_score
		quality_filter_action: .exclude_ineligible
		min_quality_score:     0.90
		duplicate_policy:      .keep_all
	}
	mut f_min_q := pareto_frontier_2d(q_cands, cfg_min_q)!
	defer {
		f_min_q.destroy()
	}
	assert f_min_q.input_count == 4
	assert f_min_q.excluded_by_quality == 1
	assert f_min_q.evaluated_count == 3
	assert f_min_q.dominated_count == 1
	assert f_min_q.len() == 2
	pt_a := f_min_q.point_at(0) or {
		assert false
		ParetoPoint{}
	}
	pt_b := f_min_q.point_at(1) or {
		assert false
		ParetoPoint{}
	}
	assert pt_a.name.equals_str('good-fast')
	assert pt_b.name.equals_str('clamped-net')
	assert math.is_nan(pt_b.energy_uncertainty.instrumentation_rel)
	assert pt_b.energy_uncertainty.method == .student_t

	// Same candidates under .reject_ineligible fail closed with err_quality_failed
	cfg_min_q_rej := ParetoConfig{
		...cfg_min_q
		quality_filter_action: .reject_ineligible
	}
	if mut fr := pareto_frontier_2d(q_cands, cfg_min_q_rej) {
		fr.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_quality_failed
		errors.destroy_error(err)
	}

	// Quality equivalence gate (digest match) excludes mismatch under .exclude_ineligible
	cfg_eq_excl := ParetoConfig{
		energy_basis:          .net
		energy_estimator:      .mean
		latency_stat:          .mean_ns_per_unit
		unit:                  u
		domain_match_policy:   .require_same_domain
		required_domain:       d1
		meter_quality_policy:  .require_direct
		quality_gate_policy:   .require_equivalent_to_reference
		quality_filter_action: .exclude_ineligible
		reference_quality:     q_ref
		equivalence_policy:    .require_digest_match
		max_quality_delta:     0.0
		duplicate_policy:      .keep_all
	}
	mut f_eq := pareto_frontier_2d(q_cands, cfg_eq_excl)!
	defer {
		f_eq.destroy()
	}
	assert f_eq.excluded_by_quality == 1
	assert f_eq.len() == 2

	// Quality equivalence gate rejects mismatch under .reject_ineligible
	cfg_eq_rej := ParetoConfig{
		...cfg_eq_excl
		quality_filter_action: .reject_ineligible
	}
	if mut fr := pareto_frontier_2d(q_cands, cfg_eq_rej) {
		fr.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_quality_mismatch
		errors.destroy_error(err)
	}

	// All excluded -> valid empty frontier
	cfg_too_high := ParetoConfig{
		...cfg_min_q
		min_quality_score: 0.999
	}
	mut f_none := pareto_frontier_2d(q_cands, cfg_too_high)!
	defer {
		f_none.destroy()
	}
	assert f_none.is_valid() && f_none.is_empty()
	assert f_none.excluded_by_quality == 4 && f_none.evaluated_count == 0

	// allow_different_domain + allow_estimated sets all_direct_measurements == false
	mut mixed_cands := []ParetoCandidate{cap: 2}
	unsafe { mixed_cands.flags.set(.noslices) }
	defer {
		unsafe { mixed_cands.free() }
	}
	mixed_cands << make_pareto_cand('est-d2', d2, u, .net, .mean_ns_per_unit, 10.0, 2.0,
		q_hi, false, Uncertainty{})!
	mixed_cands << make_pareto_cand('dir-d1', d1, u, .net, .mean_ns_per_unit, 20.0, 1.0,
		q_hi, true, Uncertainty{})!
	mut f_mixed := pareto_frontier_2d(mixed_cands, ParetoConfig{
		energy_basis:          .net
		energy_estimator:      .mean
		latency_stat:          .mean_ns_per_unit
		unit:                  u
		domain_match_policy:   .allow_different_domain
		meter_quality_policy:  .allow_estimated
		quality_gate_policy:   .require_passed
		quality_filter_action: .exclude_ineligible
		duplicate_policy:      .keep_all
	})!
	defer {
		f_mixed.destroy()
	}
	assert f_mixed.len() == 2
	assert !f_mixed.all_direct_measurements
}

fn test_pareto_frontier_2d_negative_fail_closed() ! {
	d1 := energy.new_domain(1, .package, 0, false)!
	d2 := energy.new_domain(2, .package, 0, false)!
	u1 := bench.new_functional_unit(1, 'ops')!
	u2 := bench.new_functional_unit(1, 'reqs')!
	q_pass := bench.QualityObservation{
		checked:       true
		passed:        true
		has_digest:    true
		output_digest: 1
		has_score:     true
		score:         0.95
	}
	good_cfg := ParetoConfig{
		energy_basis:          .net
		energy_estimator:      .mean
		latency_stat:          .mean_ns_per_unit
		unit:                  u1
		domain_match_policy:   .require_same_domain
		required_domain:       d1
		meter_quality_policy:  .require_direct
		quality_gate_policy:   .require_passed
		quality_filter_action: .exclude_ineligible
		duplicate_policy:      .keep_all
	}

	// 1. Unset / invalid ParetoConfig checks
	bad_cfgs := [
		ParetoConfig{},
		ParetoConfig{
			...good_cfg
			energy_basis: .unset
		},
		ParetoConfig{
			...good_cfg
			energy_estimator: .unset
		},
		ParetoConfig{
			...good_cfg
			latency_stat: .unset
		},
		ParetoConfig{
			...good_cfg
			unit: bench.FunctionalUnit{}
		},
		ParetoConfig{
			...good_cfg
			domain_match_policy: .unset
		},
		ParetoConfig{
			...good_cfg
			required_domain: energy.Domain{}
		},
		ParetoConfig{
			...good_cfg
			domain_match_policy: .allow_different_domain
		},
		ParetoConfig{
			...good_cfg
			meter_quality_policy: .unset
		},
		ParetoConfig{
			...good_cfg
			quality_gate_policy: .unset
		},
		ParetoConfig{
			...good_cfg
			quality_filter_action: .unset
		},
		ParetoConfig{
			...good_cfg
			duplicate_policy: .unset
		},
		ParetoConfig{
			...good_cfg
			min_quality_score: 0.5
		},
		ParetoConfig{
			...good_cfg
			reference_quality: q_pass
		},
		ParetoConfig{
			...good_cfg
			quality_gate_policy: .require_min_score
			min_quality_score:   0.9
			reference_quality:   q_pass
		},
		ParetoConfig{
			...good_cfg
			quality_gate_policy: .require_min_score
			min_quality_score:   math.nan()
		},
		ParetoConfig{
			...good_cfg
			quality_gate_policy: .require_equivalent_to_reference
			reference_quality:   q_pass
			equivalence_policy:  .unchecked_acknowledged
		},
		ParetoConfig{
			...good_cfg
			quality_gate_policy: .require_equivalent_to_reference
			reference_quality:   bench.QualityObservation{
				checked:       true
				passed:        true
				has_digest:    true
				output_digest: 1
				has_score:     true
				score:         math.nan()
			}
			equivalence_policy:  .require_digest_match
		},
		ParetoConfig{
			...good_cfg
			quality_gate_policy: .require_equivalent_to_reference
			reference_quality:   bench.QualityObservation{
				checked: true
				passed:  false
			}
			equivalence_policy:  .require_both_passed
		},
	]
	defer {
		unsafe { bad_cfgs.free() }
	}
	empty := []ParetoCandidate{}
	for bc in bad_cfgs {
		if mut f := pareto_frontier_2d(empty, bc) {
			f.destroy()
			assert false
		} else {
			assert errors.code_of(err) == err_invalid_config
			errors.destroy_error(err)
		}
	}

	// 2. Numeric & structural invalid candidate inputs (NaN, +-Inf, negative, invalid Uncertainty)
	base_c := make_pareto_cand('base', d1, u1, .net, .mean_ns_per_unit, 10.0, 1.0, q_pass,
		true, Uncertainty{})!
	bad_input_cands := [
		ParetoCandidate{
			...base_c
			latency_ns: math.nan()
		},
		ParetoCandidate{
			...base_c
			latency_ns: math.inf(1)
		},
		ParetoCandidate{
			...base_c
			latency_ns: math.inf(-1)
		},
		ParetoCandidate{
			...base_c
			latency_ns: -0.001
		},
		ParetoCandidate{
			...base_c
			j_per_unit: math.nan()
		},
		ParetoCandidate{
			...base_c
			j_per_unit: math.inf(1)
		},
		ParetoCandidate{
			...base_c
			j_per_unit: -1e-9
		},
		ParetoCandidate{
			...base_c
			name: bench.Label{}
		},
		ParetoCandidate{
			...base_c
			domain: energy.Domain{}
		},
		ParetoCandidate{
			...base_c
			unit: bench.FunctionalUnit{}
		},
		ParetoCandidate{
			...base_c
			energy_basis: .unset
		},
		ParetoCandidate{
			...base_c
			energy_estimator: .unset
		},
		ParetoCandidate{
			...base_c
			latency_stat: .unset
		},
		ParetoCandidate{
			...base_c
			quality: bench.QualityObservation{
				checked:   true
				passed:    false // even failed quality cannot mask NaN score
				has_score: true
				score:     math.nan()
			}
		},
		ParetoCandidate{
			...base_c
			quality: bench.QualityObservation{
				checked:   true
				passed:    true
				has_score: false
				score:     math.nan()
			}
		},
		ParetoCandidate{
			...base_c
			quality: bench.QualityObservation{
				checked:   true
				passed:    true
				has_score: false
				score:     math.inf(1)
			}
		},
		ParetoCandidate{
			...base_c
			quality: bench.QualityObservation{
				checked:   true
				passed:    true
				has_score: false
				score:     0.5
			}
		},
		ParetoCandidate{
			...base_c
			has_quality_score_range: true
			quality_score_max:       0.90 // < quality.score (0.95)
		},
		ParetoCandidate{
			...base_c
			has_quality_score_range: false
			quality_score_max:       0.95
		},
		ParetoCandidate{
			...base_c
			energy_uncertainty: Uncertainty{
				instrumentation_rel: -0.01
			}
		},
		ParetoCandidate{
			...base_c
			energy_uncertainty: Uncertainty{
				instrumentation_rel: math.inf(1)
			}
		},
		ParetoCandidate{
			...base_c
			energy_uncertainty: Uncertainty{
				estimate: 1.0
				method:   .unset
			}
		},
		ParetoCandidate{
			...base_c
			energy_uncertainty: Uncertainty{
				estimate:         1.0
				lower:            1.2
				upper:            0.8
				confidence_level: 0.95
				method:           .student_t
			}
		},
		ParetoCandidate{
			...base_c
			energy_uncertainty: Uncertainty{
				estimate:         2.0 // disagrees with j_per_unit == 1.0
				lower:            1.8
				upper:            2.2
				confidence_level: 0.95
				method:           .student_t
			}
		},
	]
	defer {
		unsafe { bad_input_cands.free() }
	}
	mut one_cand := []ParetoCandidate{len: 1, cap: 1}
	unsafe { one_cand.flags.set(.noslices) }
	defer {
		unsafe { one_cand.free() }
	}
	for bc in bad_input_cands {
		one_cand[0] = bc
		if mut f := pareto_frontier_2d(one_cand, good_cfg) {
			f.destroy()
			assert false
		} else {
			assert errors.code_of(err) == err_invalid_input
			errors.destroy_error(err)
		}
	}

	// 3. Basis, energy_estimator, latency_stat, unit, domain, and direct-meter mismatches
	one_cand[0] = ParetoCandidate{
		...base_c
		energy_basis: .gross
	}
	if mut f := pareto_frontier_2d(one_cand, good_cfg) {
		f.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_basis_mismatch
		errors.destroy_error(err)
	}

	one_cand[0] = ParetoCandidate{
		...base_c
		energy_estimator: .median
	}
	if mut f := pareto_frontier_2d(one_cand, good_cfg) {
		f.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_basis_mismatch
		errors.destroy_error(err)
	}

	one_cand[0] = ParetoCandidate{
		...base_c
		latency_stat: .p99_ns_per_unit
	}
	if mut f := pareto_frontier_2d(one_cand, good_cfg) {
		f.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_latency_stat_mismatch
		errors.destroy_error(err)
	}

	one_cand[0] = ParetoCandidate{
		...base_c
		unit: u2
	}
	if mut f := pareto_frontier_2d(one_cand, good_cfg) {
		f.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_unit_mismatch
		errors.destroy_error(err)
	}

	one_cand[0] = ParetoCandidate{
		...base_c
		domain: d2
	}
	if mut f := pareto_frontier_2d(one_cand, good_cfg) {
		f.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_domain_mismatch
		errors.destroy_error(err)
	}

	one_cand[0] = ParetoCandidate{
		...base_c
		is_direct_measurement: false
	}
	if mut f := pareto_frontier_2d(one_cand, good_cfg) {
		f.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_meter_not_direct
		errors.destroy_error(err)
	}

	// 4. pareto_candidate_from_report_into fail-closed, .none_gross->.net rejection,
	//    malformed report rejection, mid-quantile cleanup, and full dst atomicity
	zero_rep := EnergyReport{}
	mut dst_cand := base_c
	if _ := pareto_candidate_from_report_into(&zero_rep, mut dst_cand, .net, .mean_ns_per_unit) {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
	assert_pareto_cand_exact_eq(dst_cand, base_c)
	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	// valid_rep uses .none_gross -> requesting .net must fail closed with err_basis_mismatch
	mut valid_rep := build_synthetic_report(&ctx, d1, u1, 100, q_pass)!
	defer {
		valid_rep.destroy()
	}
	if _ := pareto_candidate_from_report_into(&valid_rep, mut dst_cand, .net, .mean_ns_per_unit) {
		assert false
	} else {
		assert errors.code_of(err) == err_basis_mismatch
		errors.destroy_error(err)
	}
	assert_pareto_cand_exact_eq(dst_cand, base_c)
	if _ := pareto_candidate_from_report_into(&valid_rep, mut dst_cand, .unset, .mean_ns_per_unit) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}
	if _ := pareto_candidate_from_report_into(&valid_rep, mut dst_cand, .gross, .unset) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}
	assert_pareto_cand_exact_eq(dst_cand, base_c)

	// ADV-07: malformed EnergyReport (unset CI method with NaN lower) fails closed before canonicalization
	mut bad_rep_samples := []TrialSample{cap: 1}
	unsafe { bad_rep_samples.flags.set(.noslices) }
	defer {
		unsafe { bad_rep_samples.free() }
	}
	bad_rep_samples << TrialSample{
		duration_ns:   1000
		verified_work: 10
		quality:       q_pass
	}
	malformed_rep := EnergyReport{
		name:                  bench.new_label('bad-rep')!
		domain:                d1
		unit:                  u1
		idle_policy:           .none_gross
		ci_estimator:          .mean
		gross_j_per_unit:      Uncertainty{
			estimate: 1.0
			lower:    math.nan()
			upper:    math.inf(1)
			method:   .unset
		}
		quality_all_passed:    true
		reference_quality:     q_pass
		is_direct_measurement: true
		samples:               bad_rep_samples
		valid:                 true
	}
	if _ := pareto_candidate_from_report_into(&malformed_rep, mut dst_cand, .gross, .mean_ns_per_unit) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}
	assert_pareto_cand_exact_eq(dst_cand, base_c)

	// ADV-09: failure on the final repetition of a quantile statistic (after lat_buf allocation)
	mut late_fail_samples := []TrialSample{cap: 3}
	unsafe { late_fail_samples.flags.set(.noslices) }
	defer {
		unsafe { late_fail_samples.free() }
	}
	late_fail_samples << TrialSample{
		duration_ns:   3000
		verified_work: 10
		quality:       q_pass
	}
	late_fail_samples << TrialSample{
		duration_ns:   1000
		verified_work: 10
		quality:       q_pass
	}
	late_fail_samples << TrialSample{
		duration_ns:   2000
		verified_work: 0 // fails on final repetition inside quantile loop
		quality:       q_pass
	}
	late_fail_rep := EnergyReport{
		name:                  bench.new_label('late-fail')!
		domain:                d1
		unit:                  u1
		idle_policy:           .none_gross
		ci_estimator:          .mean
		gross_j_per_unit:      Uncertainty{
			estimate:            0.1
			lower:               0.09
			upper:               0.11
			confidence_level:    0.95
			method:              .student_t
			instrumentation_rel: 0.01
		}
		quality_all_passed:    true
		reference_quality:     q_pass
		is_direct_measurement: true
		samples:               late_fail_samples
		valid:                 true
	}
	if _ := pareto_candidate_from_report_into(&late_fail_rep, mut dst_cand, .gross, .p95_ns_per_unit) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_denominator
		errors.destroy_error(err)
	}
	assert_pareto_cand_exact_eq(dst_cand, base_c)

	// ADV-06: -0.0 in unset Uncertainty confidence_level/bounds normalized to +0.0 bits
	nz := -0.0
	one_cand[0] = ParetoCandidate{
		...base_c
		energy_uncertainty: Uncertainty{
			estimate:            nz
			lower:               nz
			upper:               nz
			confidence_level:    nz
			method:              .unset
			instrumentation_rel: nz
		}
	}
	mut f_nz := pareto_frontier_2d(one_cand, good_cfg)!
	defer {
		f_nz.destroy()
	}
	pt_nz := f_nz.point_at(0) or {
		assert false
		ParetoPoint{}
	}
	assert math.f64_bits(pt_nz.energy_uncertainty.estimate) == u64(0)
	assert math.f64_bits(pt_nz.energy_uncertainty.lower) == u64(0)
	assert math.f64_bits(pt_nz.energy_uncertainty.upper) == u64(0)
	assert math.f64_bits(pt_nz.energy_uncertainty.confidence_level) == u64(0)
	assert math.f64_bits(pt_nz.energy_uncertainty.instrumentation_rel) == u64(0)
}

fn test_pareto_report_bridge_unsorted_variable_work_merge_sizes() ! {
	d := energy.new_domain(1, .package, 0, false)!
	u := bench.new_functional_unit(1, 'ops')!
	q_pass := bench.QualityObservation{
		checked: true
		passed:  true
	}
	// Test both n=17 (1 merge pass, in_a==false copy-back) and n=33 (2 merge passes, in_a==true)
	// with unsorted durations and varying verified_work so per-unit latencies are exact integers 1..n shuffled.
	counts := [17, 33]
	defer {
		unsafe { counts.free() }
	}
	lbl := bench.new_label('unsorted-q')!
	for n in counts {
		mut samples := []TrialSample{cap: n}
		unsafe { samples.flags.set(.noslices) }
		for i := 0; i < n; i++ {
			// Deterministic bijection producing unsorted permutation of 1..n
			val := ((i * 7 + 5) % n) + 1
			work := u64((i % 5) + 1)
			samples << TrialSample{
				duration_ns:   u64(val) * work
				verified_work: work
				quality:       q_pass
			}
		}
		rep := EnergyReport{
			name:                  lbl
			domain:                d
			unit:                  u
			idle_policy:           .none_gross
			ci_estimator:          .mean
			gross_j_per_unit:      Uncertainty{
				estimate:            0.25
				lower:               0.20
				upper:               0.30
				confidence_level:    0.95
				method:              .student_t
				instrumentation_rel: 0.01
			}
			quality_all_passed:    true
			reference_quality:     q_pass
			is_direct_measurement: true
			samples:               samples
			valid:                 true
		}
		mut c_med := ParetoCandidate{}
		mut c_p95 := ParetoCandidate{}
		mut c_p99 := ParetoCandidate{}
		mut c_mean := ParetoCandidate{}
		mut c_max := ParetoCandidate{}
		pareto_candidate_from_report_into(&rep, mut c_med, .gross, .median_ns_per_unit) or {
			unsafe { samples.free() }
			return err
		}
		pareto_candidate_from_report_into(&rep, mut c_p95, .gross, .p95_ns_per_unit) or {
			unsafe { samples.free() }
			return err
		}
		pareto_candidate_from_report_into(&rep, mut c_p99, .gross, .p99_ns_per_unit) or {
			unsafe { samples.free() }
			return err
		}
		pareto_candidate_from_report_into(&rep, mut c_mean, .gross, .mean_ns_per_unit) or {
			unsafe { samples.free() }
			return err
		}
		pareto_candidate_from_report_into(&rep, mut c_max, .gross, .max_ns_per_unit) or {
			unsafe { samples.free() }
			return err
		}
		unsafe { samples.free() }
		// Sorted values are 1, 2, ..., n => R7 quantile(q) = 1 + (n - 1) * q
		exp_med := 1.0 + f64(n - 1) * 0.50
		exp_p95 := 1.0 + f64(n - 1) * 0.95
		exp_p99 := 1.0 + f64(n - 1) * 0.99
		exp_mean := f64(n + 1) * 0.5
		exp_max := f64(n)
		assert math.abs(c_med.latency_ns - exp_med) < 1e-12
		assert math.abs(c_p95.latency_ns - exp_p95) < 1e-12
		assert math.abs(c_p99.latency_ns - exp_p99) < 1e-12
		assert math.abs(c_mean.latency_ns - exp_mean) < 1e-12
		assert math.abs(c_max.latency_ns - exp_max) < 1e-12
	}
}

fn test_run_trial_rejects_non_finite_quality_score_and_pareto_rejects_dirty_domain() ! {
	d := energy.new_domain(1, .package, 0, false)!
	unit := bench.new_functional_unit(1, 'ops')!
	name := bench.new_label('bad-q-score')!
	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}

	samples := make_pair_samples(2, 1_000_000_000, 1_000_000_000, 100, .direct_calibrated)
	mut work := []u64{len: 2, init: u64(10)}
	unsafe { work.flags.set(.noslices) }
	mut quals_nan := []bench.QualityObservation{cap: 2}
	unsafe { quals_nan.flags.set(.noslices) }
	quals_nan << bench.QualityObservation{
		checked:   true
		passed:    true
		has_score: true
		score:     math.nan()
	}
	quals_nan << bench.QualityObservation{
		checked:   true
		passed:    true
		has_score: true
		score:     0.95
	}
	defer {
		unsafe {
			samples.free()
			work.free()
			quals_nan.free()
		}
	}
	mut st := StubTrialState{
		samples:     samples
		work_values: work
		qualities:   quals_nan
	}
	mut m := make_trial_meter(d, &st)!
	cfg := TrialConfig{
		name:                 name
		scope_domain:         d
		unit:                 unit
		warmup_runs:          0
		measured_runs:        2
		idle_policy:          .none_gross
		explicit_idle_watts:  0.0
		idle_runs:            0
		idle_uncertainty_rel: 0.0
		meter_quality_policy: .require_direct
		ci_level:             0.95
		ci_method:            .student_t
		ci_estimator:         .mean
		ci_seed:              check.Seed{}
		ci_resamples:         0
		workload_fn:          stub_trial_workload
		quality_fn:           stub_trial_quality
		user_data:            voidptr(&st)
	}
	if mut rep := run_trial(&ctx, mut m, cfg) {
		rep.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}

	// Malformed score on a later repetition (i == 1) and absent-score with non-zero payload must also fail.
	samples2 := make_pair_samples(2, 1_000_000_000, 1_000_000_000, 100, .direct_calibrated)
	mut quals_late := []bench.QualityObservation{cap: 2}
	unsafe { quals_late.flags.set(.noslices) }
	quals_late << bench.QualityObservation{
		checked:   true
		passed:    true
		has_score: true
		score:     0.95
	}
	quals_late << bench.QualityObservation{
		checked:   true
		passed:    true
		has_score: false
		score:     0.5
	}
	defer {
		unsafe {
			samples2.free()
			quals_late.free()
		}
	}
	mut st2 := StubTrialState{
		samples:     samples2
		work_values: work
		qualities:   quals_late
	}
	mut m2 := make_trial_meter(d, &st2)!
	cfg2 := TrialConfig{
		...cfg
		user_data: voidptr(&st2)
	}
	if mut rep := run_trial(&ctx, mut m2, cfg2) {
		rep.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}

	// check_quality_equivalence must reject NaN score payloads under .require_both_passed and .require_digest_match.
	q_clean := bench.QualityObservation{
		checked:       true
		passed:        true
		has_digest:    true
		output_digest: u64(0x42)
		has_score:     true
		score:         0.99
	}
	q_nan_digest := bench.QualityObservation{
		checked:       true
		passed:        true
		has_digest:    true
		output_digest: u64(0x42)
		has_score:     true
		score:         math.nan()
	}
	if _ := check_quality_equivalence(q_clean, q_nan_digest, .require_both_passed, 0.0) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}
	if _ := check_quality_equivalence(q_clean, q_nan_digest, .require_digest_match, 0.0) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}

	// ParetoConfig with allow_different_domain must reject any non-zero required_domain field independently.
	dirty_domains := [
		energy.Domain{
			id: 1
		},
		energy.Domain{
			kind: .package
		},
		energy.Domain{
			parent_id: 2
		},
		energy.Domain{
			has_parent: true
		},
	]
	defer {
		unsafe { dirty_domains.free() }
	}
	for dd in dirty_domains {
		bad_pcfg := ParetoConfig{
			energy_basis:          .gross
			energy_estimator:      .mean
			latency_stat:          .mean_ns_per_unit
			unit:                  unit
			domain_match_policy:   .allow_different_domain
			required_domain:       dd
			meter_quality_policy:  .require_direct
			quality_gate_policy:   .require_passed
			quality_filter_action: .exclude_ineligible
			duplicate_policy:      .keep_all
		}
		if _ := bad_pcfg.validate() {
			assert false
		} else {
			assert errors.code_of(err) == err_invalid_config
			errors.destroy_error(err)
		}
	}
}
