module schedule

import base.clock
import base.context as bctx
import base.errors
import energy.carbon
import math
import tasks.schedule as tsched

fn law_ts(sec i64) !clock.Timestamp {
	return clock.new_timestamp(sec, 0, 0, .utc_z, 9, .manual)
}

fn law_planner(unc UncertaintyPolicy) !Planner {
	return new_planner(CostModel{
		carbon_weight:             1.0
		energy_cost_weight:        0.0
		deferral_penalty_per_hour: 0.0
		quality_penalty_weight:    0.0
		uncertainty_policy:        unc
	}, SchedulePolicy{
		stale_policy:      .fail_closed
		max_slots:         64
		min_savings_ratio: 0.0
		max_lp_iterations: 2000
	})
}

fn test_law_inflexible_never_deferred() ! {
	ctx := bctx.background()
	as_of := law_ts(1700000100)!
	p := law_planner(.expected_mean)!

	mut slots := []ForecastSlot{cap: 3}
	unsafe { slots.flags.set(.noslices) }
	defer {
		unsafe { slots.free() }
	}
	slots << ForecastSlot{
		start_sec:             1700000000
		end_sec:               1700001800
		gco2e_per_kwh:         900.0
		available_capacity_kw: 10.0
	}
	slots << ForecastSlot{
		start_sec:             1700001800
		end_sec:               1700003600
		gco2e_per_kwh:         50.0
		available_capacity_kw: 10.0
	}
	slots << ForecastSlot{
		start_sec:             1700003600
		end_sec:               1700007200
		gco2e_per_kwh:         10.0
		available_capacity_kw: 10.0
	}
	mut f := new_forecast(ForecastConfig{
		region:            carbon.Region{
			code:          'US-CA'
			boundary_kind: .grid_zone
		}
		accounting_method: .marginal
		source_tag:        'law-test'
		issued_at:         law_ts(1700000000)!
		max_age_sec:       900
		timezone:          tsched.TimezoneSpec{
			offset_minutes: -480
			dst_policy:     .fixed_offset
		}
		slots:             slots
	})!
	defer {
		f.destroy()
	}

	durs := [i64(900), 1800, 3600]!
	for dur in durs {
		job := FlexibleJob{
			job_id:                 u64(dur)
			flexibility:            .inflexible_immediate
			earliest_start_sec:     1700000000
			deadline_sec:           1700007200
			duration_sec:           dur
			energy_kwh:             1.0
			power_kw:               4.0
			min_quality_score:      0.5
			baseline_quality_score: 0.9
			max_deferral_sec:       3600
		}
		dec := p.choose(&ctx, job, &f, as_of)!
		assert dec.chosen_start_sec == job.earliest_start_sec
		assert dec.fallback_reason == .inflexible_job
		assert !dec.used_fallback
	}
}

fn independent_oracle_cost(slots []ForecastSlot, job FlexibleJob, start_sec i64) (bool, f64) {
	end_sec := start_sec + job.duration_sec
	mut cursor := start_sec
	mut cost := 0.0
	for slot in slots {
		if slot.end_sec <= cursor {
			continue
		}
		if slot.start_sec > cursor {
			return false, 0.0
		}
		if slot.available_capacity_kw < job.power_kw {
			return false, 0.0
		}
		ov_end := if slot.end_sec < end_sec { slot.end_sec } else { end_sec }
		frac := f64(ov_end - cursor) / f64(job.duration_sec)
		cost += job.energy_kwh * frac * slot.gco2e_per_kwh
		cursor = ov_end
		if cursor == end_sec {
			break
		}
	}
	if cursor < end_sec {
		return false, 0.0
	}
	return true, cost
}

fn test_law_exhaustive_oracle_matches_planner_choose() ! {
	ctx := bctx.background()
	as_of := law_ts(1700000100)!
	p := law_planner(.expected_mean)!

	// 300s slots with non-slot-multiple 450s and 900s job durations.
	mut slots := []ForecastSlot{cap: 5}
	unsafe { slots.flags.set(.noslices) }
	defer {
		unsafe { slots.free() }
	}
	slots << ForecastSlot{
		start_sec:             1700000000
		end_sec:               1700000300
		gco2e_per_kwh:         500.0
		available_capacity_kw: 8.0
	}
	slots << ForecastSlot{
		start_sec:             1700000300
		end_sec:               1700000600
		gco2e_per_kwh:         300.0
		available_capacity_kw: 8.0
	}
	slots << ForecastSlot{
		start_sec:             1700000600
		end_sec:               1700000900
		gco2e_per_kwh:         100.0
		available_capacity_kw: 8.0
	}
	slots << ForecastSlot{
		start_sec:             1700000900
		end_sec:               1700001200
		gco2e_per_kwh:         400.0
		available_capacity_kw: 8.0
	}
	slots << ForecastSlot{
		start_sec:             1700001200
		end_sec:               1700001500
		gco2e_per_kwh:         250.0
		available_capacity_kw: 8.0
	}
	mut f := new_forecast(ForecastConfig{
		region:            carbon.Region{
			code:          'DE'
			boundary_kind: .grid_zone
		}
		accounting_method: .location_based
		source_tag:        'law-oracle'
		issued_at:         law_ts(1700000000)!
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

	durs := [i64(450), 900]!
	for dur in durs {
		job := FlexibleJob{
			job_id:                 u64(40 + dur)
			flexibility:            .deferrable_window
			earliest_start_sec:     1700000000
			deadline_sec:           1700001500
			duration_sec:           dur
			energy_kwh:             0.5
			power_kw:               4.0
			min_quality_score:      0.5
			baseline_quality_score: 0.9
			max_deferral_sec:       1500
		}
		dec := p.choose(&ctx, job, &f, as_of)!

		// Independent brute-force oracle stepping every 150s over [earliest_start, latest_start].
		latest := 1700001500 - dur
		mut best_oracle_cost := math.inf(1)
		for s := i64(1700000000); s <= latest; s += 150 {
			ok, cost := independent_oracle_cost(slots, job, s)
			if ok && cost < best_oracle_cost {
				best_oracle_cost = cost
			}
		}
		assert math.abs(dec.chosen_cost - best_oracle_cost) < 1e-9
	}
}

fn test_law_lp_batch_conservation_and_capacity() ! {
	ctx := bctx.background()
	as_of := law_ts(1700000100)!
	p := law_planner(.upper_confidence_robust)!

	mut slots := []ForecastSlot{cap: 3}
	unsafe { slots.flags.set(.noslices) }
	defer {
		unsafe { slots.free() }
	}
	slots << ForecastSlot{
		start_sec:             1700000000
		end_sec:               1700003600
		gco2e_per_kwh:         350.0
		uncertainty_rel:       0.2
		available_capacity_kw: 5.0
	}
	slots << ForecastSlot{
		start_sec:             1700003600
		end_sec:               1700007200
		gco2e_per_kwh:         150.0
		uncertainty_rel:       0.1
		available_capacity_kw: 6.0
	}
	slots << ForecastSlot{
		start_sec:             1700007200
		end_sec:               1700010800
		gco2e_per_kwh:         200.0
		uncertainty_rel:       0.05
		available_capacity_kw: 6.0
	}
	mut f := new_forecast(ForecastConfig{
		region:            carbon.Region{
			code:          'FR'
			boundary_kind: .grid_zone
		}
		accounting_method: .market_based_residual
		source_tag:        'law-lp'
		issued_at:         law_ts(1700000000)!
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

	mut jobs := []FlexibleJob{cap: 3}
	unsafe { jobs.flags.set(.noslices) }
	defer {
		unsafe { jobs.free() }
	}
	jobs << FlexibleJob{
		job_id:                 101
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700010800
		duration_sec:           7200
		energy_kwh:             5.0
		power_kw:               4.0
		min_quality_score:      0.5
		baseline_quality_score: 0.9
		max_deferral_sec:       7200
	}
	jobs << FlexibleJob{
		job_id:                 102
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700010800
		duration_sec:           7200
		energy_kwh:             4.0
		power_kw:               3.0
		min_quality_score:      0.5
		baseline_quality_score: 0.9
		max_deferral_sec:       7200
	}
	jobs << FlexibleJob{
		job_id:                 103
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700003600
		deadline_sec:           1700010800
		duration_sec:           3600
		energy_kwh:             3.0
		power_kw:               3.0
		min_quality_score:      0.5
		baseline_quality_score: 0.9
		max_deferral_sec:       3600
	}

	mut bs := plan_batch_lp(&ctx, p, jobs, &f, as_of)!
	defer {
		bs.destroy()
	}
	assert bs.max_conservation_residual_kwh <= 1e-5

	mut job_totals := []f64{len: 3, init: 0.0}
	unsafe { job_totals.flags.set(.noslices) }
	defer {
		unsafe { job_totals.free() }
	}
	mut slot_totals := []f64{len: 3, init: 0.0}
	unsafe { slot_totals.flags.set(.noslices) }
	defer {
		unsafe { slot_totals.free() }
	}

	for i := 0; i < bs.allocation_count(); i++ {
		al := bs.allocation_at(i) or { return errors.new_literal(err_solver_failed, .internal, 'missing alloc') }
		for j := 0; j < jobs.len; j++ {
			if jobs[j].job_id == al.job_id {
				job_totals[j] += al.energy_kwh
			}
		}
		slot_totals[al.slot_index] += al.energy_kwh
	}
	for j := 0; j < jobs.len; j++ {
		assert math.abs(job_totals[j] - jobs[j].energy_kwh) <= 1e-5
	}
	for s := 0; s < slots.len; s++ {
		assert slot_totals[s] <= slots[s].available_capacity_kw + 1e-6
	}
}
