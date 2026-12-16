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
	if mut bs_b6 := plan_batch_flow(&ctx, p_c, b6_jobs, &f_b6, as_of, cfg) {
		bs_b6.destroy()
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
	// must fail closed via compensated diff_from(D) == 1.0; (b) tranches [D, 1] on cap D must fail!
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
		expect_err_code(err, err_solver_failed)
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
