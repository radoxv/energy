module trials

import base.context as bctx
import base.errors
import bench
import energy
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
