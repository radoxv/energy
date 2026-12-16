module main

import base.clock
import base.context as bctx
import base.errors
import drift_v
import energy.carbon
import energy.schedule
import math
import tasks.schedule as tsched
import x.json2

fn make_sched_ts(sec i64) !clock.Timestamp {
	return clock.new_timestamp(sec, 0, 0, .utc_z, 9, .manual)
}

fn make_sched_forecast(issued_sec i64, c0 f64, u0 f64, cap0 f64, c1 f64, u1 f64, cap1 f64) !schedule.Forecast {
	mut slots := []schedule.ForecastSlot{cap: 2}
	unsafe { slots.flags.set(.noslices) }
	defer {
		unsafe { slots.free() }
	}
	slots << schedule.ForecastSlot{
		start_sec:             1700000000
		end_sec:               1700003600
		gco2e_per_kwh:         c0
		uncertainty_rel:       u0
		price_per_kwh:         0.10
		has_price:             true
		available_capacity_kw: cap0
	}
	slots << schedule.ForecastSlot{
		start_sec:             1700003600
		end_sec:               1700007200
		gco2e_per_kwh:         c1
		uncertainty_rel:       u1
		price_per_kwh:         0.20
		has_price:             true
		available_capacity_kw: cap1
	}
	return schedule.new_forecast(schedule.ForecastConfig{
		region:            carbon.Region{
			code:          'EU-PL'
			boundary_kind: .grid_zone
		}
		accounting_method: .marginal
		source_tag:        'drift-grid-v1'
		issued_at:         make_sched_ts(issued_sec)!
		max_age_sec:       900
		timezone:          tsched.TimezoneSpec{
			offset_minutes: 60
			dst_policy:     .fixed_offset
		}
		slots:             slots
	})
}

fn make_sched_planner(stale schedule.StaleForecastPolicy, unc schedule.UncertaintyPolicy, min_sav f64) !schedule.Planner {
	return schedule.new_planner(schedule.CostModel{
		carbon_weight:             1.0
		energy_cost_weight:        0.0
		deferral_penalty_per_hour: 0.0
		quality_penalty_weight:    0.0
		uncertainty_policy:        unc
	}, schedule.SchedulePolicy{
		stale_policy:      stale
		max_slots:         64
		min_savings_ratio: min_sav
		max_lp_iterations: 2000
	})
}

fn run_schedule_case(mut ctx drift_v.DriftContext, case_id string) ! {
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

	b_ctx := bctx.background()
	fresh_as_of := make_sched_ts(1700000100)!
	stale_as_of := make_sched_ts(1700001200)!
	future_as_of := make_sched_ts(1699999000)!

	match op {
		'schedule_unset_policy' {
			if _ := schedule.new_planner(schedule.CostModel{
				carbon_weight:      1.0
				uncertainty_policy: .expected_mean
			}, schedule.SchedulePolicy{
				stale_policy:      .unset
				max_slots:         64
				min_savings_ratio: 0.0
				max_lp_iterations: 2000
			})
			{
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'schedule_inflexible_never_deferred' {
			mut f := make_sched_forecast(1700000000, 420.0, 0.0, 10.0, 110.0, 0.0, 10.0)!
			defer {
				f.destroy()
			}
			p := make_sched_planner(.fail_closed, .expected_mean, 0.0)!
			job := schedule.FlexibleJob{
				job_id:                 1
				flexibility:            .inflexible_immediate
				earliest_start_sec:     1700000000
				deadline_sec:           1700007200
				duration_sec:           3600
				energy_kwh:             5.0
				power_kw:               5.0
				min_quality_score:      0.5
				baseline_quality_score: 0.9
				max_deferral_sec:       3600
			}
			dec := p.choose(&b_ctx, job, &f, fresh_as_of)!
			int_out = dec.chosen_start_sec
			status = dec.fallback_reason.str()
			bool_out = dec.used_fallback
		}
		'schedule_deferrable_lower_carbon' {
			mut f := make_sched_forecast(1700000000, 420.0, 0.0, 10.0, 110.0, 0.0, 10.0)!
			defer {
				f.destroy()
			}
			p := make_sched_planner(.fail_closed, .expected_mean, 0.0)!
			job := schedule.FlexibleJob{
				job_id:                 2
				flexibility:            .deferrable_window
				earliest_start_sec:     1700000000
				deadline_sec:           1700007200
				duration_sec:           3600
				energy_kwh:             5.0
				power_kw:               5.0
				min_quality_score:      0.5
				baseline_quality_score: 0.9
				max_deferral_sec:       3600
			}
			dec := p.choose(&b_ctx, job, &f, fresh_as_of)!
			int_out = dec.chosen_start_sec
			float_out = dec.carbon_savings_gco2e
			bool_out = dec.feasible && dec.accounting_method == .marginal
		}
		'schedule_stale_fail_closed' {
			mut f := make_sched_forecast(1700000000, 420.0, 0.0, 10.0, 110.0, 0.0, 10.0)!
			defer {
				f.destroy()
			}
			p := make_sched_planner(.fail_closed, .expected_mean, 0.0)!
			job := schedule.FlexibleJob{
				job_id:                 3
				flexibility:            .deferrable_window
				earliest_start_sec:     1700000000
				deadline_sec:           1700007200
				duration_sec:           3600
				energy_kwh:             5.0
				power_kw:               5.0
				min_quality_score:      0.5
				baseline_quality_score: 0.9
				max_deferral_sec:       3600
			}
			if _ := p.choose(&b_ctx, job, &f, stale_as_of) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'schedule_future_forecast' {
			mut f := make_sched_forecast(1700000000, 420.0, 0.0, 10.0, 110.0, 0.0, 10.0)!
			defer {
				f.destroy()
			}
			p := make_sched_planner(.fallback_immediate, .expected_mean, 0.0)!
			job := schedule.FlexibleJob{
				job_id:                 4
				flexibility:            .deferrable_window
				earliest_start_sec:     1700000000
				deadline_sec:           1700007200
				duration_sec:           3600
				energy_kwh:             5.0
				power_kw:               5.0
				min_quality_score:      0.5
				baseline_quality_score: 0.9
				max_deferral_sec:       3600
			}
			if _ := p.choose(&b_ctx, job, &f, future_as_of) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'schedule_stale_fallback_immediate' {
			mut f := make_sched_forecast(1700000000, 420.0, 0.0, 10.0, 110.0, 0.0, 10.0)!
			defer {
				f.destroy()
			}
			p := make_sched_planner(.fallback_immediate, .expected_mean, 0.0)!
			job := schedule.FlexibleJob{
				job_id:                 5
				flexibility:            .deferrable_window
				earliest_start_sec:     1700000000
				deadline_sec:           1700007200
				duration_sec:           3600
				energy_kwh:             5.0
				power_kw:               5.0
				min_quality_score:      0.5
				baseline_quality_score: 0.9
				max_deferral_sec:       3600
			}
			dec := p.choose(&b_ctx, job, &f, stale_as_of)!
			int_out = dec.chosen_start_sec
			status = dec.fallback_reason.str()
			bool_out = dec.used_fallback
		}
		'schedule_robust_uncertainty' {
			mut f := make_sched_forecast(1700000000, 100.0, 0.8, 10.0, 120.0, 0.1, 10.0)!
			defer {
				f.destroy()
			}
			p := make_sched_planner(.fail_closed, .upper_confidence_robust, 0.0)!
			job := schedule.FlexibleJob{
				job_id:                 6
				flexibility:            .deferrable_window
				earliest_start_sec:     1700000000
				deadline_sec:           1700007200
				duration_sec:           3600
				energy_kwh:             5.0
				power_kw:               5.0
				min_quality_score:      0.5
				baseline_quality_score: 0.9
				max_deferral_sec:       3600
			}
			dec := p.choose(&b_ctx, job, &f, fresh_as_of)!
			int_out = dec.chosen_start_sec
			bool_out = dec.feasible && !dec.used_fallback
		}
		'schedule_min_savings_baseline' {
			mut f := make_sched_forecast(1700000000, 100.0, 0.8, 10.0, 120.0, 0.1, 10.0)!
			defer {
				f.destroy()
			}
			p := make_sched_planner(.fail_closed, .upper_confidence_robust, 0.5)!
			job := schedule.FlexibleJob{
				job_id:                 7
				flexibility:            .deferrable_window
				earliest_start_sec:     1700000000
				deadline_sec:           1700007200
				duration_sec:           3600
				energy_kwh:             5.0
				power_kw:               5.0
				min_quality_score:      0.5
				baseline_quality_score: 0.9
				max_deferral_sec:       3600
			}
			dec := p.choose(&b_ctx, job, &f, fresh_as_of)!
			int_out = dec.chosen_start_sec
			status = dec.fallback_reason.str()
			bool_out = dec.used_fallback
		}
		'schedule_insufficient_capacity' {
			mut f := make_sched_forecast(1700000000, 100.0, 0.0, 2.0, 100.0, 0.0, 2.0)!
			defer {
				f.destroy()
			}
			p := make_sched_planner(.fail_closed, .expected_mean, 0.0)!
			job := schedule.FlexibleJob{
				job_id:                 8
				flexibility:            .deferrable_window
				earliest_start_sec:     1700000000
				deadline_sec:           1700007200
				duration_sec:           3600
				energy_kwh:             2.0
				power_kw:               5.0
				min_quality_score:      0.5
				baseline_quality_score: 0.9
				max_deferral_sec:       3600
			}
			if _ := p.choose(&b_ctx, job, &f, fresh_as_of) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'schedule_deadline_invalid' {
			mut f := make_sched_forecast(1700000000, 100.0, 0.0, 10.0, 100.0, 0.0, 10.0)!
			defer {
				f.destroy()
			}
			p := make_sched_planner(.fail_closed, .expected_mean, 0.0)!
			job := schedule.FlexibleJob{
				job_id:                 9
				flexibility:            .deferrable_window
				earliest_start_sec:     1700000000
				deadline_sec:           1700001800
				duration_sec:           3600
				energy_kwh:             10.0
				power_kw:               5.0
				min_quality_score:      0.5
				baseline_quality_score: 0.9
				max_deferral_sec:       3600
			}
			if _ := p.choose(&b_ctx, job, &f, fresh_as_of) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'schedule_batch_lp_wrong_kind' {
			mut f := make_sched_forecast(1700000000, 400.0, 0.0, 10.0, 100.0, 0.0, 10.0)!
			defer {
				f.destroy()
			}
			p := make_sched_planner(.fail_closed, .expected_mean, 0.0)!
			mut jobs := []schedule.FlexibleJob{cap: 1}
			unsafe { jobs.flags.set(.noslices) }
			defer {
				unsafe { jobs.free() }
			}
			jobs << schedule.FlexibleJob{
				job_id:                 10
				flexibility:            .deferrable_window
				earliest_start_sec:     1700000000
				deadline_sec:           1700007200
				duration_sec:           3600
				energy_kwh:             5.0
				power_kw:               5.0
				min_quality_score:      0.5
				baseline_quality_score: 0.9
				max_deferral_sec:       3600
			}
			if mut bs := schedule.plan_batch_lp(&b_ctx, p, jobs, &f, fresh_as_of) {
				bs.destroy()
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'schedule_batch_lp_conservation' {
			mut f := make_sched_forecast(1700000000, 400.0, 0.0, 6.0, 100.0, 0.0, 10.0)!
			defer {
				f.destroy()
			}
			p := make_sched_planner(.fail_closed, .expected_mean, 0.0)!
			mut jobs := []schedule.FlexibleJob{cap: 2}
			unsafe { jobs.flags.set(.noslices) }
			defer {
				unsafe { jobs.free() }
			}
			jobs << schedule.FlexibleJob{
				job_id:                 11
				flexibility:            .interruptible_slots
				earliest_start_sec:     1700000000
				deadline_sec:           1700007200
				duration_sec:           3600
				energy_kwh:             6.0
				power_kw:               6.0
				min_quality_score:      0.5
				baseline_quality_score: 0.9
				max_deferral_sec:       3600
			}
			jobs << schedule.FlexibleJob{
				job_id:                 12
				flexibility:            .interruptible_slots
				earliest_start_sec:     1700000000
				deadline_sec:           1700007200
				duration_sec:           3600
				energy_kwh:             4.0
				power_kw:               4.0
				min_quality_score:      0.5
				baseline_quality_score: 0.9
				max_deferral_sec:       3600
			}
			mut bs := schedule.plan_batch_lp(&b_ctx, p, jobs, &f, fresh_as_of)!
			defer {
				bs.destroy()
			}
			float_out = math.round(bs.total_carbon_gco2e * 1e6) / 1e6
			bool_out = bs.max_conservation_residual_kwh <= 1e-5
			bool_sec = bs.accounting_method == .marginal && bs.allocation_count() > 0
		}
		'schedule_window_precedence' {
			p_price := schedule.new_planner(schedule.CostModel{
				carbon_weight:      1.0
				energy_cost_weight: 1.0
				uncertainty_policy: .expected_mean
			}, schedule.SchedulePolicy{
				stale_policy:      .fail_closed
				max_slots:         64
				min_savings_ratio: 0.0
				max_lp_iterations: 2000
			})!
			// Gap before missing price -> err_infeasible (170507).
			mut s_gap := []schedule.ForecastSlot{cap: 2}
			unsafe { s_gap.flags.set(.noslices) }
			defer {
				unsafe { s_gap.free() }
			}
			s_gap << schedule.ForecastSlot{
				start_sec:             1700000000
				end_sec:               1700001800
				gco2e_per_kwh:         100.0
				price_per_kwh:         0.10
				has_price:             true
				available_capacity_kw: 10.0
			}
			s_gap << schedule.ForecastSlot{
				start_sec:             1700002400
				end_sec:               1700004200
				gco2e_per_kwh:         100.0
				has_price:             false
				available_capacity_kw: 10.0
			}
			mut f_gap := schedule.new_forecast(schedule.ForecastConfig{
				region:            carbon.Region{
					code:          'EU-PL'
					boundary_kind: .grid_zone
				}
				accounting_method: .marginal
				source_tag:        'drift-prec-gap'
				issued_at:         make_sched_ts(1700000000)!
				max_age_sec:       900
				timezone:          tsched.TimezoneSpec{
					offset_minutes: 60
					dst_policy:     .fixed_offset
				}
				slots:             s_gap
			})!
			defer {
				f_gap.destroy()
			}
			j_prec := schedule.FlexibleJob{
				job_id:                 21
				flexibility:            .deferrable_window
				earliest_start_sec:     1700000000
				deadline_sec:           1700003600
				duration_sec:           3600
				energy_kwh:             2.0
				power_kw:               5.0
				min_quality_score:      0.5
				baseline_quality_score: 0.9
				max_deferral_sec:       0
			}
			mut gap_ok := false
			if _ := p_price.choose(&b_ctx, j_prec, &f_gap, fresh_as_of) {
				gap_ok = false
			} else {
				gap_ok = errors.code_of(err) == schedule.err_infeasible
				errors.destroy_error(err)
			}

			// Missing price before end-of-forecast truncation -> err_invalid_forecast (170510).
			mut s_miss := []schedule.ForecastSlot{cap: 2}
			unsafe { s_miss.flags.set(.noslices) }
			defer {
				unsafe { s_miss.free() }
			}
			s_miss << schedule.ForecastSlot{
				start_sec:             1700000000
				end_sec:               1700001800
				gco2e_per_kwh:         100.0
				price_per_kwh:         0.10
				has_price:             true
				available_capacity_kw: 10.0
			}
			s_miss << schedule.ForecastSlot{
				start_sec:             1700001800
				end_sec:               1700003000
				gco2e_per_kwh:         100.0
				has_price:             false
				available_capacity_kw: 1.0
			}
			mut f_miss := schedule.new_forecast(schedule.ForecastConfig{
				region:            carbon.Region{
					code:          'EU-PL'
					boundary_kind: .grid_zone
				}
				accounting_method: .marginal
				source_tag:        'drift-prec-miss'
				issued_at:         make_sched_ts(1700000000)!
				max_age_sec:       900
				timezone:          tsched.TimezoneSpec{
					offset_minutes: 60
					dst_policy:     .fixed_offset
				}
				slots:             s_miss
			})!
			defer {
				f_miss.destroy()
			}
			mut miss_ok := false
			if _ := p_price.choose(&b_ctx, j_prec, &f_miss, fresh_as_of) {
				miss_ok = false
			} else {
				miss_ok = errors.code_of(err) == schedule.err_invalid_forecast
				errors.destroy_error(err)
			}

			// 1e16 cancellation spike in slot 0; optimal 4-slot window starts at +1800s.
			mut s_sp := []schedule.ForecastSlot{cap: 12}
			unsafe { s_sp.flags.set(.noslices) }
			defer {
				unsafe { s_sp.free() }
			}
			for i := 0; i < 12; i++ {
				mut cv := 100.0
				if i == 0 {
					cv = 1e16
				} else if i == 6 {
					cv = 99.999
				}
				s_sp << schedule.ForecastSlot{
					start_sec:             1700000000 + i64(i) * 600
					end_sec:               1700000000 + i64(i + 1) * 600
					gco2e_per_kwh:         cv
					price_per_kwh:         0.10
					has_price:             true
					available_capacity_kw: 10.0
				}
			}
			mut f_sp := schedule.new_forecast(schedule.ForecastConfig{
				region:            carbon.Region{
					code:          'EU-PL'
					boundary_kind: .grid_zone
				}
				accounting_method: .marginal
				source_tag:        'drift-spike'
				issued_at:         make_sched_ts(1700000000)!
				max_age_sec:       900
				timezone:          tsched.TimezoneSpec{
					offset_minutes: 60
					dst_policy:     .fixed_offset
				}
				slots:             s_sp
			})!
			defer {
				f_sp.destroy()
			}
			p_sp := make_sched_planner(.fail_closed, .expected_mean, 0.0)!
			dec_sp := p_sp.choose(&b_ctx, schedule.FlexibleJob{
				job_id:                 22
				flexibility:            .deferrable_window
				earliest_start_sec:     1700000000
				deadline_sec:           1700000000 + 12 * 600
				duration_sec:           2400
				energy_kwh:             4.0
				power_kw:               6.0
				min_quality_score:      0.5
				baseline_quality_score: 0.9
				max_deferral_sec:       12 * 600
			}, &f_sp, fresh_as_of)!
			int_out = dec_sp.chosen_start_sec
			bool_out = gap_ok && miss_ok
			bool_sec = dec_sp.feasible && dec_sp.accounting_method == .marginal
		}
		'schedule_batch_flow_unset_config' {
			mut f := make_sched_forecast(1700000000, 400.0, 0.0, 10.0, 100.0, 0.0, 10.0)!
			defer {
				f.destroy()
			}
			p := make_sched_planner(.fail_closed, .expected_mean, 0.0)!
			mut jobs := []schedule.FlexibleJob{cap: 1}
			unsafe { jobs.flags.set(.noslices) }
			defer {
				unsafe { jobs.free() }
			}
			jobs << schedule.FlexibleJob{
				job_id:                 30
				flexibility:            .interruptible_slots
				earliest_start_sec:     1700000000
				deadline_sec:           1700007200
				duration_sec:           3600
				energy_kwh:             4.0
				power_kw:               4.0
				min_quality_score:      0.5
				baseline_quality_score: 0.9
				max_deferral_sec:       3600
			}
			mut opt_unset_rejected := false
			if _ := (schedule.BatchFlowConfig{
				max_jobs:             16
				max_subintervals:     64
				max_edges:            512
				max_augmentations:    1000
				conservation_tol_kwh: 1e-6
				optimality_check:     .unset
			}).validate()
			{
				opt_unset_rejected = false
			} else {
				opt_unset_rejected = errors.code_of(err) == schedule.err_invalid_config
				errors.destroy_error(err)
			}
			if mut bs := schedule.plan_batch_flow(&b_ctx, p, jobs, &f, fresh_as_of,
				schedule.BatchFlowConfig{})
			{
				bs.destroy()
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			bool_out = opt_unset_rejected
		}
		'schedule_batch_flow_invalid_jobs' {
			mut f := make_sched_forecast(1700000000, 400.0, 0.0, 10.0, 100.0, 0.0, 10.0)!
			defer {
				f.destroy()
			}
			p := make_sched_planner(.fail_closed, .expected_mean, 0.0)!
			cfg := schedule.BatchFlowConfig{
				max_jobs:             16
				max_subintervals:     64
				max_edges:            512
				max_augmentations:    1000
				conservation_tol_kwh: 1e-6
				optimality_check:     .primal_and_dual
			}
			mut dup_jobs := []schedule.FlexibleJob{cap: 2}
			unsafe { dup_jobs.flags.set(.noslices) }
			defer {
				unsafe { dup_jobs.free() }
			}
			dup_jobs << schedule.FlexibleJob{
				job_id:                 31
				flexibility:            .interruptible_slots
				earliest_start_sec:     1700000000
				deadline_sec:           1700007200
				duration_sec:           3600
				energy_kwh:             4.0
				power_kw:               4.0
				min_quality_score:      0.5
				baseline_quality_score: 0.9
				max_deferral_sec:       3600
			}
			dup_jobs << dup_jobs[0]
			mut dup_rejected := false
			if mut bs := schedule.plan_batch_flow(&b_ctx, p, dup_jobs, &f, fresh_as_of, cfg) {
				bs.destroy()
				dup_rejected = false
			} else {
				dup_rejected = errors.code_of(err) == schedule.err_invalid_input
				errors.destroy_error(err)
			}
			mut bad_kind := []schedule.FlexibleJob{cap: 1}
			unsafe { bad_kind.flags.set(.noslices) }
			defer {
				unsafe { bad_kind.free() }
			}
			bad_kind << schedule.FlexibleJob{
				...dup_jobs[0]
				flexibility: .deferrable_window
			}
			if mut bs := schedule.plan_batch_flow(&b_ctx, p, bad_kind, &f, fresh_as_of, cfg) {
				bs.destroy()
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			bool_out = dup_rejected
		}
		'schedule_batch_flow_lp_parity' {
			mut f := make_sched_forecast(1700000000, 400.0, 0.0, 6.0, 100.0, 0.0, 10.0)!
			defer {
				f.destroy()
			}
			p := make_sched_planner(.fail_closed, .expected_mean, 0.0)!
			mut jobs := []schedule.FlexibleJob{cap: 2}
			unsafe { jobs.flags.set(.noslices) }
			defer {
				unsafe { jobs.free() }
			}
			jobs << schedule.FlexibleJob{
				job_id:                 32
				flexibility:            .interruptible_slots
				earliest_start_sec:     1700000000
				deadline_sec:           1700007200
				duration_sec:           3600
				energy_kwh:             6.0
				power_kw:               6.0
				min_quality_score:      0.5
				baseline_quality_score: 0.9
				max_deferral_sec:       3600
			}
			jobs << schedule.FlexibleJob{
				job_id:                 33
				flexibility:            .interruptible_slots
				earliest_start_sec:     1700000000
				deadline_sec:           1700007200
				duration_sec:           3600
				energy_kwh:             4.0
				power_kw:               4.0
				min_quality_score:      0.5
				baseline_quality_score: 0.9
				max_deferral_sec:       3600
			}
			mut bs_lp := schedule.plan_batch_lp(&b_ctx, p, jobs, &f, fresh_as_of)!
			defer {
				bs_lp.destroy()
			}
			mut bs_fl := schedule.plan_batch_flow(&b_ctx, p, jobs, &f, fresh_as_of, schedule.BatchFlowConfig{
				max_jobs:             16
				max_subintervals:     64
				max_edges:            512
				max_augmentations:    2000
				conservation_tol_kwh: 1e-8
				optimality_check:     .primal_and_dual
			})!
			defer {
				bs_fl.destroy()
			}
			float_out = math.round(bs_fl.total_cost * 1e6) / 1e6
			bool_out = math.abs(bs_fl.total_cost - bs_lp.total_cost) <= 1e-9
				&& bs_fl.max_conservation_residual_kwh <= 1e-8
			bool_sec = bs_fl.accounting_method == .marginal && bs_fl.allocation_count() >= 2
		}
		'schedule_batch_flow_infeasible' {
			mut f := make_sched_forecast(1700000000, 400.0, 0.0, 2.0, 100.0, 0.0, 2.0)!
			defer {
				f.destroy()
			}
			p := make_sched_planner(.fail_closed, .expected_mean, 0.0)!
			mut jobs := []schedule.FlexibleJob{cap: 1}
			unsafe { jobs.flags.set(.noslices) }
			defer {
				unsafe { jobs.free() }
			}
			jobs << schedule.FlexibleJob{
				job_id:                 34
				flexibility:            .interruptible_slots
				earliest_start_sec:     1700000000
				deadline_sec:           1700007200
				duration_sec:           3600
				energy_kwh:             5.0
				power_kw:               5.0
				min_quality_score:      0.5
				baseline_quality_score: 0.9
				max_deferral_sec:       3600
			}
			if mut bs := schedule.plan_batch_flow(&b_ctx, p, jobs, &f, fresh_as_of, schedule.BatchFlowConfig{
				max_jobs:             16
				max_subintervals:     64
				max_edges:            512
				max_augmentations:    2000
				conservation_tol_kwh: 1e-6
				optimality_check:     .primal_and_dual
			})
			{
				bs.destroy()
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'schedule_batch_flow_piecewise' {
			mut f := make_sched_forecast(1700000000, 400.0, 0.0, 6.0, 100.0, 0.0, 10.0)!
			defer {
				f.destroy()
			}
			p_tar := schedule.new_planner(schedule.CostModel{
				carbon_weight:      0.0
				energy_cost_weight: 100.0
				uncertainty_policy: .expected_mean
			}, schedule.SchedulePolicy{
				stale_policy:      .fail_closed
				max_slots:         64
				min_savings_ratio: 0.0
				max_lp_iterations: 2000
			})!
			cfg := schedule.BatchFlowConfig{
				max_jobs:             16
				max_subintervals:     64
				max_edges:            512
				max_augmentations:    2000
				conservation_tol_kwh: 1e-8
				optimality_check:     .primal_and_dual
			}
			mut jobs := []schedule.FlexibleJob{cap: 2}
			unsafe { jobs.flags.set(.noslices) }
			defer {
				unsafe { jobs.free() }
			}
			jobs << schedule.FlexibleJob{
				job_id:                 35
				flexibility:            .interruptible_slots
				earliest_start_sec:     1700000000
				deadline_sec:           1700007200
				duration_sec:           3600
				energy_kwh:             6.0
				power_kw:               6.0
				min_quality_score:      0.5
				baseline_quality_score: 0.9
				max_deferral_sec:       3600
			}
			jobs << schedule.FlexibleJob{
				job_id:                 36
				flexibility:            .interruptible_slots
				earliest_start_sec:     1700000000
				deadline_sec:           1700007200
				duration_sec:           3600
				energy_kwh:             4.0
				power_kw:               4.0
				min_quality_score:      0.5
				baseline_quality_score: 0.9
				max_deferral_sec:       3600
			}
			mut bad_tr := []schedule.TariffTranche{cap: 2}
			unsafe { bad_tr.flags.set(.noslices) }
			defer {
				unsafe { bad_tr.free() }
			}
			bad_tr << schedule.TariffTranche{
				slot_index:    1
				capacity_kw:   4.0
				price_per_kwh: 0.50
			}
			bad_tr << schedule.TariffTranche{
				slot_index:    1
				capacity_kw:   6.0
				price_per_kwh: 0.05
			}
			mut nonconvex_rejected := false
			if mut bs_bad := schedule.plan_batch_flow_piecewise(&b_ctx, p_tar, jobs, &f,
				fresh_as_of, bad_tr, cfg)
			{
				bs_bad.destroy()
				nonconvex_rejected = false
			} else {
				nonconvex_rejected = errors.code_of(err) == schedule.err_invalid_input
				errors.destroy_error(err)
			}
			mut good_tr := []schedule.TariffTranche{cap: 3}
			unsafe { good_tr.flags.set(.noslices) }
			defer {
				unsafe { good_tr.free() }
			}
			good_tr << schedule.TariffTranche{
				slot_index:    0
				capacity_kw:   6.0
				price_per_kwh: 0.15
			}
			good_tr << schedule.TariffTranche{
				slot_index:    1
				capacity_kw:   4.0
				price_per_kwh: 0.05
			}
			good_tr << schedule.TariffTranche{
				slot_index:    1
				capacity_kw:   6.0
				price_per_kwh: 0.50
			}
			mut bs_pw := schedule.plan_batch_flow_piecewise(&b_ctx, p_tar, jobs, &f, fresh_as_of,
				good_tr, cfg)!
			defer {
				bs_pw.destroy()
			}
			float_out = math.round(bs_pw.total_cost * 1e6) / 1e6
			float_sec = math.round(bs_pw.total_carbon_gco2e * 1e6) / 1e6
			bool_out = nonconvex_rejected
			bool_sec = bs_pw.max_conservation_residual_kwh <= 1e-8 && bs_pw.allocation_count() >= 2
		}
		'schedule_batch_flow_scale_beyond_lp' {
			n_j := 80
			n_s := 48
			mut slots := []schedule.ForecastSlot{cap: n_s}
			unsafe { slots.flags.set(.noslices) }
			defer {
				unsafe { slots.free() }
			}
			for s := 0; s < n_s; s++ {
				slots << schedule.ForecastSlot{
					start_sec:             1700000000 + i64(s) * 900
					end_sec:               1700000000 + i64(s + 1) * 900
					gco2e_per_kwh:         80.0 + f64((s * 37) % 200)
					uncertainty_rel:       0.05
					price_per_kwh:         0.08 + f64((s * 13) % 20) * 0.01
					has_price:             true
					available_capacity_kw: 200.0
				}
			}
			mut f := schedule.new_forecast(schedule.ForecastConfig{
				region:            carbon.Region{
					code:          'EU-PL'
					boundary_kind: .grid_zone
				}
				accounting_method: .marginal
				source_tag:        'drift-scale'
				issued_at:         make_sched_ts(1700000000)!
				max_age_sec:       900
				timezone:          tsched.TimezoneSpec{
					offset_minutes: 60
					dst_policy:     .fixed_offset
				}
				slots:             slots
			})!
			defer {
				f.destroy()
			}
			mut jobs := []schedule.FlexibleJob{cap: n_j}
			unsafe { jobs.flags.set(.noslices) }
			defer {
				unsafe { jobs.free() }
			}
			for j := 0; j < n_j; j++ {
				es := 1700000000 + i64(j % 12) * 900
				dl := 1700000000 + i64(36 + (j % 12)) * 900
				jobs << schedule.FlexibleJob{
					job_id:                 u64(100 + j)
					flexibility:            .interruptible_slots
					earliest_start_sec:     es
					deadline_sec:           dl
					duration_sec:           7200
					energy_kwh:             2.0
					power_kw:               4.0
					min_quality_score:      0.5
					baseline_quality_score: 0.9
					max_deferral_sec:       dl - es
				}
			}
			p := make_sched_planner(.fail_closed, .expected_mean, 0.0)!
			mut lp_rejected := false
			if mut bs_lp := schedule.plan_batch_lp(&b_ctx, p, jobs, &f, fresh_as_of) {
				bs_lp.destroy()
				lp_rejected = false
			} else {
				lp_rejected = errors.code_of(err) == schedule.err_limit_exceeded
				errors.destroy_error(err)
			}
			mut bs_fl := schedule.plan_batch_flow(&b_ctx, p, jobs, &f, fresh_as_of, schedule.BatchFlowConfig{
				max_jobs:             128
				max_subintervals:     512
				max_edges:            16_384
				max_augmentations:    10_000
				conservation_tol_kwh: 1e-8
				optimality_check:     .primal_and_dual
			})!
			defer {
				bs_fl.destroy()
			}
			int_out = n_j
			bool_out = lp_rejected
			bool_sec = bs_fl.max_conservation_residual_kwh <= 1e-8 && bs_fl.allocation_count() >= n_j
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

fn test_energy_schedule_contract() ! {
	cases := [
		'schedule-unset-policy-fails-closed',
		'schedule-inflexible-job-never-deferred',
		'schedule-deferrable-job-chooses-lower-carbon-slot',
		'schedule-stale-forecast-fail-closed',
		'schedule-future-forecast-rejected',
		'schedule-stale-forecast-fallback-immediate',
		'schedule-robust-uncertainty-policy-prefers-low-upper-bound',
		'schedule-min-savings-threshold-keeps-baseline',
		'schedule-insufficient-capacity-infeasible',
		'schedule-deadline-or-energy-power-violation-rejected',
		'schedule-batch-lp-rejects-non-interruptible-job',
		'schedule-batch-lp-conserves-job-energy-and-carbon',
		'schedule-window-impediment-precedence-preserved',
		'schedule-batch-flow-unset-config-fails-closed',
		'schedule-batch-flow-rejects-non-interruptible-and-duplicates',
		'schedule-batch-flow-matches-lp-with-dual-optimality',
		'schedule-batch-flow-infeasible-capacity-fails-closed',
		'schedule-batch-flow-piecewise-convex-tariff-and-nonconvex-reject',
		'schedule-batch-flow-scales-beyond-lp-bounds',
	]
	outcome := drift_v.run_drift_case(drift_v.RunOptions{
		contract: 'energy-schedule'
		test:     'tools.drift.tests.energy_schedule_drift_test#test_energy_schedule_contract'
		cases:    cases
	}, fn (mut ctx drift_v.DriftContext) ! {
		for cid in ctx.cases {
			run_schedule_case(mut ctx, cid)!
		}
	})!
	assert outcome == 'passed'
}
