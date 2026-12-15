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
import math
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

fn build_drift_report_with_idle(name_str string, d energy.Domain, unit bench.FunctionalUnit, n_runs int, tick_step u64, idle_w f64, q bench.QualityObservation) !trials.EnergyReport {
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
		name:                 bench.new_label(name_str)!
		scope_domain:         d
		unit:                 unit
		measured_runs:        n_runs
		idle_policy:          if idle_w == 0.0 {
			trials.IdleCalibrationPolicy.none_gross
		} else {
			trials.IdleCalibrationPolicy.explicit_idle_watts
		}
		explicit_idle_watts:  idle_w
		idle_uncertainty_rel: 0.01
		meter_quality_policy: .require_direct
		ci_level:             0.95
		ci_method:            .student_t
		ci_estimator:         .mean
		workload_fn:          drift_trials_workload
		quality_fn:           drift_trials_quality
		user_data:            voidptr(&st)
	})
}

fn format_frontier_names(f &trials.ParetoFrontier) !string {
	mut out := []u8{cap: 64}
	unsafe { out.flags.set(.noslices) }
	defer {
		unsafe { out.free() }
	}
	mut scratch := []u8{len: 64, cap: 64}
	unsafe { scratch.flags.set(.noslices) }
	defer {
		unsafe { scratch.free() }
	}
	for i := 0; i < f.len(); i++ {
		pt := f.point_at(i) or { return error('missing frontier point') }
		if i > 0 {
			out << u8(`,`)
		}
		n := pt.name.format_into(mut scratch)!
		for j := 0; j < n; j++ {
			out << scratch[j]
		}
	}
	return out.bytestr()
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
		'trials_pareto_basic' {
			// Build a clamped-net EnergyReport whose net instrumentation_rel is NaN (unknown)
			mut clamped_rep := build_drift_report_with_idle('clamped', d1, u1, 2, 50,
				1.0, q_pass)!
			defer {
				clamped_rep.destroy()
			}
			mut c_clamped := trials.ParetoCandidate{}
			trials.pareto_candidate_from_report_into(&clamped_rep, mut c_clamped, .net,
				.mean_ns_per_unit)!
			unc_fast := trials.Uncertainty{
				estimate:            0.40
				lower:               0.35
				upper:               0.45
				confidence_level:    0.95
				method:              .student_t
				instrumentation_rel: 0.02
			}
			mut cands := []trials.ParetoCandidate{cap: 5}
			unsafe { cands.flags.set(.noslices) }
			defer {
				unsafe { cands.free() }
			}
			cands << trials.ParetoCandidate{
				name:                  bench.new_label('dom-tie-lat')!
				domain:                d1
				unit:                  u1
				energy_basis:          .net
				energy_estimator:      .mean
				latency_stat:          .mean_ns_per_unit
				latency_ns:            50.0
				j_per_unit:            0.80
				quality:               q_pass
				is_direct_measurement: true
			}
			cands << trials.ParetoCandidate{
				name:                  bench.new_label('mid')!
				domain:                d1
				unit:                  u1
				energy_basis:          .net
				energy_estimator:      .mean
				latency_stat:          .mean_ns_per_unit
				latency_ns:            120.0
				j_per_unit:            0.20
				quality:               q_pass
				is_direct_measurement: true
			}
			cands << c_clamped // lat=1e8 ns/op, j=0.0, NaN instrumentation_rel, student_t CI
			cands << trials.ParetoCandidate{
				name:                  bench.new_label('fast')!
				domain:                d1
				unit:                  u1
				energy_basis:          .net
				energy_estimator:      .mean
				latency_stat:          .mean_ns_per_unit
				latency_ns:            50.0
				j_per_unit:            0.40
				energy_uncertainty:    unc_fast
				quality:               q_pass
				is_direct_measurement: true
			}
			cands << trials.ParetoCandidate{
				name:                  bench.new_label('dom-tie-j')!
				domain:                d1
				unit:                  u1
				energy_basis:          .net
				energy_estimator:      .mean
				latency_stat:          .mean_ns_per_unit
				latency_ns:            200.0
				j_per_unit:            0.20
				quality:               q_pass
				is_direct_measurement: true
			}
			mut f := trials.pareto_frontier_2d(cands, trials.ParetoConfig{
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
			})!
			defer {
				f.destroy()
			}
			p0 := f.point_at(0) or { return error('missing p0') }
			p2 := f.point_at(2) or { return error('missing p2') }
			int_out = i64(f.len())
			int_sec = i64(f.dominated_count)
			float_out = p0.latency_ns
			float_sec = p2.j_per_unit
			bool_out = p0.energy_uncertainty.has_statistical_ci()
				&& math.abs(p0.energy_uncertainty.lower - 0.35) < 1e-12
				&& math.abs(p0.energy_uncertainty.upper - 0.45) < 1e-12
				&& f.all_direct_measurements
			bool_sec = p2.energy_uncertainty.has_statistical_ci()
				&& !p2.energy_uncertainty.has_instrumentation_uncertainty()
				&& math.is_nan(p2.energy_uncertainty.instrumentation_rel)
			text_out = format_frontier_names(&f)!
		}
		'trials_pareto_duplicates' {
			nz := -0.0
			mut cands := []trials.ParetoCandidate{cap: 2}
			unsafe { cands.flags.set(.noslices) }
			defer {
				unsafe { cands.free() }
			}
			cands << trials.ParetoCandidate{
				name:                  bench.new_label('dup-a')!
				domain:                d1
				unit:                  u1
				energy_basis:          .net
				energy_estimator:      .mean
				latency_stat:          .median_ns_per_unit
				latency_ns:            nz
				j_per_unit:            1.0
				quality:               q_pass
				is_direct_measurement: true
			}
			cands << trials.ParetoCandidate{
				name:                  bench.new_label('dup-b')!
				domain:                d1
				unit:                  u1
				energy_basis:          .net
				energy_estimator:      .mean
				latency_stat:          .median_ns_per_unit
				latency_ns:            0.0
				j_per_unit:            1.0
				quality:               q_pass
				is_direct_measurement: true
			}
			base_cfg := trials.ParetoConfig{
				energy_basis:          .net
				energy_estimator:      .mean
				latency_stat:          .median_ns_per_unit
				unit:                  u1
				domain_match_policy:   .require_same_domain
				required_domain:       d1
				meter_quality_policy:  .require_direct
				quality_gate_policy:   .require_passed
				quality_filter_action: .exclude_ineligible
				duplicate_policy:      .keep_all
			}
			mut fk := trials.pareto_frontier_2d(cands, base_cfg)!
			defer {
				fk.destroy()
			}
			mut fd := trials.pareto_frontier_2d(cands, trials.ParetoConfig{
				...base_cfg
				duplicate_policy: .keep_first_by_index
			})!
			defer {
				fd.destroy()
			}
			empty := []trials.ParetoCandidate{}
			mut fe := trials.pareto_frontier_2d(empty, base_cfg)!
			defer {
				fe.destroy()
			}
			p0 := fd.point_at(0) or { return error('missing fd p0') }
			int_out = i64(fk.len())
			int_sec = i64(fd.len())
			bool_out = p0.orig_idx == 0 && fd.deduplicated_count == 1
				&& math.f64_bits(p0.latency_ns) == u64(0)
			bool_sec = fe.is_valid() && fe.is_empty() && fe.len() == 0
		}
		'trials_pareto_quality_filter' {
			q_low := bench.QualityObservation{
				checked:       true
				passed:        true
				has_digest:    true
				output_digest: 999
				has_score:     true
				score:         0.60
			}
			q_hi := bench.QualityObservation{
				checked:       true
				passed:        true
				has_digest:    true
				output_digest: 777
				has_score:     true
				score:         0.95
			}
			mut cands := []trials.ParetoCandidate{cap: 3}
			unsafe { cands.flags.set(.noslices) }
			defer {
				unsafe { cands.free() }
			}
			cands << trials.ParetoCandidate{
				name:                  bench.new_label('low-q')!
				domain:                d1
				unit:                  u1
				energy_basis:          .net
				energy_estimator:      .mean
				latency_stat:          .mean_ns_per_unit
				latency_ns:            1.0
				j_per_unit:            0.01
				quality:               q_low
				is_direct_measurement: true
			}
			cands << trials.ParetoCandidate{
				name:                  bench.new_label('ok-fast')!
				domain:                d1
				unit:                  u1
				energy_basis:          .net
				energy_estimator:      .mean
				latency_stat:          .mean_ns_per_unit
				latency_ns:            10.0
				j_per_unit:            0.50
				quality:               q_hi
				is_direct_measurement: true
			}
			cands << trials.ParetoCandidate{
				name:                    bench.new_label('ok-lean')!
				domain:                  d1
				unit:                    u1
				energy_basis:            .net
				energy_estimator:        .mean
				latency_stat:            .mean_ns_per_unit
				latency_ns:              20.0
				j_per_unit:              0.25
				quality:                 q_hi
				has_quality_score_range: true
				quality_score_max:       0.99
				is_direct_measurement:   true
			}
			mut fm := trials.pareto_frontier_2d(cands, trials.ParetoConfig{
				energy_basis:          .net
				energy_estimator:      .mean
				latency_stat:          .mean_ns_per_unit
				unit:                  u1
				domain_match_policy:   .require_same_domain
				required_domain:       d1
				meter_quality_policy:  .require_direct
				quality_gate_policy:   .require_min_score
				quality_filter_action: .exclude_ineligible
				min_quality_score:     0.90
				duplicate_policy:      .keep_all
			})!
			defer {
				fm.destroy()
			}
			mut feq := trials.pareto_frontier_2d(cands, trials.ParetoConfig{
				energy_basis:          .net
				energy_estimator:      .mean
				latency_stat:          .mean_ns_per_unit
				unit:                  u1
				domain_match_policy:   .require_same_domain
				required_domain:       d1
				meter_quality_policy:  .require_direct
				quality_gate_policy:   .require_equivalent_to_reference
				quality_filter_action: .exclude_ineligible
				reference_quality:     q_pass
				equivalence_policy:    .require_digest_match
				max_quality_delta:     0.0
				duplicate_policy:      .keep_all
			})!
			defer {
				feq.destroy()
			}
			// Two-sided score tolerance excludes ok-lean because quality_score_max 0.99 > 0.95 + 0.01
			mut ftol := trials.pareto_frontier_2d(cands, trials.ParetoConfig{
				energy_basis:          .net
				energy_estimator:      .mean
				latency_stat:          .mean_ns_per_unit
				unit:                  u1
				domain_match_policy:   .require_same_domain
				required_domain:       d1
				meter_quality_policy:  .require_direct
				quality_gate_policy:   .require_equivalent_to_reference
				quality_filter_action: .exclude_ineligible
				reference_quality:     q_hi
				equivalence_policy:    .require_score_within_tol
				max_quality_delta:     0.01
				duplicate_policy:      .keep_all
			})!
			defer {
				ftol.destroy()
			}
			p0 := fm.point_at(0) or { return error('missing fm p0') }
			int_out = i64(fm.len())
			int_sec = i64(fm.excluded_by_quality)
			bool_out = p0.name.equals_str('ok-fast')
			bool_sec = feq.len() == 2 && feq.excluded_by_quality == 1 && ftol.len() == 1
				&& ftol.excluded_by_quality == 2
		}
		'trials_pareto_quality_reject' {
			q_diff := bench.QualityObservation{
				checked:       true
				passed:        true
				has_digest:    true
				output_digest: 888
			}
			mut cands := []trials.ParetoCandidate{cap: 1}
			unsafe { cands.flags.set(.noslices) }
			defer {
				unsafe { cands.free() }
			}
			cands << trials.ParetoCandidate{
				name:                  bench.new_label('bad-dig')!
				domain:                d1
				unit:                  u1
				energy_basis:          .net
				energy_estimator:      .mean
				latency_stat:          .mean_ns_per_unit
				latency_ns:            10.0
				j_per_unit:            0.5
				quality:               q_diff
				is_direct_measurement: true
			}
			if mut f := trials.pareto_frontier_2d(cands, trials.ParetoConfig{
				energy_basis:          .net
				energy_estimator:      .mean
				latency_stat:          .mean_ns_per_unit
				unit:                  u1
				domain_match_policy:   .require_same_domain
				required_domain:       d1
				meter_quality_policy:  .require_direct
				quality_gate_policy:   .require_equivalent_to_reference
				quality_filter_action: .reject_ineligible
				reference_quality:     q_pass
				equivalence_policy:    .require_digest_match
				max_quality_delta:     0.0
				duplicate_policy:      .keep_all
			}) {
				f.destroy()
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'trials_pareto_basis_mismatch' {
			pcfg := trials.ParetoConfig{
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
			mut cands := []trials.ParetoCandidate{len: 1, cap: 1}
			unsafe { cands.flags.set(.noslices) }
			defer {
				unsafe { cands.free() }
			}
			cands[0] = trials.ParetoCandidate{
				name:                  bench.new_label('gross-c')!
				domain:                d1
				unit:                  u1
				energy_basis:          .gross
				energy_estimator:      .mean
				latency_stat:          .mean_ns_per_unit
				latency_ns:            10.0
				j_per_unit:            0.5
				quality:               q_pass
				is_direct_measurement: true
			}
			if mut f := trials.pareto_frontier_2d(cands, pcfg) {
				f.destroy()
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			mut companion_ok := true
			cands[0] = trials.ParetoCandidate{
				...cands[0]
				energy_basis:     .net
				energy_estimator: .median
			}
			if mut f := trials.pareto_frontier_2d(cands, pcfg) {
				f.destroy()
				companion_ok = false
			} else {
				companion_ok = companion_ok && errors.code_of(err) == trials.err_basis_mismatch
				errors.destroy_error(err)
			}
			cands[0] = trials.ParetoCandidate{
				...cands[0]
				energy_estimator: .mean
				unit:             u2
			}
			if mut f := trials.pareto_frontier_2d(cands, pcfg) {
				f.destroy()
				companion_ok = false
			} else {
				companion_ok = companion_ok && errors.code_of(err) == trials.err_unit_mismatch
				errors.destroy_error(err)
			}
			cands[0] = trials.ParetoCandidate{
				...cands[0]
				unit:         u1
				latency_stat: .p99_ns_per_unit
			}
			if mut f := trials.pareto_frontier_2d(cands, pcfg) {
				f.destroy()
				companion_ok = false
			} else {
				companion_ok = companion_ok
					&& errors.code_of(err) == trials.err_latency_stat_mismatch
				errors.destroy_error(err)
			}
			// Requesting .net from a .none_gross report must also fail closed with err_basis_mismatch
			mut gross_rep := build_drift_report(d1, u1, 2, 100, q_pass)!
			defer {
				gross_rep.destroy()
			}
			mut dst_c := trials.ParetoCandidate{}
			if _ := trials.pareto_candidate_from_report_into(&gross_rep, mut dst_c, .net,
				.mean_ns_per_unit)
			{
				companion_ok = false
			} else {
				companion_ok = companion_ok && errors.code_of(err) == trials.err_basis_mismatch
				errors.destroy_error(err)
			}
			bool_out = companion_ok
		}
		'trials_pareto_nan_negative' {
			pcfg := trials.ParetoConfig{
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
			base_c := trials.ParetoCandidate{
				name:                  bench.new_label('bad-num')!
				domain:                d1
				unit:                  u1
				energy_basis:          .net
				energy_estimator:      .mean
				latency_stat:          .mean_ns_per_unit
				latency_ns:            10.0
				j_per_unit:            0.5
				quality:               q_pass
				is_direct_measurement: true
			}
			mut cands := []trials.ParetoCandidate{len: 1, cap: 1}
			unsafe { cands.flags.set(.noslices) }
			defer {
				unsafe { cands.free() }
			}
			cands[0] = trials.ParetoCandidate{
				...base_c
				latency_ns: math.nan()
			}
			if mut f := trials.pareto_frontier_2d(cands, pcfg) {
				f.destroy()
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			mut all_bad_rejected := true
			cands[0] = trials.ParetoCandidate{
				...base_c
				j_per_unit: math.inf(1)
			}
			if mut f := trials.pareto_frontier_2d(cands, pcfg) {
				f.destroy()
				all_bad_rejected = false
			} else {
				all_bad_rejected = all_bad_rejected
					&& errors.code_of(err) == trials.err_invalid_input
				errors.destroy_error(err)
			}
			cands[0] = trials.ParetoCandidate{
				...base_c
				latency_ns: -1.0
			}
			if mut f := trials.pareto_frontier_2d(cands, pcfg) {
				f.destroy()
				all_bad_rejected = false
			} else {
				all_bad_rejected = all_bad_rejected
					&& errors.code_of(err) == trials.err_invalid_input
				errors.destroy_error(err)
			}
			cands[0] = trials.ParetoCandidate{
				...base_c
				j_per_unit: -0.1
			}
			if mut f := trials.pareto_frontier_2d(cands, pcfg) {
				f.destroy()
				all_bad_rejected = false
			} else {
				all_bad_rejected = all_bad_rejected
					&& errors.code_of(err) == trials.err_invalid_input
				errors.destroy_error(err)
			}
			bool_out = all_bad_rejected
		}
		'trials_pareto_unset_config' {
			empty := []trials.ParetoCandidate{}
			if mut f := trials.pareto_frontier_2d(empty, trials.ParetoConfig{}) {
				f.destroy()
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			base_cfg := trials.ParetoConfig{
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
			unset_cfgs := [
				trials.ParetoConfig{
					...base_cfg
					energy_estimator: .unset
				},
				trials.ParetoConfig{
					...base_cfg
					latency_stat: .unset
				},
				trials.ParetoConfig{
					...base_cfg
					domain_match_policy: .unset
				},
				trials.ParetoConfig{
					...base_cfg
					meter_quality_policy: .unset
				},
				trials.ParetoConfig{
					...base_cfg
					quality_gate_policy: .unset
				},
				trials.ParetoConfig{
					...base_cfg
					quality_filter_action: .unset
				},
				trials.ParetoConfig{
					...base_cfg
					duplicate_policy: .unset
				},
			]
			defer {
				unsafe { unset_cfgs.free() }
			}
			mut all_unset_rejected := true
			for uc in unset_cfgs {
				if mut f := trials.pareto_frontier_2d(empty, uc) {
					f.destroy()
					all_unset_rejected = false
				} else {
					all_unset_rejected = all_unset_rejected
						&& errors.code_of(err) == trials.err_invalid_config
					errors.destroy_error(err)
				}
			}
			bool_out = all_unset_rejected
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
		'pareto-frontier-2d-extracts-nondominated-and-preserves-uncertainty',
		'pareto-frontier-2d-duplicate-policies-and-zero-normalization',
		'pareto-frontier-2d-quality-filter-excludes-ineligible',
		'pareto-frontier-2d-quality-reject-mode-fails-closed',
		'pareto-frontier-2d-basis-and-unit-mismatch-rejected',
		'pareto-frontier-2d-nan-inf-or-negative-rejected',
		'pareto-frontier-2d-unset-config-fails-closed',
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
