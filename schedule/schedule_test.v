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

fn make_default_flow_cfg() BatchFlowConfig {
	return BatchFlowConfig{
		max_jobs:             128
		max_subintervals:     1024
		max_edges:            32_768
		max_augmentations:    10_000
		conservation_tol_kwh: 1e-6
		optimality_check:     .primal_and_dual
	}
}

fn test_ad79_impediment_precedence_and_cancellation_spike() ! {
	ctx := bctx.background()
	as_of := make_ts(1700000100, 0)!
	p_price := make_planner(.fail_closed, .expected_mean, 0.0, 1.0)!

	// Precedence case 1: gap before missing price -> gap wins (infeasible, NOT err_invalid_forecast).
	mut s1 := []ForecastSlot{cap: 3}
	unsafe { s1.flags.set(.noslices) }
	defer {
		unsafe { s1.free() }
	}
	s1 << ForecastSlot{
		start_sec:             1700000000
		end_sec:               1700001800
		gco2e_per_kwh:         100.0
		price_per_kwh:         0.10
		has_price:             true
		available_capacity_kw: 10.0
	}
	s1 << ForecastSlot{
		start_sec:             1700002400
		end_sec:               1700004200
		gco2e_per_kwh:         100.0
		has_price:             false
		available_capacity_kw: 10.0
	}
	s1 << ForecastSlot{
		start_sec:             1700004200
		end_sec:               1700007200
		gco2e_per_kwh:         100.0
		price_per_kwh:         0.10
		has_price:             true
		available_capacity_kw: 10.0
	}
	mut f1 := new_forecast(ForecastConfig{
		region:            make_region()
		accounting_method: .location_based
		source_tag:        'prec-gap-first'
		issued_at:         make_ts(1700000000, 0)!
		max_age_sec:       900
		timezone:          make_tz()
		slots:             s1
	})!
	defer {
		f1.destroy()
	}
	job1 := FlexibleJob{
		job_id:                 50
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
	if _ := p_price.choose(&ctx, job1, &f1, as_of) {
		assert false
	} else {
		expect_err_code(err, err_infeasible)
	}

	// Precedence case 2: missing price + low capacity on same slot, AND window extending past
	// forecast end after a missing-price slot -> err_invalid_forecast wins in both!
	mut s2 := []ForecastSlot{cap: 2}
	unsafe { s2.flags.set(.noslices) }
	defer {
		unsafe { s2.free() }
	}
	s2 << ForecastSlot{
		start_sec:             1700000000
		end_sec:               1700001800
		gco2e_per_kwh:         100.0
		price_per_kwh:         0.10
		has_price:             true
		available_capacity_kw: 10.0
	}
	s2 << ForecastSlot{
		start_sec:             1700001800
		end_sec:               1700003000
		gco2e_per_kwh:         100.0
		has_price:             false
		available_capacity_kw: 1.0
	}
	mut f2 := new_forecast(ForecastConfig{
		region:            make_region()
		accounting_method: .location_based
		source_tag:        'prec-miss-first'
		issued_at:         make_ts(1700000000, 0)!
		max_age_sec:       900
		timezone:          make_tz()
		slots:             s2
	})!
	defer {
		f2.destroy()
	}
	if _ := p_price.choose(&ctx, job1, &f2, as_of) {
		assert false
	} else {
		expect_err_code(err, err_invalid_forecast)
	}

	// Precedence case 3: low capacity at slot 0 before missing price at slot 1 -> infeasible wins.
	mut s3 := []ForecastSlot{cap: 2}
	unsafe { s3.flags.set(.noslices) }
	defer {
		unsafe { s3.free() }
	}
	s3 << ForecastSlot{
		start_sec:             1700000000
		end_sec:               1700001800
		gco2e_per_kwh:         100.0
		price_per_kwh:         0.10
		has_price:             true
		available_capacity_kw: 1.0
	}
	s3 << ForecastSlot{
		start_sec:             1700001800
		end_sec:               1700003600
		gco2e_per_kwh:         100.0
		has_price:             false
		available_capacity_kw: 10.0
	}
	mut f3 := new_forecast(ForecastConfig{
		region:            make_region()
		accounting_method: .location_based
		source_tag:        'prec-lowcap-first'
		issued_at:         make_ts(1700000000, 0)!
		max_age_sec:       900
		timezone:          make_tz()
		slots:             s3
	})!
	defer {
		f3.destroy()
	}
	if _ := p_price.choose(&ctx, job1, &f3, as_of) {
		assert false
	} else {
		expect_err_code(err, err_infeasible)
	}

	// Cancellation spike: slot 0 = 1e16, slots 1..11 = 100.0 except slot 6 = 99.999999.
	// Prefix subtraction alone would cancel; lazy segment tree + direct verification must pick
	// the exact earliest window covering slot 6.
	mut s4 := []ForecastSlot{cap: 12}
	unsafe { s4.flags.set(.noslices) }
	defer {
		unsafe { s4.free() }
	}
	for i := 0; i < 12; i++ {
		mut c_val := 100.0
		if i == 0 {
			c_val = 1e16
		} else if i == 6 {
			c_val = 99.999
		}
		s4 << ForecastSlot{
			start_sec:             1700000000 + i64(i) * 600
			end_sec:               1700000000 + i64(i + 1) * 600
			gco2e_per_kwh:         c_val
			price_per_kwh:         0.10
			has_price:             true
			available_capacity_kw: 10.0
		}
	}
	mut f4 := new_forecast(ForecastConfig{
		region:            make_region()
		accounting_method: .marginal
		source_tag:        'cancel-spike'
		issued_at:         make_ts(1700000000, 0)!
		max_age_sec:       900
		timezone:          make_tz()
		slots:             s4
	})!
	defer {
		f4.destroy()
	}
	p_c := make_planner(.fail_closed, .expected_mean, 0.0, 0.0)!
	job_spike := FlexibleJob{
		job_id:                 51
		flexibility:            .deferrable_window
		earliest_start_sec:     1700000000
		deadline_sec:           1700000000 + 12 * 600
		duration_sec:           2400
		energy_kwh:             4.0
		power_kw:               6.0
		min_quality_score:      0.5
		baseline_quality_score: 0.9
		max_deferral_sec:       12 * 600
	}
	dec_spike := p_c.choose(&ctx, job_spike, &f4, as_of)!
	assert dec_spike.feasible
	// Earliest 4-slot window covering slot 6 without slot 0 is slots 3..6 (start = +1800s).
	assert dec_spike.chosen_start_sec == 1700001800
}

fn test_batch_flow_config_validation_and_negative_cases() ! {
	mut root := bctx.background()
	as_of := make_ts(1700000100, 0)!
	mut f := make_two_slot_forecast(1700000000, .marginal, 400.0, 0.0, 6.0, 100.0, 0.0, 10.0)!
	defer {
		f.destroy()
	}
	p := make_planner(.fail_closed, .expected_mean, 0.0, 0.0)!
	cfg := make_default_flow_cfg()

	// Unset BatchFlowConfig fails closed with err_invalid_config.
	if _ := (BatchFlowConfig{}).validate() {
		assert false
	} else {
		expect_err_code(err, err_invalid_config)
	}
	if _ := (BatchFlowConfig{
		...cfg
		optimality_check: .unset
	}).validate()
	{
		assert false
	} else {
		expect_err_code(err, err_invalid_config)
	}
	if _ := (BatchFlowConfig{
		...cfg
		conservation_tol_kwh: 0.0
	}).validate()
	{
		assert false
	} else {
		expect_err_code(err, err_invalid_config)
	}
	if _ := (TariffTranche{
		slot_index:    -1
		capacity_kw:   5.0
		price_per_kwh: 0.1
	}).validate()
	{
		assert false
	} else {
		expect_err_code(err, err_invalid_input)
	}

	mut jobs := []FlexibleJob{cap: 2}
	unsafe { jobs.flags.set(.noslices) }
	defer {
		unsafe { jobs.free() }
	}
	jobs << FlexibleJob{
		job_id:                 60
		flexibility:            .deferrable_window
		earliest_start_sec:     1700000000
		deadline_sec:           1700007200
		duration_sec:           3600
		energy_kwh:             4.0
		power_kw:               4.0
		min_quality_score:      0.5
		baseline_quality_score: 0.9
		max_deferral_sec:       3600
	}
	// Non-interruptible job rejected
	if mut bs := plan_batch_flow(&root, p, jobs, &f, as_of, cfg) {
		bs.destroy()
		assert false
	} else {
		expect_err_code(err, err_invalid_input)
	}

	// Duplicate job_id rejected
	jobs[0] = FlexibleJob{
		...jobs[0]
		flexibility: .interruptible_slots
	}
	jobs << jobs[0]
	if mut bs := plan_batch_flow(&root, p, jobs, &f, as_of, cfg) {
		bs.destroy()
		assert false
	} else {
		expect_err_code(err, err_invalid_input)
	}

	// Empty tranches rejected by plan_batch_flow_piecewise
	jobs[1] = FlexibleJob{
		...jobs[0]
		job_id: 61
	}
	empty_tr := []TariffTranche{}
	if mut bs := plan_batch_flow_piecewise(&root, p, jobs, &f, as_of, empty_tr, cfg) {
		bs.destroy()
		assert false
	} else {
		expect_err_code(err, err_invalid_input)
	}

	// Non-convex (decreasing) tranche prices rejected
	mut bad_tr := []TariffTranche{cap: 2}
	unsafe { bad_tr.flags.set(.noslices) }
	defer {
		unsafe { bad_tr.free() }
	}
	bad_tr << TariffTranche{
		slot_index:    0
		capacity_kw:   3.0
		price_per_kwh: 0.30
	}
	bad_tr << TariffTranche{
		slot_index:    0
		capacity_kw:   3.0
		price_per_kwh: 0.10
	}
	if mut bs := plan_batch_flow_piecewise(&root, p, jobs, &f, as_of, bad_tr, cfg) {
		bs.destroy()
		assert false
	} else {
		expect_err_code(err, err_invalid_input)
	}

	// Tranche capacity sum exceeding available_capacity_kw rejected
	mut over_tr := []TariffTranche{cap: 2}
	unsafe { over_tr.flags.set(.noslices) }
	defer {
		unsafe { over_tr.free() }
	}
	over_tr << TariffTranche{
		slot_index:    0
		capacity_kw:   4.0
		price_per_kwh: 0.10
	}
	over_tr << TariffTranche{
		slot_index:    0
		capacity_kw:   4.0
		price_per_kwh: 0.20
	}
	if mut bs := plan_batch_flow_piecewise(&root, p, jobs, &f, as_of, over_tr, cfg) {
		bs.destroy()
		assert false
	} else {
		expect_err_code(err, err_invalid_input)
	}

	// Context cancellation respected
	mut c_ctx, mut cancel := bctx.with_cancel(mut root, bctx.ContextOptions{
		max_callbacks: 1
		max_children:  1
	})!
	defer {
		c_ctx.destroy()
		cancel.close()
	}
	cancel.cancel()
	if mut bs := plan_batch_flow(&c_ctx, p, jobs, &f, as_of, cfg) {
		bs.destroy()
		assert false
	} else {
		expect_err_code(err, err_canceled)
	}
}

fn test_batch_flow_linear_piecewise_and_lifecycle() ! {
	ctx := bctx.background()
	as_of := make_ts(1700000100, 0)!
	mut f := make_two_slot_forecast(1700000000, .marginal, 400.0, 0.0, 6.0, 100.0, 0.0, 10.0)!
	defer {
		f.destroy()
	}
	p_carb := make_planner(.fail_closed, .expected_mean, 0.0, 0.0)!
	cfg := make_default_flow_cfg()

	mut jobs := []FlexibleJob{cap: 2}
	unsafe { jobs.flags.set(.noslices) }
	defer {
		unsafe { jobs.free() }
	}
	jobs << FlexibleJob{
		job_id:                 70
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
		job_id:                 71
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
	mut bs := plan_batch_flow(&ctx, p_carb, jobs, &f, as_of, cfg)!
	defer {
		bs.destroy()
	}
	assert bs.is_valid()
	assert bs.accounting_method == .marginal
	assert bs.max_conservation_residual_kwh <= 1e-9
	assert math.abs(bs.total_carbon_gco2e - 1000.0) < 1e-9
	assert math.abs(bs.total_cost - 1000.0) < 1e-9
	// Idempotent double destroy
	bs.destroy()
	bs.destroy()
	assert !bs.is_valid()

	// Piecewise-linear convex tariff: slot 1 has 4 kW @ 0.05 + 6 kW @ 0.50;
	// slot 0 has 6 kW @ 0.15. With carbon_weight=0, energy_cost_weight=100:
	// 10 kWh demand must fill 4 kWh in slot 1 (@0.05 -> 20), then 6 kWh in slot 0 (@0.15 -> 90),
	// total_cost = 110.0 (avoiding the expensive 0.50 tranche of slot 1!).
	p_tar := new_planner(CostModel{
		carbon_weight:      0.0
		energy_cost_weight: 100.0
		uncertainty_policy: .expected_mean
	}, SchedulePolicy{
		stale_policy:      .fail_closed
		max_slots:         64
		min_savings_ratio: 0.0
		max_lp_iterations: 2000
	})!
	mut tranches := []TariffTranche{cap: 3}
	unsafe { tranches.flags.set(.noslices) }
	defer {
		unsafe { tranches.free() }
	}
	tranches << TariffTranche{
		slot_index:    0
		capacity_kw:   6.0
		price_per_kwh: 0.15
	}
	tranches << TariffTranche{
		slot_index:    1
		capacity_kw:   4.0
		price_per_kwh: 0.05
	}
	tranches << TariffTranche{
		slot_index:    1
		capacity_kw:   6.0
		price_per_kwh: 0.50
	}
	mut bs_pw := plan_batch_flow_piecewise(&ctx, p_tar, jobs, &f, as_of, tranches, cfg)!
	defer {
		bs_pw.destroy()
	}
	assert bs_pw.max_conservation_residual_kwh <= 1e-9
	assert math.abs(bs_pw.total_cost - 110.0) < 1e-9
	// Raw carbon: 4 kWh * 100 + 6 kWh * 400 = 2800 gCO2e.
	assert math.abs(bs_pw.total_carbon_gco2e - 2800.0) < 1e-9
}

fn test_ad79_subnormal_underflow_counterexample_and_max_slots_bound() ! {
	ctx := bctx.background()
	as_of := make_ts(1700000100, 0)!

	// Adv B1 regression: gradual underflow in weighted pre-multiplication must NOT prune true winner.
	m_val := math.pow(2.0, -1022.0)
	cw := math.pow(2.0, -53.0)
	p := new_planner(CostModel{
		carbon_weight:      cw
		energy_cost_weight: 0.0
		uncertainty_policy: .expected_mean
	}, SchedulePolicy{
		stale_policy:      .fail_closed
		max_slots:         16
		min_savings_ratio: 0.0
		max_lp_iterations: 2000
	})!

	mut slots := []ForecastSlot{cap: 6}
	unsafe { slots.flags.set(.noslices) }
	defer {
		unsafe { slots.free() }
	}
	// Group 1 [0..10800): M, M, M -> direct cost 2u; Group 2 [14400..25200): 2M, 0, 0 -> direct cost u.
	slots << ForecastSlot{
		start_sec:             0
		end_sec:               3600
		gco2e_per_kwh:         m_val
		available_capacity_kw: 2.0
	}
	slots << ForecastSlot{
		start_sec:             3600
		end_sec:               7200
		gco2e_per_kwh:         m_val
		available_capacity_kw: 2.0
	}
	slots << ForecastSlot{
		start_sec:             7200
		end_sec:               10800
		gco2e_per_kwh:         m_val
		available_capacity_kw: 2.0
	}
	slots << ForecastSlot{
		start_sec:             14400
		end_sec:               18000
		gco2e_per_kwh:         2.0 * m_val
		available_capacity_kw: 2.0
	}
	slots << ForecastSlot{
		start_sec:             18000
		end_sec:               21600
		gco2e_per_kwh:         0.0
		available_capacity_kw: 2.0
	}
	slots << ForecastSlot{
		start_sec:             21600
		end_sec:               25200
		gco2e_per_kwh:         0.0
		available_capacity_kw: 2.0
	}
	mut f := new_forecast(ForecastConfig{
		region:            make_region()
		accounting_method: .marginal
		source_tag:        'subnormal-b1'
		issued_at:         make_ts(1700000000, 0)!
		max_age_sec:       900
		timezone:          make_tz()
		slots:             slots
	})!
	defer {
		f.destroy()
	}
	job := FlexibleJob{
		job_id:                 80
		flexibility:            .deferrable_window
		earliest_start_sec:     0
		deadline_sec:           25200
		duration_sec:           10800
		energy_kwh:             3.0
		power_kw:               1.0
		min_quality_score:      0.5
		baseline_quality_score: 0.9
		max_deferral_sec:       14400
	}
	dec := p.choose(&ctx, job, &f, as_of)!
	assert dec.feasible
	assert dec.chosen_start_sec == 14400

	// Rev N1: max_forecast_slots = 16_384 accept / 16_385 reject boundary.
	mut max_slots := []ForecastSlot{cap: max_forecast_slots + 1}
	unsafe { max_slots.flags.set(.noslices) }
	defer {
		unsafe { max_slots.free() }
	}
	for i := 0; i < max_forecast_slots; i++ {
		max_slots << ForecastSlot{
			start_sec:             1700000000 + i64(i) * 60
			end_sec:               1700000000 + i64(i + 1) * 60
			gco2e_per_kwh:         100.0
			available_capacity_kw: 5.0
		}
	}
	mut f_max := new_forecast(ForecastConfig{
		region:            make_region()
		accounting_method: .marginal
		source_tag:        'max-slots-ok'
		issued_at:         make_ts(1700000000, 0)!
		max_age_sec:       900
		timezone:          make_tz()
		slots:             max_slots
	})!
	assert f_max.slot_count() == max_forecast_slots
	f_max.destroy()

	max_slots << ForecastSlot{
		start_sec:             1700000000 + i64(max_forecast_slots) * 60
		end_sec:               1700000000 + i64(max_forecast_slots + 1) * 60
		gco2e_per_kwh:         100.0
		available_capacity_kw: 5.0
	}
	if mut f_over := new_forecast(ForecastConfig{
		region:            make_region()
		accounting_method: .marginal
		source_tag:        'max-slots-over'
		issued_at:         make_ts(1700000000, 0)!
		max_age_sec:       900
		timezone:          make_tz()
		slots:             max_slots
	})
	{
		f_over.destroy()
		assert false
	} else {
		expect_err_code(err, err_invalid_forecast)
	}
	if _ := (SchedulePolicy{
		stale_policy:      .fail_closed
		max_slots:         max_forecast_slots + 1
		min_savings_ratio: 0.0
		max_lp_iterations: 100
	}).validate()
	{
		assert false
	} else {
		expect_err_code(err, err_invalid_config)
	}
}

fn test_ad80_adversarial_numerical_invariants_and_dual_negative_control() ! {
	ctx := bctx.background()
	as_of := make_ts(1700000100, 0)!
	cfg := make_default_flow_cfg()

	// Adv B2: tranche capacity exceeding physical available_capacity_kw (1e9 + 0.5 vs 1e9) must fail closed.
	mut b2_slots := []ForecastSlot{cap: 1}
	unsafe { b2_slots.flags.set(.noslices) }
	defer {
		unsafe { b2_slots.free() }
	}
	b2_slots << ForecastSlot{
		start_sec:             1700000000
		end_sec:               1700003600
		gco2e_per_kwh:         100.0
		price_per_kwh:         0.10
		has_price:             true
		available_capacity_kw: 1_000_000_000.0
	}
	mut f_b2 := new_forecast(ForecastConfig{
		region:            make_region()
		accounting_method: .marginal
		source_tag:        'adv-b2'
		issued_at:         make_ts(1700000000, 0)!
		max_age_sec:       900
		timezone:          make_tz()
		slots:             b2_slots
	})!
	defer {
		f_b2.destroy()
	}
	mut b2_jobs := []FlexibleJob{cap: 2}
	unsafe { b2_jobs.flags.set(.noslices) }
	defer {
		unsafe { b2_jobs.free() }
	}
	b2_jobs << FlexibleJob{
		job_id:                 81
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700003600
		duration_sec:           3600
		energy_kwh:             500_000_000.25
		power_kw:               500_000_000.25
		min_quality_score:      0.5
		baseline_quality_score: 0.9
		max_deferral_sec:       0
	}
	b2_jobs << FlexibleJob{
		...b2_jobs[0]
		job_id: 82
	}
	mut b2_tr := []TariffTranche{cap: 1}
	unsafe { b2_tr.flags.set(.noslices) }
	defer {
		unsafe { b2_tr.free() }
	}
	b2_tr << TariffTranche{
		slot_index:    0
		capacity_kw:   1_000_000_000.5
		price_per_kwh: 0.10
	}
	p_std := make_planner(.fail_closed, .expected_mean, 0.0, 1.0)!
	if mut bs_b2 := plan_batch_flow_piecewise(&ctx, p_std, b2_jobs, &f_b2, as_of, b2_tr, cfg) {
		bs_b2.destroy()
		assert false
	} else {
		expect_err_code(err, err_invalid_input)
	}

	// Adv B3: tiny positive job demand (2^-41 kWh) must emit allocation and satisfy 1e-15 conservation.
	e_tiny := math.pow(2.0, -41.0)
	c_huge := math.pow(2.0, 41.0)
	mut b3_slots := []ForecastSlot{cap: 1}
	unsafe { b3_slots.flags.set(.noslices) }
	defer {
		unsafe { b3_slots.free() }
	}
	b3_slots << ForecastSlot{
		start_sec:             1700000000
		end_sec:               1700003600
		gco2e_per_kwh:         c_huge
		available_capacity_kw: 1.0
	}
	mut f_b3 := new_forecast(ForecastConfig{
		region:            make_region()
		accounting_method: .marginal
		source_tag:        'adv-b3'
		issued_at:         make_ts(1700000000, 0)!
		max_age_sec:       900
		timezone:          make_tz()
		slots:             b3_slots
	})!
	defer {
		f_b3.destroy()
	}
	mut b3_jobs := []FlexibleJob{cap: 1}
	unsafe { b3_jobs.flags.set(.noslices) }
	defer {
		unsafe { b3_jobs.free() }
	}
	b3_jobs << FlexibleJob{
		job_id:                 83
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700003600
		duration_sec:           3600
		energy_kwh:             e_tiny
		power_kw:               1.0
		min_quality_score:      0.5
		baseline_quality_score: 0.9
		max_deferral_sec:       0
	}
	p_c := make_planner(.fail_closed, .expected_mean, 0.0, 0.0)!
	mut bs_b3 := plan_batch_flow(&ctx, p_c, b3_jobs, &f_b3, as_of, BatchFlowConfig{
		...cfg
		conservation_tol_kwh: 1e-15
	})!
	defer {
		bs_b3.destroy()
	}
	assert bs_b3.allocation_count() == 1
	al_b3 := bs_b3.allocation_at(0)?
	assert math.abs(al_b3.energy_kwh - e_tiny) == 0.0
	assert bs_b3.max_conservation_residual_kwh == 0.0
	assert math.abs(bs_b3.total_cost - 1.0) < 1e-12

	// Adv B4: tiny-capacity cheap slot (2^-44 kW, cost 0) + expensive slot (1 kW, cost 2^50)
	// must NOT lose 64.0 objective; and feasibility variant (1 - 2^-44) must succeed!
	tiny_cap := math.pow(2.0, -44.0)
	exp_cost := math.pow(2.0, 50.0)
	mut b4_slots := []ForecastSlot{cap: 2}
	unsafe { b4_slots.flags.set(.noslices) }
	defer {
		unsafe { b4_slots.free() }
	}
	b4_slots << ForecastSlot{
		start_sec:             1700000000
		end_sec:               1700003600
		gco2e_per_kwh:         0.0
		available_capacity_kw: tiny_cap
	}
	b4_slots << ForecastSlot{
		start_sec:             1700003600
		end_sec:               1700007200
		gco2e_per_kwh:         exp_cost
		available_capacity_kw: 1.0
	}
	mut f_b4 := new_forecast(ForecastConfig{
		region:            make_region()
		accounting_method: .marginal
		source_tag:        'adv-b4'
		issued_at:         make_ts(1700000000, 0)!
		max_age_sec:       900
		timezone:          make_tz()
		slots:             b4_slots
	})!
	defer {
		f_b4.destroy()
	}
	mut b4_jobs := []FlexibleJob{cap: 1}
	unsafe { b4_jobs.flags.set(.noslices) }
	defer {
		unsafe { b4_jobs.free() }
	}
	b4_jobs << FlexibleJob{
		job_id:                 84
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700007200
		duration_sec:           3600
		energy_kwh:             1.0
		power_kw:               1.0
		min_quality_score:      0.5
		baseline_quality_score: 0.9
		max_deferral_sec:       3600
	}
	mut bs_b4 := plan_batch_flow(&ctx, p_c, b4_jobs, &f_b4, as_of, BatchFlowConfig{
		...cfg
		conservation_tol_kwh: 1e-15
	})!
	defer {
		bs_b4.destroy()
	}
	// Optimal cost = (1 - 2^-44) * 2^50 = 2^50 - 64 = 1125899906842560.
	assert bs_b4.total_cost == 1125899906842560.0
	assert bs_b4.allocation_count() == 2

	// Adv B4 feasibility variant: expensive capacity = 1 - 2^-44, tol = 1e-15 -> feasible!
	b4_slots[1] = ForecastSlot{
		...b4_slots[1]
		available_capacity_kw: 1.0 - tiny_cap
	}
	mut f_b4f := new_forecast(ForecastConfig{
		region:            make_region()
		accounting_method: .marginal
		source_tag:        'adv-b4-feas'
		issued_at:         make_ts(1700000000, 0)!
		max_age_sec:       900
		timezone:          make_tz()
		slots:             b4_slots
	})!
	defer {
		f_b4f.destroy()
	}
	mut bs_b4f := plan_batch_flow(&ctx, p_c, b4_jobs, &f_b4f, as_of, BatchFlowConfig{
		...cfg
		conservation_tol_kwh: 1e-15
	})!
	defer {
		bs_b4f.destroy()
	}
	assert bs_b4f.max_conservation_residual_kwh == 0.0

	// Adv B5: large demand D = 2^54 where D - 1.0 == D must fail closed with err_solver_failed!
	d_big := math.pow(2.0, 54.0)
	mut b5_slots := []ForecastSlot{cap: 5}
	unsafe { b5_slots.flags.set(.noslices) }
	defer {
		unsafe { b5_slots.free() }
	}
	b5_slots << ForecastSlot{
		start_sec:             1700000000
		end_sec:               1700003600
		gco2e_per_kwh:         1.0
		available_capacity_kw: d_big
	}
	for s := 1; s < 5; s++ {
		b5_slots << ForecastSlot{
			start_sec:             1700000000 + i64(s) * 3600
			end_sec:               1700000000 + i64(s + 1) * 3600
			gco2e_per_kwh:         0.0
			available_capacity_kw: 1.0
		}
	}
	mut f_b5 := new_forecast(ForecastConfig{
		region:            make_region()
		accounting_method: .marginal
		source_tag:        'adv-b5'
		issued_at:         make_ts(1700000000, 0)!
		max_age_sec:       900
		timezone:          make_tz()
		slots:             b5_slots
	})!
	defer {
		f_b5.destroy()
	}
	mut b5_jobs := []FlexibleJob{cap: 1}
	unsafe { b5_jobs.flags.set(.noslices) }
	defer {
		unsafe { b5_jobs.free() }
	}
	b5_jobs << FlexibleJob{
		job_id:                 85
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700000000 + 5 * 3600
		duration_sec:           3600
		energy_kwh:             d_big
		power_kw:               d_big
		min_quality_score:      0.5
		baseline_quality_score: 0.9
		max_deferral_sec:       4 * 3600
	}
	if mut bs_b5 := plan_batch_flow(&ctx, p_c, b5_jobs, &f_b5, as_of, cfg) {
		bs_b5.destroy()
		assert false
	} else {
		expect_err_code(err, err_solver_failed)
	}

	// Adv B6: finite sub-interval energies summing to +Inf power_kw (energy / ov_h) must fail closed!
	f_max_val := math.max_f64
	mut b6_slots := []ForecastSlot{cap: 2}
	unsafe { b6_slots.flags.set(.noslices) }
	defer {
		unsafe { b6_slots.free() }
	}
	b6_slots << ForecastSlot{
		start_sec:             1700000000
		end_sec:               1700000007
		gco2e_per_kwh:         0.0
		available_capacity_kw: f_max_val
	}
	b6_slots << ForecastSlot{
		start_sec:             1700000008
		end_sec:               1700000009
		gco2e_per_kwh:         0.0
		available_capacity_kw: 3600.0
	}
	mut f_b6 := new_forecast(ForecastConfig{
		region:            make_region()
		accounting_method: .marginal
		source_tag:        'adv-b6'
		issued_at:         make_ts(1700000000, 0)!
		max_age_sec:       900
		timezone:          make_tz()
		slots:             b6_slots
	})!
	defer {
		f_b6.destroy()
	}
	mut b6_jobs := []FlexibleJob{cap: 2}
	unsafe { b6_jobs.flags.set(.noslices) }
	defer {
		unsafe { b6_jobs.free() }
	}
	e_b6_a := f_max_val * (1.0 / 3600.0) + f_max_val * (6.0 / 3600.0)
	b6_jobs << FlexibleJob{
		job_id:                 86
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700000008
		duration_sec:           8
		energy_kwh:             e_b6_a
		power_kw:               f_max_val
		min_quality_score:      0.5
		baseline_quality_score: 0.9
		max_deferral_sec:       0
	}
	b6_jobs << FlexibleJob{
		job_id:                 87
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000001
		deadline_sec:           1700000009
		duration_sec:           8
		energy_kwh:             1.0
		power_kw:               3600.0
		min_quality_score:      0.5
		baseline_quality_score: 0.9
		max_deferral_sec:       0
	}
	// Adv B6: finite sub-interval energies whose floored capacities cannot satisfy an
	// upward-rounded sum > max_f64 * 7 / 3600 fail closed, and make_slot_allocation directly
	// rejects non-finite (+Inf) energy / ov_h with err_solver_failed.
	if mut bs_b6 := plan_batch_flow(&ctx, p_c, b6_jobs, &f_b6, as_of, cfg) {
		bs_b6.destroy()
		assert false
	} else {
		expect_err_code(err, err_infeasible)
	}
	if _ := make_slot_allocation(b6_jobs[0], b6_slots[0], 0, 1700000008, e_b6_a) {
		assert false
	} else {
		expect_err_code(err, err_solver_failed)
	}

	// Adv N1: max_augmentations counts direct 3-hop pushes (2 kWh over two 1 kW slots needs 2 pushes).
	mut n1_slots := []ForecastSlot{cap: 2}
	unsafe { n1_slots.flags.set(.noslices) }
	defer {
		unsafe { n1_slots.free() }
	}
	n1_slots << ForecastSlot{
		start_sec:             1700000000
		end_sec:               1700003600
		gco2e_per_kwh:         100.0
		available_capacity_kw: 1.0
	}
	n1_slots << ForecastSlot{
		start_sec:             1700003600
		end_sec:               1700007200
		gco2e_per_kwh:         200.0
		available_capacity_kw: 1.0
	}
	mut f_n1 := new_forecast(ForecastConfig{
		region:            make_region()
		accounting_method: .marginal
		source_tag:        'adv-n1'
		issued_at:         make_ts(1700000000, 0)!
		max_age_sec:       900
		timezone:          make_tz()
		slots:             n1_slots
	})!
	defer {
		f_n1.destroy()
	}
	mut n1_jobs := []FlexibleJob{cap: 1}
	unsafe { n1_jobs.flags.set(.noslices) }
	defer {
		unsafe { n1_jobs.free() }
	}
	n1_jobs << FlexibleJob{
		job_id:                 88
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700007200
		duration_sec:           7200
		energy_kwh:             2.0
		power_kw:               1.0
		min_quality_score:      0.5
		baseline_quality_score: 0.9
		max_deferral_sec:       0
	}
	if mut bs_n1 := plan_batch_flow(&ctx, p_c, n1_jobs, &f_n1, as_of, BatchFlowConfig{
		...cfg
		max_augmentations: 1
	})
	{
		bs_n1.destroy()
		assert false
	} else {
		expect_err_code(err, err_solver_failed)
	}

	// Negative control for verify_flow_dual_optimality (including an unused 1e12-cost arc
	// proving scale-invariant zero-tolerance rejection of a -100 improving cycle!).
	// Nodes: 0=SRC, 1=JOB, 2=SUB_CHEAP(cost=100), 3=SUB_EXP(cost=200), 4=SNK.
	mut neg_off := [0, 1, 4, 6, 8, 10]
	unsafe { neg_off.flags.set(.noslices) }
	defer {
		unsafe { neg_off.free() }
	}
	mut neg_end := [1, 4, 6, 8, 10]
	unsafe { neg_end.flags.set(.noslices) }
	defer {
		unsafe { neg_end.free() }
	}
	mut neg_edges := [
		FlowCsrEdge{
			to:  1
			rev: 1
			res: 0.0
		}, // 0: SRC->JOB (saturated)
		FlowCsrEdge{
			to:  0
			rev: 0
			res: 1.0
		}, // 1: JOB->SRC
		FlowCsrEdge{
			to:  2
			rev: 4
			res: 1.0
		}, // 2: JOB->SUB_CHEAP (unused!)
		FlowCsrEdge{
			to:  3
			rev: 6
			res: 0.0
		}, // 3: JOB->SUB_EXP (saturated!)
		FlowCsrEdge{
			to:  1
			rev: 2
			res: 0.0
		}, // 4: SUB_CHEAP->JOB
		FlowCsrEdge{
			to:  4
			rev: 8
			res: 1.0
		}, // 5: SUB_CHEAP->SNK (unused!)
		FlowCsrEdge{
			to:  1
			rev: 3
			res: 1.0
		}, // 6: SUB_EXP->JOB (flow=1)
		FlowCsrEdge{
			to:  4
			rev: 9
			res: 0.0
		}, // 7: SUB_EXP->SNK (saturated)
		FlowCsrEdge{
			to:  2
			rev: 5
			res: 0.0
		}, // 8: SNK->SUB_CHEAP
		FlowCsrEdge{
			to:  3
			rev: 7
			res: 1.0
		}, // 9: SNK->SUB_EXP (flow=1)
	]
	unsafe { neg_edges.flags.set(.noslices) }
	defer {
		unsafe { neg_edges.free() }
	}
	mut neg_specs := [
		FlowSinkSpec{
			sub_node:   2
			slot_index: 0
			cap:        1.0
			cost:       100.0
		},
		FlowSinkSpec{
			sub_node:   3
			slot_index: 1
			cap:        1.0
			cost:       200.0
		},
		FlowSinkSpec{
			sub_node:   3
			slot_index: 1
			cap:        1.0
			cost:       1e12
		},
	]
	unsafe { neg_specs.flags.set(.noslices) }
	defer {
		unsafe { neg_specs.free() }
	}
	mut neg_fwd := [5, 7, -1]
	unsafe { neg_fwd.flags.set(.noslices) }
	defer {
		unsafe { neg_fwd.free() }
	}
	mut neg_q := []int{len: 5, init: 0}
	unsafe { neg_q.flags.set(.noslices) }
	defer {
		unsafe { neg_q.free() }
	}
	if _ := verify_flow_dual_optimality(neg_edges, neg_off, neg_end, neg_specs, neg_fwd,
		2, 5, 4, mut neg_q)
	{
		assert false
	} else {
		expect_err_code(err, err_solver_failed)
	}

	// Adv R1 regression: Dinic rerouting with D = 2^56 where D/2 - 1 == D/2 must NOT commit
	// unbacked sink flow; must fail closed with err_solver_failed!
	d56 := math.pow(2.0, 56.0)
	mut r1_slots := []ForecastSlot{cap: 3}
	unsafe { r1_slots.flags.set(.noslices) }
	defer {
		unsafe { r1_slots.free() }
	}
	r1_slots << ForecastSlot{
		start_sec:             1700000000
		end_sec:               1700003600
		gco2e_per_kwh:         0.0
		price_per_kwh:         0.0
		has_price:             true
		available_capacity_kw: d56
	}
	r1_slots << ForecastSlot{
		start_sec:             1700003600
		end_sec:               1700007200
		gco2e_per_kwh:         1.0
		price_per_kwh:         1.0
		has_price:             true
		available_capacity_kw: d56
	}
	r1_slots << ForecastSlot{
		start_sec:             1700007200
		end_sec:               1700010800
		gco2e_per_kwh:         0.0
		price_per_kwh:         2.0
		has_price:             true
		available_capacity_kw: d56
	}
	mut f_r1 := new_forecast(ForecastConfig{
		region:            make_region()
		accounting_method: .marginal
		source_tag:        'adv-r1'
		issued_at:         make_ts(1700000000, 0)!
		max_age_sec:       900
		timezone:          make_tz()
		slots:             r1_slots
	})!
	defer {
		f_r1.destroy()
	}
	mut r1_jobs := []FlexibleJob{cap: 2}
	unsafe { r1_jobs.flags.set(.noslices) }
	defer {
		unsafe { r1_jobs.free() }
	}
	r1_jobs << FlexibleJob{
		job_id:                 90
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700010800
		duration_sec:           3600
		energy_kwh:             d56
		power_kw:               d56
		min_quality_score:      0.5
		baseline_quality_score: 0.9
		max_deferral_sec:       7200
	}
	r1_jobs << FlexibleJob{
		job_id:                 91
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700003600
		duration_sec:           3600
		energy_kwh:             d56
		power_kw:               d56
		min_quality_score:      0.5
		baseline_quality_score: 0.9
		max_deferral_sec:       0
	}
	mut r1_tr := []TariffTranche{cap: 2}
	unsafe { r1_tr.flags.set(.noslices) }
	defer {
		unsafe { r1_tr.free() }
	}
	r1_tr << TariffTranche{
		slot_index:    1
		capacity_kw:   1.0
		price_per_kwh: 1.0
	}
	r1_tr << TariffTranche{
		slot_index:    1
		capacity_kw:   d56 / 2.0
		price_per_kwh: 3.0
	}
	p_tar_only := new_planner(CostModel{
		carbon_weight:      0.0
		energy_cost_weight: 1.0
		uncertainty_policy: .expected_mean
	}, SchedulePolicy{
		stale_policy:      .fail_closed
		max_slots:         64
		min_savings_ratio: 0.0
		max_lp_iterations: 2000
	})!
	if mut bs_r1 := plan_batch_flow_piecewise(&ctx, p_tar_only, r1_jobs, &f_r1, as_of,
		r1_tr, cfg)
	{
		bs_r1.destroy()
		assert false
	} else {
		expect_err_code(err, err_solver_failed)
	}

	// Adv R2 regressions: (a) linear slot cap D = 2^54 with jobs [5, D-4] (true total D+1)
	// must fail closed without exceeding capacity D (floored sink residual enforces cap <= D
	// and rejects unmet demand as err_infeasible); (b) tranches [D, 1] on cap D must fail!
	mut r2_slots := []ForecastSlot{cap: 1}
	unsafe { r2_slots.flags.set(.noslices) }
	defer {
		unsafe { r2_slots.free() }
	}
	r2_slots << ForecastSlot{
		start_sec:             1700000000
		end_sec:               1700003600
		gco2e_per_kwh:         100.0
		price_per_kwh:         0.10
		has_price:             true
		available_capacity_kw: d_big
	}
	mut f_r2 := new_forecast(ForecastConfig{
		region:            make_region()
		accounting_method: .marginal
		source_tag:        'adv-r2'
		issued_at:         make_ts(1700000000, 0)!
		max_age_sec:       900
		timezone:          make_tz()
		slots:             r2_slots
	})!
	defer {
		f_r2.destroy()
	}
	mut r2_jobs := []FlexibleJob{cap: 2}
	unsafe { r2_jobs.flags.set(.noslices) }
	defer {
		unsafe { r2_jobs.free() }
	}
	r2_jobs << FlexibleJob{
		job_id:                 92
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700003600
		duration_sec:           3600
		energy_kwh:             5.0
		power_kw:               5.0
		min_quality_score:      0.5
		baseline_quality_score: 0.9
		max_deferral_sec:       0
	}
	r2_jobs << FlexibleJob{
		job_id:                 93
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700003600
		duration_sec:           3600
		energy_kwh:             d_big - 4.0
		power_kw:               d_big - 4.0
		min_quality_score:      0.5
		baseline_quality_score: 0.9
		max_deferral_sec:       0
	}
	if mut bs_r2a := plan_batch_flow(&ctx, p_c, r2_jobs, &f_r2, as_of, cfg) {
		bs_r2a.destroy()
		assert false
	} else {
		expect_err_code(err, err_infeasible)
	}
	mut r2_tr := []TariffTranche{cap: 2}
	unsafe { r2_tr.flags.set(.noslices) }
	defer {
		unsafe { r2_tr.free() }
	}
	r2_tr << TariffTranche{
		slot_index:    0
		capacity_kw:   d_big
		price_per_kwh: 0.10
	}
	r2_tr << TariffTranche{
		slot_index:    0
		capacity_kw:   1.0
		price_per_kwh: 0.20
	}
	if mut bs_r2b := plan_batch_flow_piecewise(&ctx, p_tar_only, r2_jobs, &f_r2, as_of,
		r2_tr, cfg)
	{
		bs_r2b.destroy()
		assert false
	} else {
		expect_err_code(err, err_invalid_input)
	}

	// Adv R2-residual regression: D = 2^110, L = 2^56, slot cap = D + 4L,
	// four tranches [D, L, 1, 3L] (exact 1 kWh excess beyond 106-bit double-double) MUST fail!
	d110 := math.pow(2.0, 110.0)
	l56 := math.pow(2.0, 56.0)
	mut r2c_slots := []ForecastSlot{cap: 1}
	unsafe { r2c_slots.flags.set(.noslices) }
	defer {
		unsafe { r2c_slots.free() }
	}
	r2c_slots << ForecastSlot{
		start_sec:             1700000000
		end_sec:               1700003600
		gco2e_per_kwh:         10.0
		price_per_kwh:         0.10
		has_price:             true
		available_capacity_kw: d110 + 4.0 * l56
	}
	mut f_r2c := new_forecast(ForecastConfig{
		region:            make_region()
		accounting_method: .marginal
		source_tag:        'adv-r2c'
		issued_at:         make_ts(1700000000, 0)!
		max_age_sec:       900
		timezone:          make_tz()
		slots:             r2c_slots
	})!
	defer {
		f_r2c.destroy()
	}
	mut r2c_tr := []TariffTranche{cap: 4}
	unsafe { r2c_tr.flags.set(.noslices) }
	defer {
		unsafe { r2c_tr.free() }
	}
	r2c_tr << TariffTranche{
		slot_index:    0
		capacity_kw:   d110
		price_per_kwh: 0.10
	}
	r2c_tr << TariffTranche{
		slot_index:    0
		capacity_kw:   l56
		price_per_kwh: 0.20
	}
	r2c_tr << TariffTranche{
		slot_index:    0
		capacity_kw:   1.0
		price_per_kwh: 0.30
	}
	r2c_tr << TariffTranche{
		slot_index:    0
		capacity_kw:   3.0 * l56
		price_per_kwh: 0.40
	}
	mut r2c_jobs := []FlexibleJob{cap: 4}
	unsafe { r2c_jobs.flags.set(.noslices) }
	defer {
		unsafe { r2c_jobs.free() }
	}
	r2c_demands := [d110, l56, 1.0, 3.0 * l56]!
	for idx := 0; idx < 4; idx++ {
		r2c_jobs << FlexibleJob{
			job_id:                 u64(94 + idx)
			flexibility:            .interruptible_slots
			earliest_start_sec:     1700000000
			deadline_sec:           1700003600
			duration_sec:           3600
			energy_kwh:             r2c_demands[idx]
			power_kw:               r2c_demands[idx]
			min_quality_score:      0.5
			baseline_quality_score: 0.9
			max_deferral_sec:       0
		}
	}
	if mut bs_r2c := plan_batch_flow_piecewise(&ctx, p_tar_only, r2c_jobs, &f_r2c, as_of,
		r2c_tr, cfg)
	{
		bs_r2c.destroy()
		assert false
	} else {
		expect_err_code(err, err_invalid_input)
	}

	// Adv R2-positive regression: D = 2^54, physical cap = D + 4, tranches [D, 1],
	// matching jobs [D, 1] MUST succeed without spurious capacity false rejection!
	mut r2d_slots := []ForecastSlot{cap: 1}
	unsafe { r2d_slots.flags.set(.noslices) }
	defer {
		unsafe { r2d_slots.free() }
	}
	r2d_slots << ForecastSlot{
		start_sec:             1700000000
		end_sec:               1700003600
		gco2e_per_kwh:         0.0
		price_per_kwh:         0.10
		has_price:             true
		available_capacity_kw: d_big + 4.0
	}
	mut f_r2d := new_forecast(ForecastConfig{
		region:            make_region()
		accounting_method: .marginal
		source_tag:        'adv-r2d'
		issued_at:         make_ts(1700000000, 0)!
		max_age_sec:       900
		timezone:          make_tz()
		slots:             r2d_slots
	})!
	defer {
		f_r2d.destroy()
	}
	mut r2d_jobs := []FlexibleJob{cap: 2}
	unsafe { r2d_jobs.flags.set(.noslices) }
	defer {
		unsafe { r2d_jobs.free() }
	}
	r2d_jobs << FlexibleJob{
		job_id:                 98
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700003600
		duration_sec:           3600
		energy_kwh:             d_big
		power_kw:               d_big
		min_quality_score:      0.5
		baseline_quality_score: 0.9
		max_deferral_sec:       0
	}
	r2d_jobs << FlexibleJob{
		job_id:                 99
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700003600
		duration_sec:           3600
		energy_kwh:             1.0
		power_kw:               1.0
		min_quality_score:      0.5
		baseline_quality_score: 0.9
		max_deferral_sec:       0
	}
	mut r2d_tr := []TariffTranche{cap: 2}
	unsafe { r2d_tr.flags.set(.noslices) }
	defer {
		unsafe { r2d_tr.free() }
	}
	r2d_tr << TariffTranche{
		slot_index:    0
		capacity_kw:   d_big
		price_per_kwh: 0.10
	}
	r2d_tr << TariffTranche{
		slot_index:    0
		capacity_kw:   1.0
		price_per_kwh: 0.20
	}
	mut bs_r2d := plan_batch_flow_piecewise(&ctx, p_tar_only, r2d_jobs, &f_r2d, as_of,
		r2d_tr, cfg)!
	defer {
		bs_r2d.destroy()
	}
	assert bs_r2d.max_conservation_residual_kwh == 0.0
	assert bs_r2d.allocation_count() == 2
}

fn test_scale_invariant_job_bounds_lp_micro_alloc_and_flow_infeasibility() ! {
	// 1. FlexibleJob.validate() must reject energy_kwh exceeding power_kw * duration_h at both small and large scales.
	bad_job := FlexibleJob{
		job_id:                 1
		flexibility:            .deferrable_window
		earliest_start_sec:     1700000000
		deadline_sec:           1700003600
		duration_sec:           3600
		energy_kwh:             1e-9
		power_kw:               1e-12
		min_quality_score:      0.9
		baseline_quality_score: 0.95
		max_deferral_sec:       0
	}
	if _ := bad_job.validate() {
		assert false
	} else {
		expect_err_code(err, err_invalid_input)
	}
	bad_job_large := FlexibleJob{
		job_id:                 2
		flexibility:            .deferrable_window
		earliest_start_sec:     1700000000
		deadline_sec:           1700003600
		duration_sec:           3600
		energy_kwh:             1e10 + 5.0
		power_kw:               1e10
		min_quality_score:      0.9
		baseline_quality_score: 0.95
		max_deferral_sec:       0
	}
	if _ := bad_job_large.validate() {
		assert false
	} else {
		expect_err_code(err, err_invalid_input)
	}

	ctx := bctx.background()
	as_of := make_ts(1700000000, 0)!
	p := new_planner(CostModel{
		carbon_weight:             1.0
		energy_cost_weight:        0.0
		deferral_penalty_per_hour: 0.0
		quality_penalty_weight:    0.0
		uncertainty_policy:        .expected_mean
	}, SchedulePolicy{
		stale_policy:      .fail_closed
		max_slots:         16
		min_savings_ratio: 0.0
		max_lp_iterations: 256
	})!

	mut slots := []ForecastSlot{cap: 1}
	unsafe { slots.flags.set(.noslices) }
	defer {
		unsafe { slots.free() }
	}
	slots << ForecastSlot{
		start_sec:             1700000000
		end_sec:               1700003600
		gco2e_per_kwh:         100.0
		uncertainty_rel:       0.0
		price_per_kwh:         0.10
		has_price:             true
		available_capacity_kw: 1e-4
	}
	mut fc := new_forecast(ForecastConfig{
		region:            make_region()
		accounting_method: .location_based
		source_tag:        'scale-reg'
		issued_at:         as_of
		max_age_sec:       900
		timezone:          make_tz()
		slots:             slots
	})!
	defer {
		fc.destroy()
	}

	// 2. plan_batch_flow and plan_batch_flow_piecewise must reject infeasible job (demand 5e-4 > cap 1e-4)
	// even when shortfall <= conservation_tol_kwh (1e-3).
	mut infeas_jobs := []FlexibleJob{cap: 1}
	unsafe { infeas_jobs.flags.set(.noslices) }
	defer {
		unsafe { infeas_jobs.free() }
	}
	infeas_jobs << FlexibleJob{
		job_id:                 10
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700003600
		duration_sec:           3600
		energy_kwh:             5e-4
		power_kw:               5e-4
		min_quality_score:      0.9
		baseline_quality_score: 0.95
		max_deferral_sec:       0
	}
	flow_cfg_1e3 := BatchFlowConfig{
		max_jobs:             16
		max_subintervals:     64
		max_edges:            128
		max_augmentations:    1000
		conservation_tol_kwh: 1e-3
		optimality_check:     .primal_and_dual
	}
	if mut bs := plan_batch_flow(&ctx, p, infeas_jobs, &fc, as_of, flow_cfg_1e3) {
		bs.destroy()
		assert false
	} else {
		expect_err_code(err, err_infeasible)
	}
	mut infeas_tr := []TariffTranche{cap: 1}
	unsafe { infeas_tr.flags.set(.noslices) }
	defer {
		unsafe { infeas_tr.free() }
	}
	infeas_tr << TariffTranche{
		slot_index:    0
		capacity_kw:   1e-4
		price_per_kwh: 0.10
	}
	if mut bs_pw := plan_batch_flow_piecewise(&ctx, p, infeas_jobs, &fc, as_of, infeas_tr,
		flow_cfg_1e3)
	{
		bs_pw.destroy()
		assert false
	} else {
		expect_err_code(err, err_infeasible)
	}

	// 3. plan_batch_lp must reject physically infeasible micro-job (demand 5e-13 > slot cap 1e-13).
	mut micro_slots := []ForecastSlot{cap: 1}
	unsafe { micro_slots.flags.set(.noslices) }
	defer {
		unsafe { micro_slots.free() }
	}
	micro_slots << ForecastSlot{
		start_sec:             1700000000
		end_sec:               1700003600
		gco2e_per_kwh:         100.0
		uncertainty_rel:       0.0
		price_per_kwh:         0.10
		has_price:             true
		available_capacity_kw: 1e-13
	}
	mut fc_micro := new_forecast(ForecastConfig{
		region:            make_region()
		accounting_method: .location_based
		source_tag:        'micro-cap'
		issued_at:         as_of
		max_age_sec:       900
		timezone:          make_tz()
		slots:             micro_slots
	})!
	defer {
		fc_micro.destroy()
	}
	mut tiny_jobs := []FlexibleJob{cap: 1}
	unsafe { tiny_jobs.flags.set(.noslices) }
	defer {
		unsafe { tiny_jobs.free() }
	}
	tiny_jobs << FlexibleJob{
		job_id:                 11
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700003600
		duration_sec:           3600
		energy_kwh:             5e-13
		power_kw:               5e-13
		min_quality_score:      0.9
		baseline_quality_score: 0.95
		max_deferral_sec:       0
	}
	if mut lp_bad := plan_batch_lp(&ctx, p, tiny_jobs, &fc_micro, as_of) {
		lp_bad.destroy()
		assert false
	} else {
		expect_err_code(err, err_infeasible)
	}

	// 4. plan_batch_lp must not drop valid tiny allocations <= 1e-12 kWh or erase material dust costs.
	mut lp_bs := plan_batch_lp(&ctx, p, tiny_jobs, &fc, as_of)!
	defer {
		lp_bs.destroy()
	}
	assert lp_bs.allocation_count() == 1
	al := lp_bs.allocation_at(0) or {
		assert false
		return
	}
	assert math.abs(al.energy_kwh - 5e-13) <= 1e-22
	assert math.abs(lp_bs.total_carbon_gco2e - 5e-11) <= 1e-20
	assert math.abs(lp_bs.total_cost - 5e-11) <= 1e-20

	u41 := math.pow(2.0, -41.0)
	c41 := math.pow(2.0, 41.0)
	mut dust_slots := []ForecastSlot{cap: 2}
	unsafe { dust_slots.flags.set(.noslices) }
	defer {
		unsafe { dust_slots.free() }
	}
	dust_slots << ForecastSlot{
		start_sec:             1700000000
		end_sec:               1700003600
		gco2e_per_kwh:         0.0
		price_per_kwh:         0.0
		has_price:             true
		available_capacity_kw: 1.0 - u41
	}
	dust_slots << ForecastSlot{
		start_sec:             1700003600
		end_sec:               1700007200
		gco2e_per_kwh:         c41
		price_per_kwh:         0.0
		has_price:             true
		available_capacity_kw: u41
	}
	mut fc_dust := new_forecast(ForecastConfig{
		region:            make_region()
		accounting_method: .location_based
		source_tag:        'dust-cost'
		issued_at:         as_of
		max_age_sec:       900
		timezone:          make_tz()
		slots:             dust_slots
	})!
	defer {
		fc_dust.destroy()
	}
	mut dust_jobs := []FlexibleJob{cap: 1}
	unsafe { dust_jobs.flags.set(.noslices) }
	defer {
		unsafe { dust_jobs.free() }
	}
	dust_jobs << FlexibleJob{
		job_id:                 12
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700007200
		duration_sec:           3600
		energy_kwh:             1.0
		power_kw:               1.0
		min_quality_score:      0.9
		baseline_quality_score: 0.95
		max_deferral_sec:       3600
	}
	mut lp_dust := plan_batch_lp(&ctx, p, dust_jobs, &fc_dust, as_of)!
	defer {
		lp_dust.destroy()
	}
	assert lp_dust.allocation_count() == 2
	assert math.abs(lp_dust.total_cost - 1.0) <= 1e-9
	assert math.abs(lp_dust.total_carbon_gco2e - 1.0) <= 1e-9

	// 5. plan_batch_flow must solve mixed-scale (1e9 + 1e-12 kWh) and micro-job/large-slot (1e-17 in 1 kW, 5e-13 in 1e5 kW) cleanly.
	flow_cfg_std := BatchFlowConfig{
		max_jobs:             16
		max_subintervals:     64
		max_edges:            128
		max_augmentations:    1000
		conservation_tol_kwh: 1e-6
		optimality_check:     .primal_and_dual
	}
	mut big_slots := []ForecastSlot{cap: 2}
	unsafe { big_slots.flags.set(.noslices) }
	defer {
		unsafe { big_slots.free() }
	}
	big_slots << ForecastSlot{
		start_sec:             1700000000
		end_sec:               1700003600
		gco2e_per_kwh:         10.0
		price_per_kwh:         0.10
		has_price:             true
		available_capacity_kw: 1e9 + 1.0
	}
	big_slots << ForecastSlot{
		start_sec:             1700003600
		end_sec:               1700007200
		gco2e_per_kwh:         20.0
		price_per_kwh:         0.20
		has_price:             true
		available_capacity_kw: 1e5
	}
	mut fc_big := new_forecast(ForecastConfig{
		region:            make_region()
		accounting_method: .location_based
		source_tag:        'mixed-scale'
		issued_at:         as_of
		max_age_sec:       900
		timezone:          make_tz()
		slots:             big_slots
	})!
	defer {
		fc_big.destroy()
	}
	mut mixed_jobs := []FlexibleJob{cap: 3}
	unsafe { mixed_jobs.flags.set(.noslices) }
	defer {
		unsafe { mixed_jobs.free() }
	}
	mixed_jobs << FlexibleJob{
		job_id:                 20
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700007200
		duration_sec:           3600
		energy_kwh:             1e9
		power_kw:               1e9
		min_quality_score:      0.9
		baseline_quality_score: 0.95
		max_deferral_sec:       3600
	}
	mixed_jobs << FlexibleJob{
		job_id:                 21
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700007200
		duration_sec:           3600
		energy_kwh:             1e-12
		power_kw:               1e-12
		min_quality_score:      0.9
		baseline_quality_score: 0.95
		max_deferral_sec:       3600
	}
	mixed_jobs << FlexibleJob{
		job_id:                 22
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700003600
		deadline_sec:           1700007200
		duration_sec:           3600
		energy_kwh:             5e-13
		power_kw:               5e-13
		min_quality_score:      0.9
		baseline_quality_score: 0.95
		max_deferral_sec:       0
	}
	mut bs_mixed := plan_batch_flow(&ctx, p, mixed_jobs, &fc_big, as_of, flow_cfg_std)!
	defer {
		bs_mixed.destroy()
	}
	assert bs_mixed.allocation_count() == 3
	assert bs_mixed.max_conservation_residual_kwh == 0.0

	mut tiny_1e17_slots := []ForecastSlot{cap: 1}
	unsafe { tiny_1e17_slots.flags.set(.noslices) }
	defer {
		unsafe { tiny_1e17_slots.free() }
	}
	tiny_1e17_slots << ForecastSlot{
		start_sec:             1700000000
		end_sec:               1700003600
		gco2e_per_kwh:         10.0
		price_per_kwh:         0.10
		has_price:             true
		available_capacity_kw: 1.0
	}
	mut fc_1kw := new_forecast(ForecastConfig{
		region:            make_region()
		accounting_method: .location_based
		source_tag:        'tiny-1e17'
		issued_at:         as_of
		max_age_sec:       900
		timezone:          make_tz()
		slots:             tiny_1e17_slots
	})!
	defer {
		fc_1kw.destroy()
	}
	mut j_1e17 := []FlexibleJob{cap: 1}
	unsafe { j_1e17.flags.set(.noslices) }
	defer {
		unsafe { j_1e17.free() }
	}
	j_1e17 << FlexibleJob{
		job_id:                 23
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700003600
		duration_sec:           3600
		energy_kwh:             1e-17
		power_kw:               1e-17
		min_quality_score:      0.9
		baseline_quality_score: 0.95
		max_deferral_sec:       0
	}
	mut bs_1e17 := plan_batch_flow(&ctx, p, j_1e17, &fc_1kw, as_of, flow_cfg_std)!
	defer {
		bs_1e17.destroy()
	}
	assert bs_1e17.allocation_count() == 1
	assert bs_1e17.max_conservation_residual_kwh == 0.0

	// 6. Compensated sink usage + pre-solve exact demand check:
	// (a) D=2^30, u=2^-24, cap=D, jobs=[5u, D-4u] (total D+u > D) rejected as err_infeasible even at tol=1e-3.
	d30 := math.pow(2.0, 30.0)
	u24 := math.pow(2.0, -24.0)
	mut d30_slots := []ForecastSlot{cap: 1}
	unsafe { d30_slots.flags.set(.noslices) }
	defer {
		unsafe { d30_slots.free() }
	}
	d30_slots << ForecastSlot{
		start_sec:             1700000000
		end_sec:               1700003600
		gco2e_per_kwh:         10.0
		price_per_kwh:         0.10
		has_price:             true
		available_capacity_kw: d30
	}
	mut fc_d30 := new_forecast(ForecastConfig{
		region:            make_region()
		accounting_method: .location_based
		source_tag:        'd30-cap'
		issued_at:         as_of
		max_age_sec:       900
		timezone:          make_tz()
		slots:             d30_slots
	})!
	defer {
		fc_d30.destroy()
	}
	mut d30_jobs := []FlexibleJob{cap: 2}
	unsafe { d30_jobs.flags.set(.noslices) }
	defer {
		unsafe { d30_jobs.free() }
	}
	d30_jobs << FlexibleJob{
		job_id:                 30
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700003600
		duration_sec:           3600
		energy_kwh:             5.0 * u24
		power_kw:               5.0 * u24
		min_quality_score:      0.9
		baseline_quality_score: 0.95
		max_deferral_sec:       0
	}
	d30_jobs << FlexibleJob{
		job_id:                 31
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700003600
		duration_sec:           3600
		energy_kwh:             d30 - 4.0 * u24
		power_kw:               d30
		min_quality_score:      0.9
		baseline_quality_score: 0.95
		max_deferral_sec:       0
	}
	if mut bs_d30 := plan_batch_flow(&ctx, p, d30_jobs, &fc_d30, as_of, flow_cfg_1e3) {
		bs_d30.destroy()
		assert false
	} else {
		expect_err_code(err, err_infeasible)
	}

	// (b) D=2^54, cap=D, exact feasible jobs [1, 1, D-2] and [D-2, 1, 1] must succeed with 0 residual
	// (no compounding downward rounding loss on sink remainder).
	d54 := math.pow(2.0, 54.0)
	mut d54_slots := []ForecastSlot{cap: 1}
	unsafe { d54_slots.flags.set(.noslices) }
	defer {
		unsafe { d54_slots.free() }
	}
	d54_slots << ForecastSlot{
		start_sec:             1700000000
		end_sec:               1700003600
		gco2e_per_kwh:         10.0
		price_per_kwh:         0.10
		has_price:             true
		available_capacity_kw: d54
	}
	mut fc_d54 := new_forecast(ForecastConfig{
		region:            make_region()
		accounting_method: .location_based
		source_tag:        'd54-exact'
		issued_at:         as_of
		max_age_sec:       900
		timezone:          make_tz()
		slots:             d54_slots
	})!
	defer {
		fc_d54.destroy()
	}
	mut d54_exact_a := []FlexibleJob{cap: 3}
	unsafe { d54_exact_a.flags.set(.noslices) }
	defer {
		unsafe { d54_exact_a.free() }
	}
	d54_exact_a << FlexibleJob{
		job_id:                 40
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700003600
		duration_sec:           3600
		energy_kwh:             1.0
		power_kw:               1.0
		min_quality_score:      0.9
		baseline_quality_score: 0.95
		max_deferral_sec:       0
	}
	d54_exact_a << FlexibleJob{
		job_id:                 41
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700003600
		duration_sec:           3600
		energy_kwh:             1.0
		power_kw:               1.0
		min_quality_score:      0.9
		baseline_quality_score: 0.95
		max_deferral_sec:       0
	}
	d54_exact_a << FlexibleJob{
		job_id:                 42
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700003600
		duration_sec:           3600
		energy_kwh:             d54 - 2.0
		power_kw:               d54
		min_quality_score:      0.9
		baseline_quality_score: 0.95
		max_deferral_sec:       0
	}
	mut bs_d54_a := plan_batch_flow(&ctx, p, d54_exact_a, &fc_d54, as_of, flow_cfg_std)!
	defer {
		bs_d54_a.destroy()
	}
	assert bs_d54_a.allocation_count() == 3
	assert bs_d54_a.max_conservation_residual_kwh == 0.0

	mut d54_exact_b := []FlexibleJob{cap: 3}
	unsafe { d54_exact_b.flags.set(.noslices) }
	defer {
		unsafe { d54_exact_b.free() }
	}
	d54_exact_b << d54_exact_a[2]
	d54_exact_b << d54_exact_a[0]
	d54_exact_b << d54_exact_a[1]
	mut bs_d54_b := plan_batch_flow(&ctx, p, d54_exact_b, &fc_d54, as_of, flow_cfg_std)!
	defer {
		bs_d54_b.destroy()
	}
	assert bs_d54_b.allocation_count() == 3
	assert bs_d54_b.max_conservation_residual_kwh == 0.0

	// (c) LP parity on D=2^54 overload: jobs [5, D-4] (true total D+1 > D) rejected as err_infeasible.
	mut d54_over := []FlexibleJob{cap: 2}
	unsafe { d54_over.flags.set(.noslices) }
	defer {
		unsafe { d54_over.free() }
	}
	d54_over << FlexibleJob{
		job_id:                 43
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700003600
		duration_sec:           3600
		energy_kwh:             5.0
		power_kw:               5.0
		min_quality_score:      0.9
		baseline_quality_score: 0.95
		max_deferral_sec:       0
	}
	d54_over << FlexibleJob{
		job_id:                 44
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700003600
		duration_sec:           3600
		energy_kwh:             d54 - 4.0
		power_kw:               d54
		min_quality_score:      0.9
		baseline_quality_score: 0.95
		max_deferral_sec:       0
	}
	if mut lp_over := plan_batch_lp(&ctx, p, d54_over, &fc_d54, as_of) {
		lp_over.destroy()
		assert false
	} else {
		expect_err_code(err, err_infeasible)
	}

	// (d) Two 1e308 kW slots serving a 1 kWh job must not overflow aggregate capacity into err_infeasible.
	mut huge_slots := []ForecastSlot{cap: 2}
	unsafe { huge_slots.flags.set(.noslices) }
	defer {
		unsafe { huge_slots.free() }
	}
	huge_slots << ForecastSlot{
		start_sec:             1700000000
		end_sec:               1700003600
		gco2e_per_kwh:         10.0
		price_per_kwh:         0.10
		has_price:             true
		available_capacity_kw: 1e308
	}
	huge_slots << ForecastSlot{
		start_sec:             1700003600
		end_sec:               1700007200
		gco2e_per_kwh:         20.0
		price_per_kwh:         0.20
		has_price:             true
		available_capacity_kw: 1e308
	}
	mut fc_huge2 := new_forecast(ForecastConfig{
		region:            make_region()
		accounting_method: .location_based
		source_tag:        'huge-2slot'
		issued_at:         as_of
		max_age_sec:       900
		timezone:          make_tz()
		slots:             huge_slots
	})!
	defer {
		fc_huge2.destroy()
	}
	mut one_job := []FlexibleJob{cap: 1}
	unsafe { one_job.flags.set(.noslices) }
	defer {
		unsafe { one_job.free() }
	}
	one_job << FlexibleJob{
		job_id:                 45
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700007200
		duration_sec:           3600
		energy_kwh:             1.0
		power_kw:               1.0
		min_quality_score:      0.9
		baseline_quality_score: 0.95
		max_deferral_sec:       3600
	}
	mut lp_huge2 := plan_batch_lp(&ctx, p, one_job, &fc_huge2, as_of)!
	defer {
		lp_huge2.destroy()
	}
	assert lp_huge2.allocation_count() == 1
	assert math.abs(lp_huge2.total_cost - 10.0) <= 1e-9

	mut fl_huge2 := plan_batch_flow(&ctx, p, one_job, &fc_huge2, as_of, flow_cfg_std)!
	defer {
		fl_huge2.destroy()
	}
	assert fl_huge2.allocation_count() == 1
	assert math.abs(fl_huge2.total_cost - 10.0) <= 1e-9

	// (e) Exact dyadic durations (1800s and 7200s) have zero capacity rounding error:
	// D=2^54 overload [5, D-4] into 2D kW x 1800s or (D/2) kW x 7200s must fail with err_infeasible.
	mut slots_1800 := []ForecastSlot{cap: 1}
	unsafe { slots_1800.flags.set(.noslices) }
	defer {
		unsafe { slots_1800.free() }
	}
	slots_1800 << ForecastSlot{
		start_sec:             1700000000
		end_sec:               1700001800
		gco2e_per_kwh:         10.0
		available_capacity_kw: 2.0 * d54
	}
	mut fc_1800 := new_forecast(ForecastConfig{
		region:            make_region()
		accounting_method: .location_based
		source_tag:        'd54-1800s'
		issued_at:         as_of
		max_age_sec:       900
		timezone:          make_tz()
		slots:             slots_1800
	})!
	defer {
		fc_1800.destroy()
	}
	mut jobs_1800 := []FlexibleJob{cap: 2}
	unsafe { jobs_1800.flags.set(.noslices) }
	defer {
		unsafe { jobs_1800.free() }
	}
	jobs_1800 << FlexibleJob{
		job_id:                 46
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700001800
		duration_sec:           1800
		energy_kwh:             5.0
		power_kw:               10.0
		min_quality_score:      0.9
		baseline_quality_score: 0.95
		max_deferral_sec:       0
	}
	jobs_1800 << FlexibleJob{
		job_id:                 47
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700001800
		duration_sec:           1800
		energy_kwh:             d54 - 4.0
		power_kw:               2.0 * d54
		min_quality_score:      0.9
		baseline_quality_score: 0.95
		max_deferral_sec:       0
	}
	if mut lp_1800 := plan_batch_lp(&ctx, p, jobs_1800, &fc_1800, as_of) {
		lp_1800.destroy()
		assert false
	} else {
		expect_err_code(err, err_infeasible)
	}
	if mut fl_1800 := plan_batch_flow(&ctx, p, jobs_1800, &fc_1800, as_of, flow_cfg_std) {
		fl_1800.destroy()
		assert false
	} else {
		expect_err_code(err, err_infeasible)
	}

	mut slots_7200 := []ForecastSlot{cap: 1}
	unsafe { slots_7200.flags.set(.noslices) }
	defer {
		unsafe { slots_7200.free() }
	}
	slots_7200 << ForecastSlot{
		start_sec:             1700000000
		end_sec:               1700007200
		gco2e_per_kwh:         10.0
		available_capacity_kw: 0.5 * d54
	}
	mut fc_7200 := new_forecast(ForecastConfig{
		region:            make_region()
		accounting_method: .location_based
		source_tag:        'd54-7200s'
		issued_at:         as_of
		max_age_sec:       900
		timezone:          make_tz()
		slots:             slots_7200
	})!
	defer {
		fc_7200.destroy()
	}
	mut jobs_7200 := []FlexibleJob{cap: 2}
	unsafe { jobs_7200.flags.set(.noslices) }
	defer {
		unsafe { jobs_7200.free() }
	}
	jobs_7200 << FlexibleJob{
		job_id:                 48
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700007200
		duration_sec:           7200
		energy_kwh:             5.0
		power_kw:               2.5
		min_quality_score:      0.9
		baseline_quality_score: 0.95
		max_deferral_sec:       0
	}
	jobs_7200 << FlexibleJob{
		job_id:                 49
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700007200
		duration_sec:           7200
		energy_kwh:             d54 - 4.0
		power_kw:               0.5 * d54
		min_quality_score:      0.9
		baseline_quality_score: 0.95
		max_deferral_sec:       0
	}
	if mut lp_7200 := plan_batch_lp(&ctx, p, jobs_7200, &fc_7200, as_of) {
		lp_7200.destroy()
		assert false
	} else {
		expect_err_code(err, err_infeasible)
	}
	if mut fl_7200 := plan_batch_flow(&ctx, p, jobs_7200, &fc_7200, as_of, flow_cfg_std) {
		fl_7200.destroy()
		assert false
	} else {
		expect_err_code(err, err_infeasible)
	}

	// (f) Unused expensive slot cannot mask overloaded cheap slot in LP (D=2^30, u=2^-24):
	// slot0 cap D @ 0, slot1 cap 4u @ 1/u, jobA=5u (slot0 only), jobB=D-4u (slot0..1).
	mut slots_conceal := []ForecastSlot{cap: 2}
	unsafe { slots_conceal.flags.set(.noslices) }
	defer {
		unsafe { slots_conceal.free() }
	}
	slots_conceal << ForecastSlot{
		start_sec:             1700000000
		end_sec:               1700003600
		gco2e_per_kwh:         0.0
		available_capacity_kw: d30
	}
	slots_conceal << ForecastSlot{
		start_sec:             1700003600
		end_sec:               1700007200
		gco2e_per_kwh:         1.0 / u24
		available_capacity_kw: 4.0 * u24
	}
	mut fc_conceal := new_forecast(ForecastConfig{
		region:            make_region()
		accounting_method: .location_based
		source_tag:        'conceal-cap'
		issued_at:         as_of
		max_age_sec:       900
		timezone:          make_tz()
		slots:             slots_conceal
	})!
	defer {
		fc_conceal.destroy()
	}
	mut jobs_conceal := []FlexibleJob{cap: 2}
	unsafe { jobs_conceal.flags.set(.noslices) }
	defer {
		unsafe { jobs_conceal.free() }
	}
	jobs_conceal << FlexibleJob{
		job_id:                 50
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700003600
		duration_sec:           3600
		energy_kwh:             5.0 * u24
		power_kw:               5.0 * u24
		min_quality_score:      0.9
		baseline_quality_score: 0.95
		max_deferral_sec:       0
	}
	jobs_conceal << FlexibleJob{
		job_id:                 51
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700007200
		duration_sec:           3600
		energy_kwh:             d30 - 4.0 * u24
		power_kw:               d30 - 4.0 * u24
		min_quality_score:      0.9
		baseline_quality_score: 0.95
		max_deferral_sec:       3600
	}
	if mut lp_c := plan_batch_lp(&ctx, p, jobs_conceal, &fc_conceal, as_of) {
		// If simplex reaches true optimum, cost must be >= 1.0 (never 0.0 from overloaded slot 0).
		assert lp_c.total_cost >= 1.0 - 1e-6
		lp_c.destroy()
	} else {
		expect_err_code(err, err_solver_failed)
	}

	// (g) Rated-power multi-slot job (power_kw=0.1, duration=10800, energy_kwh=0.1*3.0) across 3 x 100 kW slots
	// must succeed in both LP and Flow.
	mut slots_rated := []ForecastSlot{cap: 3}
	unsafe { slots_rated.flags.set(.noslices) }
	defer {
		unsafe { slots_rated.free() }
	}
	for s := 0; s < 3; s++ {
		slots_rated << ForecastSlot{
			start_sec:             1700000000 + i64(s) * 3600
			end_sec:               1700000000 + i64(s + 1) * 3600
			gco2e_per_kwh:         10.0 + f64(s) * 10.0
			available_capacity_kw: 100.0
		}
	}
	mut fc_rated := new_forecast(ForecastConfig{
		region:            make_region()
		accounting_method: .location_based
		source_tag:        'rated-3h'
		issued_at:         as_of
		max_age_sec:       900
		timezone:          make_tz()
		slots:             slots_rated
	})!
	defer {
		fc_rated.destroy()
	}
	mut jobs_rated := []FlexibleJob{cap: 1}
	unsafe { jobs_rated.flags.set(.noslices) }
	defer {
		unsafe { jobs_rated.free() }
	}
	jobs_rated << FlexibleJob{
		job_id:                 52
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700010800
		duration_sec:           10800
		energy_kwh:             0.1 * 3.0
		power_kw:               0.1
		min_quality_score:      0.9
		baseline_quality_score: 0.95
		max_deferral_sec:       0
	}
	mut lp_rated := plan_batch_lp(&ctx, p, jobs_rated, &fc_rated, as_of)!
	defer {
		lp_rated.destroy()
	}
	assert lp_rated.allocation_count() == 3
	mut fl_rated := plan_batch_flow(&ctx, p, jobs_rated, &fc_rated, as_of, flow_cfg_std)!
	defer {
		fl_rated.destroy()
	}
	assert fl_rated.allocation_count() == 3

	// (h) Exact binary64 aggregate capacity semantics: f64(0.1) + f64(0.2) > f64(0.3) by 2.78e-17,
	// so both LP and Flow fail closed with err_infeasible on an exact 3600s slot of 0.3 kW.
	mut slots_03 := []ForecastSlot{cap: 1}
	unsafe { slots_03.flags.set(.noslices) }
	defer {
		unsafe { slots_03.free() }
	}
	slots_03 << ForecastSlot{
		start_sec:             1700000000
		end_sec:               1700003600
		gco2e_per_kwh:         10.0
		available_capacity_kw: 0.3
	}
	mut fc_03 := new_forecast(ForecastConfig{
		region:            make_region()
		accounting_method: .location_based
		source_tag:        'bin64-03'
		issued_at:         as_of
		max_age_sec:       900
		timezone:          make_tz()
		slots:             slots_03
	})!
	defer {
		fc_03.destroy()
	}
	mut jobs_0102 := []FlexibleJob{cap: 2}
	unsafe { jobs_0102.flags.set(.noslices) }
	defer {
		unsafe { jobs_0102.free() }
	}
	jobs_0102 << FlexibleJob{
		job_id:                 53
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700003600
		duration_sec:           3600
		energy_kwh:             0.1
		power_kw:               0.1
		min_quality_score:      0.9
		baseline_quality_score: 0.95
		max_deferral_sec:       0
	}
	jobs_0102 << FlexibleJob{
		job_id:                 54
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700003600
		duration_sec:           3600
		energy_kwh:             0.2
		power_kw:               0.2
		min_quality_score:      0.9
		baseline_quality_score: 0.95
		max_deferral_sec:       0
	}
	if mut lp_03 := plan_batch_lp(&ctx, p, jobs_0102, &fc_03, as_of) {
		lp_03.destroy()
		assert false
	} else {
		expect_err_code(err, err_infeasible)
	}
	if mut fl_03 := plan_batch_flow(&ctx, p, jobs_0102, &fc_03, as_of, flow_cfg_std) {
		fl_03.destroy()
		assert false
	} else {
		expect_err_code(err, err_infeasible)
	}

	// (i) Non-power-of-two exact dyadic duration (5400s = 1.5h): Veltkamp two-product yields 0.0
	// rounding error on exact products so both D=2^54 overload [5, 1.5D-4] and D=2^30 concealed-cost
	// 5400s counterexamples are rejected.
	c54_15 := 1.5 * d54
	mut slots_5400_over := []ForecastSlot{cap: 1}
	unsafe { slots_5400_over.flags.set(.noslices) }
	defer {
		unsafe { slots_5400_over.free() }
	}
	slots_5400_over << ForecastSlot{
		start_sec:             1700000000
		end_sec:               1700005400
		gco2e_per_kwh:         10.0
		available_capacity_kw: d54
	}
	mut fc_5400_over := new_forecast(ForecastConfig{
		region:            make_region()
		accounting_method: .location_based
		source_tag:        'd54-5400s'
		issued_at:         as_of
		max_age_sec:       900
		timezone:          make_tz()
		slots:             slots_5400_over
	})!
	defer {
		fc_5400_over.destroy()
	}
	mut jobs_5400_over := []FlexibleJob{cap: 2}
	unsafe { jobs_5400_over.flags.set(.noslices) }
	defer {
		unsafe { jobs_5400_over.free() }
	}
	jobs_5400_over << FlexibleJob{
		job_id:                 55
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700005400
		duration_sec:           5400
		energy_kwh:             5.0
		power_kw:               4.0
		min_quality_score:      0.9
		baseline_quality_score: 0.95
		max_deferral_sec:       0
	}
	jobs_5400_over << FlexibleJob{
		job_id:                 56
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700005400
		duration_sec:           5400
		energy_kwh:             c54_15 - 4.0
		power_kw:               d54
		min_quality_score:      0.9
		baseline_quality_score: 0.95
		max_deferral_sec:       0
	}
	if mut lp_5400 := plan_batch_lp(&ctx, p, jobs_5400_over, &fc_5400_over, as_of) {
		lp_5400.destroy()
		assert false
	} else {
		expect_err_code(err, err_infeasible)
	}
	if mut fl_5400 := plan_batch_flow(&ctx, p, jobs_5400_over, &fc_5400_over, as_of,
		flow_cfg_std)
	{
		fl_5400.destroy()
		assert false
	} else {
		expect_err_code(err, err_infeasible)
	}

	c30_15 := 1.5 * d30
	mut slots_5400_c := []ForecastSlot{cap: 2}
	unsafe { slots_5400_c.flags.set(.noslices) }
	defer {
		unsafe { slots_5400_c.free() }
	}
	slots_5400_c << ForecastSlot{
		start_sec:             1700000000
		end_sec:               1700005400
		gco2e_per_kwh:         0.0
		available_capacity_kw: d30
	}
	slots_5400_c << ForecastSlot{
		start_sec:             1700005400
		end_sec:               1700009000
		gco2e_per_kwh:         1.0 / u24
		available_capacity_kw: 4.0 * u24
	}
	mut fc_5400_c := new_forecast(ForecastConfig{
		region:            make_region()
		accounting_method: .location_based
		source_tag:        'd30-5400c'
		issued_at:         as_of
		max_age_sec:       900
		timezone:          make_tz()
		slots:             slots_5400_c
	})!
	defer {
		fc_5400_c.destroy()
	}
	mut jobs_5400_c := []FlexibleJob{cap: 2}
	unsafe { jobs_5400_c.flags.set(.noslices) }
	defer {
		unsafe { jobs_5400_c.free() }
	}
	jobs_5400_c << FlexibleJob{
		job_id:                 57
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700005400
		duration_sec:           5400
		energy_kwh:             5.0 * u24
		power_kw:               4.0 * u24
		min_quality_score:      0.9
		baseline_quality_score: 0.95
		max_deferral_sec:       0
	}
	jobs_5400_c << FlexibleJob{
		job_id:                 58
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700009000
		duration_sec:           5400
		energy_kwh:             c30_15 - 4.0 * u24
		power_kw:               d30
		min_quality_score:      0.9
		baseline_quality_score: 0.95
		max_deferral_sec:       3600
	}
	if mut lp_5400_c := plan_batch_lp(&ctx, p, jobs_5400_c, &fc_5400_c, as_of) {
		assert lp_5400_c.total_cost >= 1.0 - 1e-6
		lp_5400_c.destroy()
	} else {
		expect_err_code(err, err_solver_failed)
	}

	// (i2) Upward-rounded 5400s capacity (power D+4u -> cap_kwh=fl(1.5D+6u)=1.5D+8u > C_exact)
	// and non-dyadic 1200s exact capacity (power 4.5D -> cap_kwh=1.5D == C_exact): neither may
	// conceal cost via unsigned rounding bounds.
	c30_up := (d30 + 4.0 * u24) * 1.5
	mut slots_5400_up := []ForecastSlot{cap: 2}
	unsafe { slots_5400_up.flags.set(.noslices) }
	defer {
		unsafe { slots_5400_up.free() }
	}
	slots_5400_up << ForecastSlot{
		start_sec:             1700000000
		end_sec:               1700005400
		gco2e_per_kwh:         0.0
		available_capacity_kw: d30 + 4.0 * u24
	}
	slots_5400_up << ForecastSlot{
		start_sec:             1700005400
		end_sec:               1700009000
		gco2e_per_kwh:         1.0 / u24
		available_capacity_kw: 4.0 * u24
	}
	mut fc_5400_up := new_forecast(ForecastConfig{
		region:            make_region()
		accounting_method: .location_based
		source_tag:        'd30-5400up'
		issued_at:         as_of
		max_age_sec:       900
		timezone:          make_tz()
		slots:             slots_5400_up
	})!
	defer {
		fc_5400_up.destroy()
	}
	mut jobs_5400_up := []FlexibleJob{cap: 2}
	unsafe { jobs_5400_up.flags.set(.noslices) }
	defer {
		unsafe { jobs_5400_up.free() }
	}
	jobs_5400_up << FlexibleJob{
		job_id:                 62
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700005400
		duration_sec:           5400
		energy_kwh:             5.0 * u24
		power_kw:               4.0 * u24
		min_quality_score:      0.9
		baseline_quality_score: 0.95
		max_deferral_sec:       0
	}
	jobs_5400_up << FlexibleJob{
		job_id:                 63
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700009000
		duration_sec:           5400
		energy_kwh:             c30_up - 4.0 * u24
		power_kw:               d30 + 4.0 * u24
		min_quality_score:      0.9
		baseline_quality_score: 0.95
		max_deferral_sec:       3600
	}
	if mut lp_up := plan_batch_lp(&ctx, p, jobs_5400_up, &fc_5400_up, as_of) {
		assert lp_up.total_cost >= 3.0 - 1e-6
		lp_up.destroy()
	} else {
		code_up := errors.code_of(err)
		assert code_up == err_infeasible || code_up == err_solver_failed
		errors.destroy_error(err)
	}

	mut slots_1200_ex := []ForecastSlot{cap: 2}
	unsafe { slots_1200_ex.flags.set(.noslices) }
	defer {
		unsafe { slots_1200_ex.free() }
	}
	slots_1200_ex << ForecastSlot{
		start_sec:             1700000000
		end_sec:               1700001200
		gco2e_per_kwh:         0.0
		available_capacity_kw: 4.5 * d30
	}
	slots_1200_ex << ForecastSlot{
		start_sec:             1700001200
		end_sec:               1700004800
		gco2e_per_kwh:         1.0 / u24
		available_capacity_kw: 4.0 * u24
	}
	mut fc_1200_ex := new_forecast(ForecastConfig{
		region:            make_region()
		accounting_method: .location_based
		source_tag:        'd30-1200ex'
		issued_at:         as_of
		max_age_sec:       900
		timezone:          make_tz()
		slots:             slots_1200_ex
	})!
	defer {
		fc_1200_ex.destroy()
	}
	mut jobs_1200_ex := []FlexibleJob{cap: 2}
	unsafe { jobs_1200_ex.flags.set(.noslices) }
	defer {
		unsafe { jobs_1200_ex.free() }
	}
	jobs_1200_ex << FlexibleJob{
		job_id:                 64
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700001200
		duration_sec:           1200
		energy_kwh:             5.0 * u24
		power_kw:               16.0 * u24
		min_quality_score:      0.9
		baseline_quality_score: 0.95
		max_deferral_sec:       0
	}
	jobs_1200_ex << FlexibleJob{
		job_id:                 65
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700004800
		duration_sec:           1200
		energy_kwh:             1.5 * d30 - 4.0 * u24
		power_kw:               4.5 * d30
		min_quality_score:      0.9
		baseline_quality_score: 0.95
		max_deferral_sec:       3600
	}
	if mut lp_1200 := plan_batch_lp(&ctx, p, jobs_1200_ex, &fc_1200_ex, as_of) {
		assert lp_1200.total_cost >= 1.0 - 1e-6
		lp_1200.destroy()
	} else {
		expect_err_code(err, err_solver_failed)
	}

	// (i3) Flow signed capacity check (both linear and piecewise) and subnormal slack underflow guard:
	// D=2^30, u=2^-24, 5400s free slot at D+4u (cap_kwh=fl(1.5*(D+4u))=1.5D+8u > C_exact=1.5D+6u),
	// 1 job demanding 1.5D+8u plus spare hourly slot priced 1/u -> neither flow variant may return cost 0.
	mut jobs_flow_up := []FlexibleJob{cap: 1}
	unsafe { jobs_flow_up.flags.set(.noslices) }
	defer {
		unsafe { jobs_flow_up.free() }
	}
	jobs_flow_up << FlexibleJob{
		job_id:                 66
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700009000
		duration_sec:           5400
		energy_kwh:             c30_up
		power_kw:               d30 + 4.0 * u24
		min_quality_score:      0.9
		baseline_quality_score: 0.95
		max_deferral_sec:       3600
	}
	if mut fl_up := plan_batch_flow(&ctx, p, jobs_flow_up, &fc_5400_up, as_of, flow_cfg_std) {
		assert fl_up.total_cost >= 2.0 - 1e-6
		fl_up.destroy()
	} else {
		expect_err_code(err, err_solver_failed)
	}
	mut tr_flow_up := []TariffTranche{cap: 2}
	unsafe { tr_flow_up.flags.set(.noslices) }
	defer {
		unsafe { tr_flow_up.free() }
	}
	tr_flow_up << TariffTranche{
		slot_index:    0
		capacity_kw:   d30 + 4.0 * u24
		price_per_kwh: 0.0
	}
	tr_flow_up << TariffTranche{
		slot_index:    1
		capacity_kw:   4.0 * u24
		price_per_kwh: 0.0
	}
	if mut fl_pw_up := plan_batch_flow_piecewise(&ctx, p, jobs_flow_up, &fc_5400_up, as_of,
		tr_flow_up, flow_cfg_std)
	{
		assert fl_pw_up.total_cost >= 2.0 - 1e-6
		fl_pw_up.destroy()
	} else {
		expect_err_code(err, err_solver_failed)
	}

	// Subnormal slack underflow guard: m=2^-1074, 3m * 0.5h rounds UP to 2m; residual -m/2 must
	// preserve negative sign and report exact=false rather than underflowing to -0.0 with exact=true.
	// And both Flow and LP must reject demand 2m into an 1800s slot of 3m kW independently of cost.
	m_sub := math.nextafter(0.0, 1.0)
	sl_sub, ex_sub := sub_cap_signed_slack(3.0 * m_sub, u64(1800), (3.0 * m_sub) * 0.5)
	assert !ex_sub
	assert sl_sub < 0.0
	mut slots_sub := []ForecastSlot{cap: 1}
	unsafe { slots_sub.flags.set(.noslices) }
	defer {
		unsafe { slots_sub.free() }
	}
	slots_sub << ForecastSlot{
		start_sec:             1700000000
		end_sec:               1700001800
		gco2e_per_kwh:         0.0
		available_capacity_kw: 3.0 * m_sub
	}
	mut fc_sub := new_forecast(ForecastConfig{
		region:            make_region()
		accounting_method: .location_based
		source_tag:        'subnorm-1800'
		issued_at:         as_of
		max_age_sec:       900
		timezone:          make_tz()
		slots:             slots_sub
	})!
	defer {
		fc_sub.destroy()
	}
	mut jobs_sub := []FlexibleJob{cap: 1}
	unsafe { jobs_sub.flags.set(.noslices) }
	defer {
		unsafe { jobs_sub.free() }
	}
	jobs_sub << FlexibleJob{
		job_id:                 67
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700001800
		duration_sec:           1800
		energy_kwh:             2.0 * m_sub
		power_kw:               4.0 * m_sub
		min_quality_score:      0.9
		baseline_quality_score: 0.95
		max_deferral_sec:       0
	}
	if mut fl_sub := plan_batch_flow(&ctx, p, jobs_sub, &fc_sub, as_of, flow_cfg_std) {
		fl_sub.destroy()
		assert false
	} else {
		expect_err_code(err, err_infeasible)
	}
	if mut lp_sub := plan_batch_lp(&ctx, p, jobs_sub, &fc_sub, as_of) {
		lp_sub.destroy()
		assert false
	} else {
		expect_err_code(err, err_infeasible)
	}

	// (i4) Single 5400s slot (2D kW) with piecewise tranches [D+4u @ 0, 4u @ 1/u] and demand 1.5D+8u:
	// conservatively floored cheap tranche capacity prevents cost 0 concealment (cost >= 2.0).
	p_tar := new_planner(CostModel{
		carbon_weight:             0.0
		energy_cost_weight:        1.0
		deferral_penalty_per_hour: 0.0
		quality_penalty_weight:    0.0
		uncertainty_policy:        .expected_mean
	}, SchedulePolicy{
		stale_policy:      .fail_closed
		max_slots:         16
		min_savings_ratio: 0.0
		max_lp_iterations: 256
	})!
	mut slots_pw5400 := []ForecastSlot{cap: 1}
	unsafe { slots_pw5400.flags.set(.noslices) }
	defer {
		unsafe { slots_pw5400.free() }
	}
	slots_pw5400 << ForecastSlot{
		start_sec:             1700000000
		end_sec:               1700005400
		gco2e_per_kwh:         0.0
		price_per_kwh:         0.0
		has_price:             true
		available_capacity_kw: 2.0 * d30
	}
	mut fc_pw5400 := new_forecast(ForecastConfig{
		region:            make_region()
		accounting_method: .location_based
		source_tag:        'pw-5400-1slot'
		issued_at:         as_of
		max_age_sec:       900
		timezone:          make_tz()
		slots:             slots_pw5400
	})!
	defer {
		fc_pw5400.destroy()
	}
	mut tr_pw5400 := []TariffTranche{cap: 2}
	unsafe { tr_pw5400.flags.set(.noslices) }
	defer {
		unsafe { tr_pw5400.free() }
	}
	tr_pw5400 << TariffTranche{
		slot_index:    0
		capacity_kw:   d30 + 4.0 * u24
		price_per_kwh: 0.0
	}
	tr_pw5400 << TariffTranche{
		slot_index:    0
		capacity_kw:   4.0 * u24
		price_per_kwh: 1.0 / u24
	}
	mut jobs_pw5400 := []FlexibleJob{cap: 1}
	unsafe { jobs_pw5400.flags.set(.noslices) }
	defer {
		unsafe { jobs_pw5400.free() }
	}
	jobs_pw5400 << FlexibleJob{
		job_id:                 68
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700005400
		duration_sec:           5400
		energy_kwh:             c30_up
		power_kw:               2.0 * d30
		min_quality_score:      0.9
		baseline_quality_score: 0.95
		max_deferral_sec:       0
	}
	mut bs_pw5400 := plan_batch_flow_piecewise(&ctx, p_tar, jobs_pw5400, &fc_pw5400, as_of,
		tr_pw5400, flow_cfg_std)!
	defer {
		bs_pw5400.destroy()
	}
	assert bs_pw5400.total_cost >= 2.0 - 1e-6

	// (i5) High-scale 5400s saturated zero-cost slot + expensive slot (Rev R7 #1):
	// both Flow and LP must solve cleanly when job demands slot0_cap + 1e-6 at 1.5e5 kW and 1.5e6 kW.
	verify_hi5400_zero_cost(&ctx, p, as_of, flow_cfg_std, 150_000.3)!
	verify_hi5400_zero_cost(&ctx, p, as_of, flow_cfg_std, 1_500_000.3)!

	// (i6) Exact bidirectional floor witnesses (Adv R8):
	//   - 3 kW * 1860s: exact = 31/20; f64(1.55) > 31/20, so floor must step down 2 ULPs to 1.5499999999999998
	//     and an expensive spare slot priced 5*2^52 must not conceal cost 1 in Flow or LP.
	//   - 495 kW * 3660s: exact = 503.25 (exact binary64), so floor must step UP from 503.24999999999994 to 503.25.
	//   - dt_sec > 2^53 (2^53+1, 2^62, u64::MAX): 128-bit exact comparator enforces cand <= C_exact < nextafter(cand, +Inf).
	f_1860 := sub_cap_kwh_floor(3.0, u64(1860))
	assert f_1860 == math.nextafter(1.55, 0.0)
	assert cmp_cap_exact(3.0, u64(1860), f_1860) > 0
	assert cmp_cap_exact(3.0, u64(1860), math.nextafter(f_1860, 2.0)) < 0
	assert sub_cap_kwh_floor(495.0, u64(3660)) == 503.25
	assert cmp_cap_exact(495.0, u64(3660), 503.25) == 0
	big_dts := [(u64(1) << u64(53)) + u64(1), u64(1) << u64(62), u64(0xffffffff_ffffffff)]
	defer {
		unsafe { big_dts.free() }
	}
	for bdt in big_dts {
		fl_big := sub_cap_kwh_floor(3.0, bdt)
		assert math.is_finite(fl_big) && fl_big > 0.0
		assert cmp_cap_exact(3.0, bdt, fl_big) >= 0
		assert cmp_cap_exact(3.0, bdt, math.nextafter(fl_big, math.max_f64)) < 0
		sl_big, ex_big := sub_cap_signed_slack(3.0, bdt, fl_big)
		assert ex_big && sl_big >= 0.0
	}
	mut slots_1860 := []ForecastSlot{cap: 2}
	unsafe { slots_1860.flags.set(.noslices) }
	defer {
		unsafe { slots_1860.free() }
	}
	slots_1860 << ForecastSlot{
		start_sec:             1700000000
		end_sec:               1700001860
		gco2e_per_kwh:         0.0
		available_capacity_kw: 3.0
	}
	slots_1860 << ForecastSlot{
		start_sec:             1700001860
		end_sec:               1700003720
		gco2e_per_kwh:         5.0 * math.ldexp(1.0, 52)
		available_capacity_kw: 1.0
	}
	mut fc_1860 := new_forecast(ForecastConfig{
		region:            make_region()
		accounting_method: .location_based
		source_tag:        'adv-r8-1860'
		issued_at:         as_of
		max_age_sec:       900
		timezone:          make_tz()
		slots:             slots_1860
	})!
	defer {
		fc_1860.destroy()
	}
	mut jobs_1860 := []FlexibleJob{cap: 1}
	unsafe { jobs_1860.flags.set(.noslices) }
	defer {
		unsafe { jobs_1860.free() }
	}
	jobs_1860 << FlexibleJob{
		job_id:                 70
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700003720
		duration_sec:           3720
		energy_kwh:             1.55
		power_kw:               3.0
		min_quality_score:      0.9
		baseline_quality_score: 0.95
		max_deferral_sec:       0
	}
	mut bs_fl_1860 := plan_batch_flow(&ctx, p, jobs_1860, &fc_1860, as_of, flow_cfg_std)!
	defer {
		bs_fl_1860.destroy()
	}
	assert bs_fl_1860.total_cost >= 1.0 - 1e-6
	if mut bs_lp_1860 := plan_batch_lp(&ctx, p, jobs_1860, &fc_1860, as_of) {
		assert bs_lp_1860.total_cost >= 1.0 - 1e-6
		bs_lp_1860.destroy()
	} else {
		expect_err_code(err, err_solver_failed)
	}

	// (i7) Exact compensated residual bounds on partitioned non-dyadic hours (Adv R9):
	//   - Six 600s slots at 1 kW and three 1200s slots at 1 kW serving exactly 1 kWh must BOTH
	//     succeed in Flow and LP without spurious ~6e-33 rounding shortfall.
	//   - Subnormal underflow pre-rounding guard: 5m * 1200s floored to m has residual 2m/3 < m
	//     and must report (m, false) rather than (m, true).
	sl_5m, ex_5m := sub_cap_signed_slack(5.0 * m_sub, u64(1200), m_sub)
	assert !ex_5m && sl_5m == m_sub
	assert sub_cap_kwh_floor(2.0 * m_sub, u64(1200)) == 0.0
	sl_2m, ex_2m := sub_cap_signed_slack(2.0 * m_sub, u64(1200), 0.0)
	assert !ex_2m && sl_2m == m_sub
	assert sub_cap_error_bound(2.0 * m_sub, u64(1200), 0.0) == m_sub
	verify_exact_hour_partition(&ctx, p, as_of, flow_cfg_std, 6, 600)!
	verify_exact_hour_partition(&ctx, p, as_of, flow_cfg_std, 3, 1200)!

	// (j) Saturated MW-scale (1e5 kW) multi-job batch with binding capacity must succeed in plan_batch_lp.
	mut slots_mw := []ForecastSlot{cap: 3}
	unsafe { slots_mw.flags.set(.noslices) }
	defer {
		unsafe { slots_mw.free() }
	}
	slots_mw << ForecastSlot{
		start_sec:             1700000000
		end_sec:               1700003600
		gco2e_per_kwh:         120.0
		available_capacity_kw: 1e5
	}
	slots_mw << ForecastSlot{
		start_sec:             1700003600
		end_sec:               1700007200
		gco2e_per_kwh:         250.0
		available_capacity_kw: 1e5
	}
	slots_mw << ForecastSlot{
		start_sec:             1700007200
		end_sec:               1700010800
		gco2e_per_kwh:         310.0
		available_capacity_kw: 1e5
	}
	mut fc_mw := new_forecast(ForecastConfig{
		region:            make_region()
		accounting_method: .location_based
		source_tag:        'mw-sat'
		issued_at:         as_of
		max_age_sec:       900
		timezone:          make_tz()
		slots:             slots_mw
	})!
	defer {
		fc_mw.destroy()
	}
	mut jobs_mw := []FlexibleJob{cap: 3}
	unsafe { jobs_mw.flags.set(.noslices) }
	defer {
		unsafe { jobs_mw.free() }
	}
	jobs_mw << FlexibleJob{
		job_id:                 59
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700007200
		duration_sec:           3600
		energy_kwh:             60_000.3
		power_kw:               70_000.0
		min_quality_score:      0.9
		baseline_quality_score: 0.95
		max_deferral_sec:       3600
	}
	jobs_mw << FlexibleJob{
		job_id:                 60
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700010800
		duration_sec:           3600
		energy_kwh:             85_000.7
		power_kw:               90_000.0
		min_quality_score:      0.9
		baseline_quality_score: 0.95
		max_deferral_sec:       7200
	}
	jobs_mw << FlexibleJob{
		job_id:                 61
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700003600
		deadline_sec:           1700010800
		duration_sec:           3600
		energy_kwh:             70_000.1
		power_kw:               80_000.0
		min_quality_score:      0.9
		baseline_quality_score: 0.95
		max_deferral_sec:       3600
	}
	mut lp_mw := plan_batch_lp(&ctx, p, jobs_mw, &fc_mw, as_of)!
	defer {
		lp_mw.destroy()
	}
	mut fl_mw := plan_batch_flow(&ctx, p, jobs_mw, &fc_mw, as_of, flow_cfg_std)!
	defer {
		fl_mw.destroy()
	}
	assert math.abs(lp_mw.total_cost - fl_mw.total_cost) <= 1e-6 * math.max(1.0, fl_mw.total_cost)
}

fn verify_hi5400_zero_cost(ctx &bctx.Context, p Planner, as_of clock.Timestamp, flow_cfg BatchFlowConfig, hc f64) ! {
	mut slots_hi5400 := []ForecastSlot{cap: 2}
	unsafe { slots_hi5400.flags.set(.noslices) }
	defer {
		unsafe { slots_hi5400.free() }
	}
	slots_hi5400 << ForecastSlot{
		start_sec:             1700000000
		end_sec:               1700005400
		gco2e_per_kwh:         0.0
		available_capacity_kw: hc
	}
	slots_hi5400 << ForecastSlot{
		start_sec:             1700005400
		end_sec:               1700010800
		gco2e_per_kwh:         500.0
		available_capacity_kw: hc
	}
	mut fc_hi5400 := new_forecast(ForecastConfig{
		region:            make_region()
		accounting_method: .location_based
		source_tag:        'hi-5400-zero'
		issued_at:         as_of
		max_age_sec:       900
		timezone:          make_tz()
		slots:             slots_hi5400
	})!
	defer {
		fc_hi5400.destroy()
	}
	mut jobs_hi5400 := []FlexibleJob{cap: 1}
	unsafe { jobs_hi5400.flags.set(.noslices) }
	defer {
		unsafe { jobs_hi5400.free() }
	}
	jobs_hi5400 << FlexibleJob{
		job_id:                 69
		flexibility:            .interruptible_slots
		earliest_start_sec:     1700000000
		deadline_sec:           1700010800
		duration_sec:           10800
		energy_kwh:             hc * 1.5 + 1e-6
		power_kw:               hc
		min_quality_score:      0.9
		baseline_quality_score: 0.95
		max_deferral_sec:       0
	}
	mut bs_fl_hi := plan_batch_flow(ctx, p, jobs_hi5400, &fc_hi5400, as_of, flow_cfg)!
	defer {
		bs_fl_hi.destroy()
	}
	mut bs_lp_hi := plan_batch_lp(ctx, p, jobs_hi5400, &fc_hi5400, as_of)!
	defer {
		bs_lp_hi.destroy()
	}
	assert math.abs(bs_fl_hi.total_cost - bs_lp_hi.total_cost) <= 1e-6 * math.max(1.0,
		bs_fl_hi.total_cost)
}

fn verify_exact_hour_partition(ctx &bctx.Context, p Planner, as_of clock.Timestamp, flow_cfg BatchFlowConfig, n_slots int, slot_sec i64) ! {
	mut slots := []ForecastSlot{cap: n_slots}
	unsafe { slots.flags.set(.noslices) }
	defer {
		unsafe { slots.free() }
	}
	base := i64(1700000000)
	for i := 0; i < n_slots; i++ {
		slots << ForecastSlot{
			start_sec:             base + i64(i) * slot_sec
			end_sec:               base + i64(i + 1) * slot_sec
			gco2e_per_kwh:         100.0
			available_capacity_kw: 1.0
		}
	}
	mut fc := new_forecast(ForecastConfig{
		region:            make_region()
		accounting_method: .location_based
		source_tag:        'adv-r9-part'
		issued_at:         as_of
		max_age_sec:       900
		timezone:          make_tz()
		slots:             slots
	})!
	defer {
		fc.destroy()
	}
	mut jobs := []FlexibleJob{cap: 1}
	unsafe { jobs.flags.set(.noslices) }
	defer {
		unsafe { jobs.free() }
	}
	jobs << FlexibleJob{
		job_id:                 71
		flexibility:            .interruptible_slots
		earliest_start_sec:     base
		deadline_sec:           base + i64(n_slots) * slot_sec
		duration_sec:           i64(n_slots) * slot_sec
		energy_kwh:             1.0
		power_kw:               1.0
		min_quality_score:      0.9
		baseline_quality_score: 0.95
		max_deferral_sec:       0
	}
	mut bs_fl := plan_batch_flow(ctx, p, jobs, &fc, as_of, flow_cfg)!
	defer {
		bs_fl.destroy()
	}
	mut bs_lp := plan_batch_lp(ctx, p, jobs, &fc, as_of)!
	defer {
		bs_lp.destroy()
	}
	assert math.abs(bs_fl.total_cost - 100.0) <= 1e-6
	assert math.abs(bs_lp.total_cost - 100.0) <= 1e-6
}
