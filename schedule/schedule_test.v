module schedule

import base.clock
import base.context as bctx
import base.errors
import energy.carbon
import math
import tasks.schedule as tsched

fn make_ts(sec i64, nsec int) !clock.Timestamp {
	return clock.new_timestamp(sec, nsec, 0, .utc_z, 9, .manual)
}

fn make_region() carbon.Region {
	return carbon.Region{
		code:          'EU-PL'
		boundary_kind: .grid_zone
	}
}

fn make_tz() tsched.TimezoneSpec {
	return tsched.TimezoneSpec{
		offset_minutes: 60
		dst_policy:     .fixed_offset
	}
}

fn make_planner(stale StaleForecastPolicy, unc UncertaintyPolicy, min_savings f64, energy_w f64) !Planner {
	return new_planner(CostModel{
		carbon_weight:             1.0
		energy_cost_weight:        energy_w
		deferral_penalty_per_hour: 0.0
		quality_penalty_weight:    0.0
		uncertainty_policy:        unc
	}, SchedulePolicy{
		stale_policy:      stale
		max_slots:         64
		min_savings_ratio: min_savings
		max_lp_iterations: 2000
	})
}

fn make_two_slot_forecast(issued_sec i64, method carbon.AccountingMethod, c0 f64, u0 f64, cap0 f64, c1 f64, u1 f64, cap1 f64) !Forecast {
	mut slots := []ForecastSlot{cap: 2}
	unsafe { slots.flags.set(.noslices) }
	defer {
		unsafe { slots.free() }
	}
	slots << ForecastSlot{
		start_sec:             1700000000
		end_sec:               1700003600
		gco2e_per_kwh:         c0
		uncertainty_rel:       u0
		price_per_kwh:         0.10
		has_price:             true
		available_capacity_kw: cap0
	}
	slots << ForecastSlot{
		start_sec:             1700003600
		end_sec:               1700007200
		gco2e_per_kwh:         c1
		uncertainty_rel:       u1
		price_per_kwh:         0.20
		has_price:             true
		available_capacity_kw: cap1
	}
	return new_forecast(ForecastConfig{
		region:            make_region()
		accounting_method: method
		source_tag:        'grid-forecast-v1'
		issued_at:         make_ts(issued_sec, 0)!
		max_age_sec:       900
		timezone:          make_tz()
		slots:             slots
	})
}

fn expect_err_code(err_val IError, expected_code int) {
	assert errors.code_of(err_val) == expected_code
	errors.destroy_error(err_val)
}

fn test_unset_configs_fail_closed() ! {
	if _ := new_planner(CostModel{}, SchedulePolicy{
		stale_policy:      .fail_closed
		max_slots:         8
		min_savings_ratio: 0.0
		max_lp_iterations: 100
	})
	{
		assert false
	} else {
		expect_err_code(err, err_invalid_config)
	}

	if _ := new_planner(CostModel{
		carbon_weight:      1.0
		uncertainty_policy: .expected_mean
	}, SchedulePolicy{})
	{
		assert false
	} else {
		expect_err_code(err, err_invalid_config)
	}

	mut f := Forecast{}
	assert !f.is_valid()
	assert f.slot_at(0) == none
	f.destroy()
}

fn check_freshness_cases(f &Forecast) ! {
	assert f.is_fresh(make_ts(1700000900, 0)!)!
	assert !(f.is_fresh(make_ts(1700000900, 1)!)!)
	if _ := f.is_fresh(make_ts(1699999999, 999_999_999)!) {
		assert false
	} else {
		expect_err_code(err, err_future_timestamp)
	}
}

fn test_forecast_lifecycle_and_freshness_boundaries() ! {
	mut f := make_two_slot_forecast(1700000000, .marginal, 420.0, 0.1, 10.0, 110.0, 0.1, 10.0)!
	defer {
		f.destroy()
	}
	assert f.is_valid()
	assert f.slot_count() == 2
	assert f.slot_at(0)?.start_sec == 1700000000
	assert f.slot_at(2) == none

	// Exact max_age_sec boundary is fresh; +1ns is stale; issued_at > as_of is future.
	check_freshness_cases(&f)!

	f.destroy()
	f.destroy()
	assert !f.is_valid()
}

fn test_inflexible_never_deferred_and_deferrable_chooses_lower_carbon() ! {
	ctx := bctx.background()
	as_of := make_ts(1700000100, 0)!
	mut f := make_two_slot_forecast(1700000000, .marginal, 420.0, 0.0, 10.0, 110.0, 0.0, 10.0)!
	defer {
		f.destroy()
	}
	planner := make_planner(.fail_closed, .expected_mean, 0.0, 0.0)!

	inflex := FlexibleJob{
		job_id:                 1
		flexibility:            .inflexible_immediate
		earliest_start_sec:     1700000000
		deadline_sec:           1700007200
		duration_sec:           3600
		energy_kwh:             5.0
		power_kw:               5.0
		min_quality_score:      0.8
		baseline_quality_score: 0.9
		max_deferral_sec:       3600
	}
	d_inf := planner.choose(&ctx, inflex, &f, as_of)!
	assert d_inf.feasible
	assert d_inf.chosen_start_sec == 1700000000
	assert !d_inf.used_fallback
	assert d_inf.fallback_reason == .inflexible_job

	deferrable := FlexibleJob{
		...inflex
		job_id:      2
		flexibility: .deferrable_window
	}
	d_def := planner.choose(&ctx, deferrable, &f, as_of)!
	assert d_def.feasible
	assert d_def.chosen_start_sec == 1700003600
	assert d_def.accounting_method == .marginal
	assert math.abs(d_def.carbon_savings_gco2e - 1550.0) < 1e-9
	assert !d_def.used_fallback
	assert d_def.fallback_reason == .none
}

fn test_stale_and_future_forecast_precedence() ! {
	ctx := bctx.background()
	stale_as_of := make_ts(1700001000, 0)!
	future_as_of := make_ts(1699999000, 0)!
	mut f := make_two_slot_forecast(1700000000, .location_based, 300.0, 0.0, 10.0, 100.0, 0.0, 10.0)!
	defer {
		f.destroy()
	}
	job := FlexibleJob{
		job_id:                 3
		flexibility:            .deferrable_window
		earliest_start_sec:     1700000000
		deadline_sec:           1700007200
		duration_sec:           3600
		energy_kwh:             4.0
		power_kw:               4.0
		min_quality_score:      0.5
		baseline_quality_score: 0.8
		max_deferral_sec:       3600
	}

	p_closed := make_planner(.fail_closed, .expected_mean, 0.0, 0.0)!
	if _ := p_closed.choose(&ctx, job, &f, stale_as_of) {
		assert false
	} else {
		expect_err_code(err, err_stale_forecast)
	}

	p_fb := make_planner(.fallback_immediate, .expected_mean, 0.0, 0.0)!
	d_fb := p_fb.choose(&ctx, job, &f, stale_as_of)!
	assert d_fb.chosen_start_sec == 1700000000
	assert d_fb.used_fallback
	assert d_fb.fallback_reason == .stale_forecast
	assert !d_fb.feasible
	assert math.is_nan(d_fb.chosen_carbon_gco2e)
	assert math.is_nan(d_fb.baseline_carbon_gco2e)
	assert math.is_nan(d_fb.carbon_savings_gco2e)
	assert math.is_nan(d_fb.chosen_cost)
	assert math.is_nan(d_fb.baseline_cost)

	if _ := p_fb.choose(&ctx, job, &f, future_as_of) {
		assert false
	} else {
		expect_err_code(err, err_future_timestamp)
	}
}

fn test_robust_uncertainty_and_min_savings_ratio() ! {
	ctx := bctx.background()
	as_of := make_ts(1700000100, 0)!
	mut f := make_two_slot_forecast(1700000000, .market_based_residual, 100.0, 0.8, 10.0, 120.0, 0.1, 10.0)!
	defer {
		f.destroy()
	}
	job := FlexibleJob{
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

	p_mean := make_planner(.fail_closed, .expected_mean, 0.0, 0.0)!
	d_mean := p_mean.choose(&ctx, job, &f, as_of)!
	assert d_mean.chosen_start_sec == 1700000000

	p_robust := make_planner(.fail_closed, .upper_confidence_robust, 0.0, 0.0)!
	d_robust := p_robust.choose(&ctx, job, &f, as_of)!
	assert d_robust.chosen_start_sec == 1700003600

	// 180 vs 132 -> ratio ~ 0.2667; requiring 0.5 keeps baseline.
	p_thresh := make_planner(.fail_closed, .upper_confidence_robust, 0.5, 0.0)!
	d_thresh := p_thresh.choose(&ctx, job, &f, as_of)!
	assert d_thresh.chosen_start_sec == 1700000000
	assert d_thresh.used_fallback
	assert d_thresh.fallback_reason == .below_min_savings
}

fn test_infeasible_capacity_gap_missing_price_and_context_cancel() ! {
	mut root := bctx.background()
	as_of := make_ts(1700000100, 0)!
	mut f_low_cap := make_two_slot_forecast(1700000000, .location_based, 100.0, 0.0, 2.0, 100.0, 0.0, 2.0)!
	defer {
		f_low_cap.destroy()
	}
	p := make_planner(.fail_closed, .expected_mean, 0.0, 0.0)!
	job := FlexibleJob{
		job_id:                 5
		flexibility:            .deferrable_window
		earliest_start_sec:     1700000000
		deadline_sec:           1700007200
		duration_sec:           3600
		energy_kwh:             4.0
		power_kw:               5.0
		min_quality_score:      0.5
		baseline_quality_score: 0.9
		max_deferral_sec:       3600
	}
	if _ := p.choose(&root, job, &f_low_cap, as_of) {
		assert false
	} else {
		expect_err_code(err, err_infeasible)
	}

	// Gap in forecast slots
	mut gap_slots := []ForecastSlot{cap: 2}
	unsafe { gap_slots.flags.set(.noslices) }
	defer {
		unsafe { gap_slots.free() }
	}
	gap_slots << ForecastSlot{
		start_sec:             1700000000
		end_sec:               1700001800
		gco2e_per_kwh:         100.0
		available_capacity_kw: 10.0
	}
	gap_slots << ForecastSlot{
		start_sec:             1700002400
		end_sec:               1700007200
		gco2e_per_kwh:         100.0
		available_capacity_kw: 10.0
	}
	mut f_gap := new_forecast(ForecastConfig{
		region:            make_region()
		accounting_method: .location_based
		source_tag:        'grid-gap'
		issued_at:         make_ts(1700000000, 0)!
		max_age_sec:       900
		timezone:          make_tz()
		slots:             gap_slots
	})!
	defer {
		f_gap.destroy()
	}
	if _ := p.choose(&root, FlexibleJob{
		...job
		flexibility: .inflexible_immediate
	}, &f_gap, as_of)
	{
		assert false
	} else {
		expect_err_code(err, err_infeasible)
	}

	// Positive energy_cost_weight without price
	p_price := make_planner(.fail_closed, .expected_mean, 0.0, 1.0)!
	if _ := p_price.choose(&root, FlexibleJob{
		...job
		flexibility: .inflexible_immediate
	}, &f_gap, as_of)
	{
		assert false
	} else {
		expect_err_code(err, err_invalid_forecast)
	}

	// Context cancellation
	mut c_ctx, mut cancel := bctx.with_cancel(mut root, bctx.ContextOptions{
		max_callbacks: 1
		max_children:  1
	})!
	defer {
		c_ctx.destroy()
		cancel.close()
	}
	cancel.cancel()
	if _ := p.choose(&c_ctx, job, &f_low_cap, as_of) {
		assert false
	} else {
		expect_err_code(err, err_canceled)
	}
}

fn test_job_validation_and_batch_lp() ! {
	ctx := bctx.background()
	as_of := make_ts(1700000100, 0)!
	mut f := make_two_slot_forecast(1700000000, .marginal, 400.0, 0.0, 6.0, 100.0, 0.0, 10.0)!
	defer {
		f.destroy()
	}
	p := make_planner(.fail_closed, .expected_mean, 0.0, 0.0)!

	// Energy > power * duration rejected
	bad_job := FlexibleJob{
		job_id:                 6
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700007200
		duration_sec:           3600
		energy_kwh:             10.0
		power_kw:               5.0
		min_quality_score:      0.5
		baseline_quality_score: 0.9
		max_deferral_sec:       3600
	}
	if _ := bad_job.validate() {
		assert false
	} else {
		expect_err_code(err, err_invalid_input)
	}

	// Wrong flexibility kind rejected by plan_batch_lp
	mut wrong_jobs := []FlexibleJob{cap: 1}
	unsafe { wrong_jobs.flags.set(.noslices) }
	defer {
		unsafe { wrong_jobs.free() }
	}
	wrong_jobs << FlexibleJob{
		...bad_job
		flexibility: .deferrable_window
		energy_kwh:  5.0
	}
	if mut bs_bad := plan_batch_lp(&ctx, p, wrong_jobs, &f, as_of) {
		bs_bad.destroy()
		assert false
	} else {
		expect_err_code(err, err_invalid_input)
	}

	// Duplicate job_id rejected
	mut dup_jobs := []FlexibleJob{cap: 2}
	unsafe { dup_jobs.flags.set(.noslices) }
	defer {
		unsafe { dup_jobs.free() }
	}
	dup_jobs << FlexibleJob{
		...bad_job
		energy_kwh: 4.0
	}
	dup_jobs << FlexibleJob{
		...bad_job
		energy_kwh: 4.0
	}
	if mut bs_dup := plan_batch_lp(&ctx, p, dup_jobs, &f, as_of) {
		bs_dup.destroy()
		assert false
	} else {
		expect_err_code(err, err_invalid_input)
	}

	// Valid multi-job LP conservation
	mut jobs := []FlexibleJob{cap: 2}
	unsafe { jobs.flags.set(.noslices) }
	defer {
		unsafe { jobs.free() }
	}
	jobs << FlexibleJob{
		job_id:                 10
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
	jobs << FlexibleJob{
		job_id:                 11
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
	mut bs := plan_batch_lp(&ctx, p, jobs, &f, as_of)!
	defer {
		bs.destroy()
	}
	assert bs.is_valid()
	assert bs.accounting_method == .marginal
	assert bs.max_conservation_residual_kwh <= 1e-5
	assert math.abs(bs.total_carbon_gco2e - 1000.0) < 1e-5
	assert bs.allocation_count() >= 2
	assert bs.allocation_at(bs.allocation_count()) == none
}

fn test_choose_end_aligned_breakpoint_counterexample() ! {
	ctx := bctx.background()
	as_of := make_ts(1700000100, 0)!
	p := make_planner(.fail_closed, .expected_mean, 0.0, 0.0)!

	mut slots := []ForecastSlot{cap: 3}
	unsafe { slots.flags.set(.noslices) }
	defer {
		unsafe { slots.free() }
	}
	slots << ForecastSlot{
		start_sec:             1700000000
		end_sec:               1700003600
		gco2e_per_kwh:         300.0
		available_capacity_kw: 5.0
	}
	slots << ForecastSlot{
		start_sec:             1700003600
		end_sec:               1700007200
		gco2e_per_kwh:         100.0
		available_capacity_kw: 5.0
	}
	slots << ForecastSlot{
		start_sec:             1700007200
		end_sec:               1700010800
		gco2e_per_kwh:         500.0
		available_capacity_kw: 5.0
	}
	mut f := new_forecast(ForecastConfig{
		region:            make_region()
		accounting_method: .marginal
		source_tag:        'end-aligned'
		issued_at:         make_ts(1700000000, 0)!
		max_age_sec:       900
		timezone:          make_tz()
		slots:             slots
	})!
	defer {
		f.destroy()
	}

	// 1.5h job (5400s): t=0h -> 350, t=1h -> 350, t=0.5h (end-aligned to slot 1) -> 250.
	job := FlexibleJob{
		job_id:                 20
		flexibility:            .deferrable_window
		earliest_start_sec:     1700000000
		deadline_sec:           1700010800
		duration_sec:           5400
		energy_kwh:             1.5
		power_kw:               1.0
		min_quality_score:      0.5
		baseline_quality_score: 0.9
		max_deferral_sec:       5400
	}
	dec := p.choose(&ctx, job, &f, as_of)!
	assert dec.feasible
	assert dec.chosen_start_sec == 1700001800
	assert math.abs(dec.chosen_carbon_gco2e - 250.0) < 1e-6
}

fn test_batch_lp_partial_slot_coincident_vs_disjoint_and_max_deferral() ! {
	ctx := bctx.background()
	as_of := make_ts(1700000100, 0)!
	p := make_planner(.fail_closed, .expected_mean, 0.0, 0.0)!

	// 1h slot with 1.0 kW capacity.
	mut one_slot := []ForecastSlot{cap: 1}
	unsafe { one_slot.flags.set(.noslices) }
	defer {
		unsafe { one_slot.free() }
	}
	one_slot << ForecastSlot{
		start_sec:             1700000000
		end_sec:               1700003600
		gco2e_per_kwh:         200.0
		available_capacity_kw: 1.0
	}
	mut f_one := new_forecast(ForecastConfig{
		region:            make_region()
		accounting_method: .marginal
		source_tag:        'partial-slot'
		issued_at:         make_ts(1700000000, 0)!
		max_age_sec:       900
		timezone:          make_tz()
		slots:             one_slot
	})!
	defer {
		f_one.destroy()
	}

	// Coincident half-hour jobs: both need 0.5 kWh in [0, 1800) under 1.0 kW -> infeasible!
	mut coinc := []FlexibleJob{cap: 2}
	unsafe { coinc.flags.set(.noslices) }
	defer {
		unsafe { coinc.free() }
	}
	coinc << FlexibleJob{
		job_id:                 30
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700001800
		duration_sec:           1800
		energy_kwh:             0.5
		power_kw:               1.0
		min_quality_score:      0.5
		baseline_quality_score: 0.9
		max_deferral_sec:       0
	}
	coinc << FlexibleJob{
		job_id:                 31
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700001800
		duration_sec:           1800
		energy_kwh:             0.5
		power_kw:               1.0
		min_quality_score:      0.5
		baseline_quality_score: 0.9
		max_deferral_sec:       0
	}
	if mut bs_coinc := plan_batch_lp(&ctx, p, coinc, &f_one, as_of) {
		bs_coinc.destroy()
		assert false
	} else {
		expect_err_code(err, err_infeasible)
	}

	// Disjoint half-hour jobs: [0, 1800) and [1800, 3600) each 0.5 kWh -> feasible!
	mut disj := []FlexibleJob{cap: 2}
	unsafe { disj.flags.set(.noslices) }
	defer {
		unsafe { disj.free() }
	}
	disj << coinc[0]
	disj << FlexibleJob{
		job_id:                 32
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700001800
		deadline_sec:           1700003600
		duration_sec:           1800
		energy_kwh:             0.5
		power_kw:               1.0
		min_quality_score:      0.5
		baseline_quality_score: 0.9
		max_deferral_sec:       0
	}
	mut bs_disj := plan_batch_lp(&ctx, p, disj, &f_one, as_of)!
	defer {
		bs_disj.destroy()
	}
	assert bs_disj.max_conservation_residual_kwh <= 1e-5
	assert math.abs(bs_disj.total_carbon_gco2e - 200.0) < 1e-5

	// max_deferral_sec == 0 with cheaper hour 2 -> job MUST stay in hour 1!
	mut f_two := make_two_slot_forecast(1700000000, .marginal, 500.0, 0.0, 5.0, 50.0,
		0.0, 5.0)!
	defer {
		f_two.destroy()
	}
	mut no_def := []FlexibleJob{cap: 1}
	unsafe { no_def.flags.set(.noslices) }
	defer {
		unsafe { no_def.free() }
	}
	no_def << FlexibleJob{
		job_id:                 33
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700007200
		duration_sec:           3600
		energy_kwh:             2.0
		power_kw:               2.0
		min_quality_score:      0.5
		baseline_quality_score: 0.9
		max_deferral_sec:       0
	}
	mut bs_nd := plan_batch_lp(&ctx, p, no_def, &f_two, as_of)!
	defer {
		bs_nd.destroy()
	}
	assert bs_nd.allocation_count() == 1
	al_nd := bs_nd.allocation_at(0)?
	assert al_nd.slot_index == 0
	assert math.abs(al_nd.energy_kwh - 2.0) < 1e-6
	assert math.abs(bs_nd.total_carbon_gco2e - 1000.0) < 1e-5
}

fn test_non_finite_carbon_overflow_rejected() ! {
	ctx := bctx.background()
	as_of := make_ts(1700000100, 0)!
	p := make_planner(.fail_closed, .expected_mean, 0.0, 0.0)!
	mut f_huge := make_two_slot_forecast(1700000000, .marginal, 1e308, 0.0, 10.0, 1e308,
		0.0, 10.0)!
	defer {
		f_huge.destroy()
	}
	job := FlexibleJob{
		job_id:                 40
		flexibility:            .deferrable_window
		earliest_start_sec:     1700000000
		deadline_sec:           1700007200
		duration_sec:           3600
		energy_kwh:             2.0
		power_kw:               2.0
		min_quality_score:      0.5
		baseline_quality_score: 0.9
		max_deferral_sec:       3600
	}
	if _ := p.choose(&ctx, job, &f_huge, as_of) {
		assert false
	} else {
		expect_err_code(err, err_invalid_input)
	}

	mut jobs := []FlexibleJob{cap: 1}
	unsafe { jobs.flags.set(.noslices) }
	defer {
		unsafe { jobs.free() }
	}
	jobs << FlexibleJob{
		...job
		flexibility: .interruptible_slots
	}
	if mut bs_huge := plan_batch_lp(&ctx, p, jobs, &f_huge, as_of) {
		bs_huge.destroy()
		assert false
	} else {
		expect_err_code(err, err_solver_failed)
	}
}
