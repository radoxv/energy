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
