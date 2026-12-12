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
