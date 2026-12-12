module main

import base.clock
import base.context as bctx
import base.errors
import bench
import bench.analysis
import check
import drift_v
import energy
import energy.trials
import kernels.random
import x.json2

struct DriftTrialStub {
mut:
	samples []energy.RawCounterSample
	idx     int
	work    u64
	qual    bench.QualityObservation
}

fn drift_trials_read(user_data voidptr) !energy.RawCounterSample {
	mut st := unsafe { &DriftTrialStub(user_data) }
	if st.idx >= st.samples.len {
		return errors.new_literal(energy.err_provider_failed, .unavailable, 'no more drift samples')
	}
	s := st.samples[st.idx]
	st.idx++
	return s
}

fn drift_trials_workload(ctx &bctx.Context, user_data voidptr) !u64 {
	_ = ctx
	st := unsafe { &DriftTrialStub(user_data) }
	return st.work
}

fn drift_trials_quality(user_data voidptr) !bench.QualityObservation {
	st := unsafe { &DriftTrialStub(user_data) }
	return st.qual
}

fn make_drift_samples(n_pairs int, tick_step u64, qual energy.MeasurementQuality) []energy.RawCounterSample {
	mut arr := []energy.RawCounterSample{cap: n_pairs * 2}
	unsafe { arr.flags.set(.noslices) }
	mut t := u64(1_000_000_000)
	mut ticks := u64(100)
	for _ in 0 .. n_pairs {
		arr << energy.RawCounterSample{
			raw_ticks:       ticks
			mono_ns:         t
			clock_domain_id: 1
			quality:         qual
		}
		t += 1_000_000_000
		ticks += tick_step
		arr << energy.RawCounterSample{
			raw_ticks:       ticks
			mono_ns:         t
			clock_domain_id: 1
			quality:         qual
		}
		t += 1_000_000_000
	}
	return arr
}

fn make_drift_meter(d energy.Domain, st &DriftTrialStub) !energy.Meter {
	return energy.new_meter(energy.MeterConfig{
		domain:                      d
		counter:                     energy.CounterSpec{
			width_bits:             32
			max_raw:                u64(0xffffffff)
			joules_per_tick:        0.01
			wrap_policy:            .reject_wrap
			max_sample_interval_ns: 0
		}
		read_fn:                     drift_trials_read
		user_data:                   voidptr(st)
		clock_domain_id:             1
		calibration_uncertainty_rel: 0.01
	})
}

fn build_drift_report(d energy.Domain, unit bench.FunctionalUnit, n_runs int, tick_step u64, q bench.QualityObservation) !trials.EnergyReport {
	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	samples := make_drift_samples(n_runs, tick_step, .direct_calibrated)
	mut st := DriftTrialStub{
		samples: samples
		work:    10
		qual:    q
	}
	defer {
		unsafe { st.samples.free() }
	}
	mut m := make_drift_meter(d, &st)!
	return trials.run_trial(&ctx, mut m, trials.TrialConfig{
		name:                 bench.new_label('drift-rep')!
		scope_domain:         d
		unit:                 unit
		measured_runs:        n_runs
		idle_policy:          .none_gross
		meter_quality_policy: .require_direct
		ci_level:             0.95
		ci_method:            .student_t
		ci_estimator:         .mean
		workload_fn:          drift_trials_workload
		quality_fn:           drift_trials_quality
		user_data:            voidptr(&st)
	})
}

fn run_trials_case(mut ctx drift_v.DriftContext, case_id string) ! {
	op := ctx.when_str(case_id, 'operation')!
	mut ok := true
	mut err_code := ''
	mut category := ''
	mut status := ''
	mut int_out := i64(0)
	mut int_sec := i64(0)
	mut float_out := 0.0
	mut float_sec := 0.0
	mut bool_out := false
	mut bool_sec := false
	mut text_out := ''
	observed_writes := []string{}

	d1 := energy.new_domain(1, .package, 0, false)!
	d2 := energy.new_domain(2, .package, 0, false)!
	u1 := bench.new_functional_unit(1, 'ops')!
	u2 := bench.new_functional_unit(1, 'reqs')!
	q_pass := bench.QualityObservation{
		checked:       true
		passed:        true
		has_digest:    true
		output_digest: 777
	}

	match op {
		'trials_run_basic' {
			n_runs := int(ctx.when_int(case_id, 'int_input')!)
			mut bctx_root := bctx.background()
			defer {
				bctx_root.destroy()
			}
			samples := make_drift_samples(n_runs, 300, .direct_calibrated)
			mut st := DriftTrialStub{
				samples: samples
				work:    10
				qual:    q_pass
			}
			defer {
				unsafe { st.samples.free() }
			}
			mut m := make_drift_meter(d1, &st)!
			cfg := trials.TrialConfig{
				name:                 bench.new_label('drift-basic')!
				scope_domain:         d1
				unit:                 u1
				warmup_runs:          2
				measured_runs:        n_runs
				idle_policy:          .explicit_idle_watts
				explicit_idle_watts:  0.4
				idle_uncertainty_rel: 0.01
				meter_quality_policy: .require_direct
				ci_level:             0.95
				ci_method:            .student_t
				ci_estimator:         .mean
				workload_fn:          drift_trials_workload
				quality_fn:           drift_trials_quality
				user_data:            voidptr(&st)
			}
			mut rep := trials.run_trial(&bctx_root, mut m, cfg)!
			defer {
				rep.destroy()
			}
			int_out = i64(rep.sample_count())
			float_out = rep.net_j_per_unit.estimate
			bool_out = rep.quality_all_passed
			bool_sec = rep.is_direct_measurement
		}
		'trials_unset_policy' {
			mut bctx_root := bctx.background()
			defer {
				bctx_root.destroy()
			}
			mut st := DriftTrialStub{}
			mut m := make_drift_meter(d1, &st)!
			cfg := trials.TrialConfig{
				name:          bench.new_label('drift-unset')!
				scope_domain:  d1
				unit:          u1
				measured_runs: 2
				idle_policy:   .none_gross
				ci_level:      0.95
				ci_method:     .student_t
				ci_estimator:  .mean
				workload_fn:   drift_trials_workload
				quality_fn:    drift_trials_quality
				user_data:     voidptr(&st)
			}
			if mut rep := trials.run_trial(&bctx_root, mut m, cfg) {
				rep.destroy()
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'trials_invalid_student_t_seed' {
			seed := check.new_seed(1, 2, random.Algorithm.pcg32_v1)!
			cfg := trials.TrialConfig{
				name:                 bench.new_label('drift-bad-t')!
				scope_domain:         d1
				unit:                 u1
				measured_runs:        2
				idle_policy:          .none_gross
				meter_quality_policy: .require_direct
				ci_level:             0.95
				ci_method:            .student_t
				ci_estimator:         .mean
				ci_seed:              seed
				workload_fn:          drift_trials_workload
				quality_fn:           drift_trials_quality
			}
			if _ := cfg.validate() {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'trials_zero_denominator' {
			mut bctx_root := bctx.background()
			defer {
				bctx_root.destroy()
			}
			samples := make_drift_samples(2, 100, .direct_calibrated)
			mut st := DriftTrialStub{
				samples: samples
				work:    0
				qual:    q_pass
			}
			defer {
				unsafe { st.samples.free() }
			}
			mut m := make_drift_meter(d1, &st)!
			cfg := trials.TrialConfig{
				name:                 bench.new_label('drift-zero-den')!
				scope_domain:         d1
				unit:                 u1
				measured_runs:        2
				idle_policy:          .none_gross
				meter_quality_policy: .require_direct
				ci_level:             0.95
				ci_method:            .student_t
				ci_estimator:         .mean
				workload_fn:          drift_trials_workload
				quality_fn:           drift_trials_quality
				user_data:            voidptr(&st)
			}
			if mut rep := trials.run_trial(&bctx_root, mut m, cfg) {
				rep.destroy()
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'trials_quality_failed' {
			mut bctx_root := bctx.background()
			defer {
				bctx_root.destroy()
			}
			samples := make_drift_samples(2, 100, .direct_calibrated)
			mut st := DriftTrialStub{
				samples: samples
				work:    10
				qual:    bench.QualityObservation{
					checked: true
					passed:  false
				}
			}
			defer {
				unsafe { st.samples.free() }
			}
			mut m := make_drift_meter(d1, &st)!
			cfg := trials.TrialConfig{
				name:                 bench.new_label('drift-q-fail')!
				scope_domain:         d1
				unit:                 u1
				measured_runs:        2
				idle_policy:          .none_gross
				meter_quality_policy: .require_direct
				ci_level:             0.95
				ci_method:            .student_t
				ci_estimator:         .mean
				workload_fn:          drift_trials_workload
				quality_fn:           drift_trials_quality
				user_data:            voidptr(&st)
			}
			if mut rep := trials.run_trial(&bctx_root, mut m, cfg) {
				rep.destroy()
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'trials_require_direct_rejects_estimated' {
			mut bctx_root := bctx.background()
			defer {
				bctx_root.destroy()
			}
			samples := make_drift_samples(2, 100, .model_estimated)
			mut st := DriftTrialStub{
				samples: samples
				work:    10
				qual:    q_pass
			}
			defer {
				unsafe { st.samples.free() }
			}
			mut m := make_drift_meter(d1, &st)!
			cfg := trials.TrialConfig{
				name:                 bench.new_label('drift-est')!
				scope_domain:         d1
				unit:                 u1
				measured_runs:        2
				idle_policy:          .none_gross
				meter_quality_policy: .require_direct
				ci_level:             0.95
				ci_method:            .student_t
				ci_estimator:         .mean
				workload_fn:          drift_trials_workload
				quality_fn:           drift_trials_quality
				user_data:            voidptr(&st)
			}
			if mut rep := trials.run_trial(&bctx_root, mut m, cfg) {
				rep.destroy()
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'trials_canceled_context' {
			mut bctx_root := bctx.background()
			defer {
				bctx_root.destroy()
			}
			mut cctx, mut cancel := bctx.with_cancel_bounded(mut bctx_root, 4, 4)!
			defer {
				cancel.close()
				cctx.destroy()
			}
			cancel.cancel()
			mut st := DriftTrialStub{}
			mut m := make_drift_meter(d1, &st)!
			cfg := trials.TrialConfig{
				name:                 bench.new_label('drift-cancel')!
				scope_domain:         d1
				unit:                 u1
				measured_runs:        2
				idle_policy:          .none_gross
				meter_quality_policy: .require_direct
				ci_level:             0.95
				ci_method:            .student_t
				ci_estimator:         .mean
				workload_fn:          drift_trials_workload
				quality_fn:           drift_trials_quality
				user_data:            voidptr(&st)
			}
			if mut rep := trials.run_trial(&cctx, mut m, cfg) {
				rep.destroy()
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'trials_compare_improved', 'trials_compare_unchecked_rejected',
		'trials_compare_quality_mismatch', 'trials_compare_unit_mismatch',
		'trials_compare_domain_mismatch' {
			mut base_rep := build_drift_report(d1, u1, 4, 100, q_pass)!
			defer {
				base_rep.destroy()
			}
			mut base := trials.new_baseline(&base_rep, clock.now_utc())!
			defer {
				base.destroy()
			}
			cand_dom := if op == 'trials_compare_domain_mismatch' { d2 } else { d1 }
			cand_unit := if op == 'trials_compare_unit_mismatch' { u2 } else { u1 }
			cand_qual := if op == 'trials_compare_quality_mismatch' {
				bench.QualityObservation{
					checked:       true
					passed:        true
					has_digest:    true
					output_digest: 888
				}
			} else {
				q_pass
			}
			mut cand_rep := build_drift_report(cand_dom, cand_unit, 4, 50, cand_qual)!
			defer {
				cand_rep.destroy()
			}
			seed := check.new_seed(1, 2, random.Algorithm.pcg32_v1)!
			q_pol := if op == 'trials_compare_unchecked_rejected' {
				bench.QualityEquivalencePolicy.unchecked_acknowledged
			} else {
				bench.QualityEquivalencePolicy.require_digest_match
			}
			cmp_cfg := trials.BaselineCompareConfig{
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
				quality_policy:      q_pol
				max_quality_delta:   0.0
				energy_basis:        .net
				domain_match_policy: .require_same_domain
			}
			if cmp := trials.compare_baseline(&base, &cand_rep, cmp_cfg) {
				status = cmp.stats.verdict.str()
				float_out = cmp.energy_ratio
				bool_out = cmp.quality_equivalent
				bool_sec = cmp.domain_matched && cmp.unit_matched
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		else {
			return error('unsupported operation: ${op}')
		}
	}

	mut obs_map := map[string]json2.Any{}
	obs_map['ok'] = json2.Any(ok)
	obs_map['error_code'] = json2.Any(err_code)
	obs_map['category'] = json2.Any(category)
	obs_map['status'] = json2.Any(status)
	obs_map['int_output'] = json2.Any(int_out)
	obs_map['int_secondary'] = json2.Any(int_sec)
	obs_map['float_output'] = json2.Any(float_out)
	obs_map['float_secondary'] = json2.Any(float_sec)
	obs_map['bool_output'] = json2.Any(bool_out)
	obs_map['bool_secondary'] = json2.Any(bool_sec)
	obs_map['text_output'] = json2.Any(text_out)
	obs := json2.Any(obs_map).json_str()
	defer {
		unsafe {
			obs.free()
			if err_code != '' {
				err_code.free()
			}
			if text_out != '' {
				text_out.free()
			}
		}
	}
	ctx.check_projection(case_id, obs)!
	if !ctx.in_mutation {
		payload := json2.decode[json2.Any](obs)!
		ctx.record_observation_with_writes(case_id, payload, observed_writes)
	}
}

fn test_energy_trials_contract() ! {
	cases := [
		'trial-warmup-idle-and-j-per-unit-value',
		'trial-unset-meter-quality-policy-fails-closed',
		'trial-student-t-with-seed-rejected-by-validate',
		'trial-zero-denominator-rejected',
		'trial-quality-failure-rejected',
		'trial-estimated-meter-rejected-when-direct-required',
		'trial-canceled-context-rejected',
		'baseline-compare-equivalent-quality-improved',
		'baseline-compare-unchecked-quality-policy-rejected',
		'baseline-compare-quality-mismatch-rejected',
		'baseline-compare-unit-mismatch-rejected',
		'baseline-compare-domain-mismatch-rejected',
	]
	outcome := drift_v.run_drift_case(drift_v.RunOptions{
		contract: 'energy-trials'
		test:     'tools.drift.tests.energy_trials_drift_test#test_energy_trials_contract'
		cases:    cases
	}, fn (mut ctx drift_v.DriftContext) ! {
		for cid in ctx.cases {
			run_trials_case(mut ctx, cid)!
		}
	})!
	assert outcome == 'passed'
}
