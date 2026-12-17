module grid

import base.clock
import base.context as bctx
import base.errors
import energy
import energy.carbon
import flow.telemetry
import kernels.units
import math
import observe
import security.capabilities

struct TestActuator {
mut:
	calls   int
	next_id u64 = 77
	fail    bool
}

fn stub_actuate_cb(plan &DispatchPlan, user_data voidptr) !u64 {
	_ = plan
	mut st := unsafe { &TestActuator(user_data) }
	st.calls++
	if st.fail {
		return errors.new_literal(err_actuation_failed, .unavailable, 'actuation hardware fault')
	}
	return st.next_id
}

fn make_ts(sec i64, nsec int) !clock.Timestamp {
	return clock.new_timestamp(sec, nsec, 0, .utc_z, 9, .manual)
}

fn make_sample(val f64, unit units.Unit, quality telemetry.SampleQuality, ts clock.Timestamp) !telemetry.Sample {
	q := units.new_quantity(val, unit)!
	return telemetry.new_sample(1, 0, 1, ts, q, quality)
}

fn make_test_registry(now_sec i64) !(clock.ManualClock, capabilities.CapabilityRegistry) {
	ts := make_ts(now_sec, 0)!
	mut mc := clock.new_manual_clock(ts, 0)!
	clk := observe.manual_clock_ref(mc) or {
		mc.destroy()
		return err
	}
	reg := capabilities.new_registry(capabilities.RegistryConfig{
		max_capabilities:     16
		max_delegation_depth: 3
		clock:                clk
	}) or {
		mc.destroy()
		return err
	}
	return mc, reg
}

fn make_default_forecast(t0 clock.Timestamp, issued clock.Timestamp, gen []f64, unc []f64, carbon_series []f64) !GridForecast {
	return new_grid_forecast(GridForecastConfig{
		region:                     carbon.Region{
			code:          'DE-LU'
			boundary_kind: .grid_zone
		}
		accounting_method:          .location_based
		source_tag:                 'entsoe-v1'
		horizon_start:              t0
		interval_sec:               3600
		generation_kw:              gen
		generation_uncertainty_rel: unc
		carbon_gco2e_per_kwh:       carbon_series
		issued_at:                  issued
		max_age_sec:                300
	})
}

fn test_meter_reading_quality_sign_and_dimension() ! {
	ts := make_ts(1700000000, 0)!
	p_smp := make_sample(2500.0, units.unit_watt(), .good, ts)!
	e_smp := make_sample(7_200_000.0, units.unit_joule(), .uncertain, ts)!
	bad_smp := make_sample(1000.0, units.unit_watt(), .bad, ts)!

	// Unset sign convention fails closed with err_invalid_config
	if _ := new_meter_reading(p_smp, .unset, 0.01, .good_only) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	// Unset policy fails closed
	if _ := new_meter_reading(p_smp, .positive_import_from_grid, 0.01, .unset) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	// Bad quality rejected under good_only and good_and_uncertain
	if _ := new_meter_reading(bad_smp, .positive_import_from_grid, 0.01, .good_only) {
		assert false
	} else {
		assert errors.code_of(err) == err_bad_telemetry_quality
		errors.destroy_error(err)
	}
	if _ := new_meter_reading(e_smp, .positive_import_from_grid, 0.01, .good_only) {
		assert false
	} else {
		assert errors.code_of(err) == err_bad_telemetry_quality
		errors.destroy_error(err)
	}

	// Accepted under good_and_uncertain / accept_all
	mr_imp := new_meter_reading(p_smp, .positive_import_from_grid, 0.02, .good_only)!
	assert mr_imp.is_valid()
	assert math.abs(mr_imp.signed_power_kw()! - 2.5) < 1e-12
	if _ := mr_imp.signed_energy_kwh() {
		assert false
	} else {
		assert errors.code_of(err) == err_dimension_mismatch
		errors.destroy_error(err)
	}

	mr_exp := new_meter_reading(p_smp, .positive_export_to_grid, 0.02, .good_only)!
	assert math.abs(mr_exp.signed_power_kw()! - (-2.5)) < 1e-12

	mr_e := new_meter_reading(e_smp, .positive_import_from_grid, 0.05, .good_and_uncertain)!
	assert math.abs(mr_e.signed_energy_kwh()! - 2.0) < 1e-12
	if _ := mr_e.signed_power_kw() {
		assert false
	} else {
		assert errors.code_of(err) == err_dimension_mismatch
		errors.destroy_error(err)
	}

	mr_bad_ok := new_meter_reading(bad_smp, .positive_export_to_grid, 0.1, .accept_all)!
	assert math.abs(mr_bad_ok.signed_power_kw()! - (-1.0)) < 1e-12

	// Wrong physical dimension (kelvin) rejected
	k_smp := make_sample(300.0, units.unit_kelvin(), .good, ts)!
	if _ := new_meter_reading(k_smp, .positive_import_from_grid, 0.01, .good_only) {
		assert false
	} else {
		assert errors.code_of(err) == err_dimension_mismatch
		errors.destroy_error(err)
	}
}

fn test_load_tariff_storage_and_forecast_validation() ! {
	// LoadConfig: inflexible_base mismatch rejected
	min_bad := [5.0, 5.0]
	max_bad := [5.0, 6.0]
	defer {
		unsafe {
			min_bad.free()
			max_bad.free()
		}
	}
	if mut l := new_load(LoadConfig{
		id:           1
		kind:         .inflexible_base
		min_kw:       min_bad
		max_kw:       max_bad
		required_kwh: 10.0
		interval_sec: 3600
	}) {
		l.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	// TariffConfig: export > import rejected
	imp_bad := [0.10, 0.20]
	exp_bad := [0.15, 0.10]
	defer {
		unsafe {
			imp_bad.free()
			exp_bad.free()
		}
	}
	if mut tf := new_tariff(TariffConfig{
		version:              1
		interval_sec:         3600
		import_price_per_kwh: imp_bad
		export_price_per_kwh: exp_bad
	}) {
		tf.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	// StorageState: zero capacity with non-zero charge rate rejected
	bad_st := StorageState{
		capacity_kwh:         0.0
		soc_kwh:              0.0
		min_soc_kwh:          0.0
		max_soc_kwh:          0.0
		max_charge_kw:        5.0
		max_discharge_kw:     0.0
		charge_efficiency:    0.95
		discharge_efficiency: 0.95
		soc_uncertainty_kwh:  0.0
	}
	if _ := bad_st.validate() {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}
}

fn check_forecast_freshness_cases(gf &GridForecast, ts_fresh clock.Timestamp, ts_stale clock.Timestamp, ts_past clock.Timestamp) ! {
	f_ok := gf.is_fresh(ts_fresh)!
	assert f_ok
	f_stale := gf.is_fresh(ts_stale)!
	assert !f_stale
	if _ := gf.is_fresh(ts_past) {
		assert false
	} else {
		assert errors.code_of(err) == err_future_timestamp
		errors.destroy_error(err)
	}
}

fn test_forecast_freshness_and_idempotent_destroy() ! {
	// Forecast freshness & future timestamp
	t0 := make_ts(1700000000, 0)!
	issued := make_ts(1700000000, 0)!
	gen := [0.0, 0.0]
	unc := [0.0, 0.0]
	carb := [200.0, 200.0]
	defer {
		unsafe {
			gen.free()
			unc.free()
			carb.free()
		}
	}
	mut gf := make_default_forecast(t0, issued, gen, unc, carb)!
	defer {
		gf.destroy()
	}
	ts_fresh := make_ts(1700000300, 0)!
	ts_stale := make_ts(1700000300, 1)!
	ts_past := make_ts(1699999999, 0)!
	check_forecast_freshness_cases(&gf, ts_fresh, ts_stale, ts_past)!
	// Idempotent destroy
	gf.destroy()
	gf.destroy()
	assert !gf.is_valid()
}

fn test_plan_dispatch_all_load_kinds_and_tariff_arbitrage() ! {
	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	t0 := make_ts(1700000000, 0)!
	as_of := make_ts(1700000060, 0)!

	b_min := [5.0, 5.0]
	b_max := [5.0, 5.0]
	s_min := [0.0, 0.0]
	s_max := [10.0, 10.0]
	c_min := [1.0, 1.0]
	c_max := [5.0, 5.0]
	t_imp := [0.10, 0.50]
	t_exp := [0.05, 0.10]
	gen := [2.0, 2.0]
	unc := [0.0, 0.0]
	carb := [400.0, 400.0]
	defer {
		unsafe {
			b_min.free()
			b_max.free()
			s_min.free()
			s_max.free()
			c_min.free()
			c_max.free()
			t_imp.free()
			t_exp.free()
			gen.free()
			unc.free()
			carb.free()
		}
	}

	mut l_owners := []Load{cap: 3}
	unsafe { l_owners.flags.set(.noslices) }
	defer {
		for mut lo in l_owners {
			lo.destroy()
		}
		unsafe { l_owners.free() }
	}
	l_owners << new_load(LoadConfig{
		id:           1
		kind:         .inflexible_base
		min_kw:       b_min
		max_kw:       b_max
		required_kwh: 10.0
		interval_sec: 3600
	})!
	l_owners << new_load(LoadConfig{
		id:           2
		kind:         .flexible_shiftable
		min_kw:       s_min
		max_kw:       s_max
		required_kwh: 10.0
		interval_sec: 3600
	})!
	l_owners << new_load(LoadConfig{
		id:           3
		kind:         .curtailable
		min_kw:       c_min
		max_kw:       c_max
		required_kwh: 3.0
		interval_sec: 3600
	})!

	mut tariff := new_tariff(TariffConfig{
		version:              1
		interval_sec:         3600
		import_price_per_kwh: t_imp
		export_price_per_kwh: t_exp
	})!
	defer {
		tariff.destroy()
	}
	mut gf := make_default_forecast(t0, t0, gen, unc, carb)!
	defer {
		gf.destroy()
	}

	storage_with_bat := StorageState{
		capacity_kwh:         20.0
		soc_kwh:              0.0
		min_soc_kwh:          0.0
		max_soc_kwh:          20.0
		max_charge_kw:        10.0
		max_discharge_kw:     10.0
		charge_efficiency:    1.0
		discharge_efficiency: 1.0
		soc_uncertainty_kwh:  0.0
	}
	storage_zero := StorageState{
		capacity_kwh:         0.0
		soc_kwh:              0.0
		min_soc_kwh:          0.0
		max_soc_kwh:          0.0
		max_charge_kw:        0.0
		max_discharge_kw:     0.0
		charge_efficiency:    1.0
		discharge_efficiency: 1.0
		soc_uncertainty_kwh:  0.0
	}
	constraints := GridConstraints{
		site_scope:                  '/site/plant-a'
		max_import_kw:               50.0
		max_export_kw:               20.0
		terminal_soc_min_kwh:        0.0
		sign_convention:             .positive_import_from_grid
		carbon_price_per_kg:         0.0
		max_lp_iterations:           2000
		use_conservative_generation: false
	}

	mut loads := []&Load{cap: 3}
	unsafe { loads.flags.set(.noslices) }
	defer {
		unsafe { loads.free() }
	}
	unsafe {
		loads << &l_owners[0]
		loads << &l_owners[1]
		loads << &l_owners[2]
	}

	mut plan_bat := plan_dispatch(&ctx, loads, storage_with_bat, &tariff, &gf, constraints,
		as_of)!
	defer {
		plan_bat.destroy()
	}
	assert plan_bat.is_valid()
	assert plan_bat.is_simulated_only
	assert plan_bat.len() == 2
	assert plan_bat.load_allocation_count() == 6
	assert plan_bat.max_power_balance_residual_kw <= 1e-6

	mut plan_no_bat := plan_dispatch(&ctx, loads, storage_zero, &tariff, &gf, constraints,
		as_of)!
	defer {
		plan_no_bat.destroy()
	}
	assert plan_bat.total_cost < plan_no_bat.total_cost - 1e-6

	// Verify idempotent destroy
	plan_bat.destroy()
	plan_bat.destroy()
	assert !plan_bat.is_valid()
}

fn test_plan_dispatch_rejects_mismatch_infeasible_and_stale() ! {
	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	t0 := make_ts(1700000000, 0)!
	as_of := make_ts(1700000060, 0)!

	l1_min := [10.0, 10.0]
	l1_max := [10.0, 10.0]
	l2_min := [5.0, 5.0]
	l2_max := [5.0, 5.0]
	t_imp := [0.10, 0.20]
	t_exp := [0.05, 0.05]
	gen := [0.0, 0.0]
	unc := [0.0, 0.0]
	carb := [200.0, 200.0]
	defer {
		unsafe {
			l1_min.free()
			l1_max.free()
			l2_min.free()
			l2_max.free()
			t_imp.free()
			t_exp.free()
			gen.free()
			unc.free()
			carb.free()
		}
	}

	mut l_owners := []Load{cap: 2}
	unsafe { l_owners.flags.set(.noslices) }
	defer {
		for mut lo in l_owners {
			lo.destroy()
		}
		unsafe { l_owners.free() }
	}
	l_owners << new_load(LoadConfig{
		id:           1
		kind:         .inflexible_base
		min_kw:       l1_min
		max_kw:       l1_max
		required_kwh: 20.0
		interval_sec: 3600
	})!
	l_owners << new_load(LoadConfig{
		id:           2
		kind:         .inflexible_base
		min_kw:       l2_min
		max_kw:       l2_max
		required_kwh: 5.0
		interval_sec: 1800
	})!
	mut tariff := new_tariff(TariffConfig{
		version:              1
		interval_sec:         3600
		import_price_per_kwh: t_imp
		export_price_per_kwh: t_exp
	})!
	defer {
		tariff.destroy()
	}
	mut gf := make_default_forecast(t0, t0, gen, unc, carb)!
	defer {
		gf.destroy()
	}
	storage := StorageState{
		capacity_kwh:         10.0
		soc_kwh:              0.0
		min_soc_kwh:          0.0
		max_soc_kwh:          10.0
		max_charge_kw:        5.0
		max_discharge_kw:     5.0
		charge_efficiency:    1.0
		discharge_efficiency: 1.0
		soc_uncertainty_kwh:  0.0
	}

	// Interval width mismatch
	mut bad_loads := []&Load{cap: 1}
	unsafe { bad_loads.flags.set(.noslices) }
	defer {
		unsafe { bad_loads.free() }
	}
	unsafe {
		bad_loads << &l_owners[1]
	}
	c_ok := GridConstraints{
		site_scope:           '/site/a'
		max_import_kw:        20.0
		max_export_kw:        10.0
		terminal_soc_min_kwh: 0.0
		sign_convention:      .positive_import_from_grid
		carbon_price_per_kg:  0.0
		max_lp_iterations:    1000
	}
	if mut p := plan_dispatch(&ctx, bad_loads, storage, &tariff, &gf, c_ok, as_of) {
		p.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}

	// Impossible terminal SOC
	mut ok_loads := []&Load{cap: 1}
	unsafe { ok_loads.flags.set(.noslices) }
	defer {
		unsafe { ok_loads.free() }
	}
	unsafe {
		ok_loads << &l_owners[0]
	}
	c_bad_soc := GridConstraints{
		site_scope:           '/site/a'
		max_import_kw:        20.0
		max_export_kw:        10.0
		terminal_soc_min_kwh: 15.0
		sign_convention:      .positive_import_from_grid
		carbon_price_per_kg:  0.0
		max_lp_iterations:    1000
	}
	if mut p := plan_dispatch(&ctx, ok_loads, storage, &tariff, &gf, c_bad_soc, as_of) {
		p.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_infeasible
		errors.destroy_error(err)
	}

	// Infeasible import cap
	c_low_imp := GridConstraints{
		site_scope:           '/site/a'
		max_import_kw:        5.0
		max_export_kw:        0.0
		terminal_soc_min_kwh: 0.0
		sign_convention:      .positive_import_from_grid
		carbon_price_per_kg:  0.0
		max_lp_iterations:    1000
	}
	if mut p := plan_dispatch(&ctx, ok_loads, storage, &tariff, &gf, c_low_imp, as_of) {
		p.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_infeasible
		errors.destroy_error(err)
	}

	// Stale forecast
	stale_as_of := make_ts(1700001000, 0)!
	if mut p := plan_dispatch(&ctx, ok_loads, storage, &tariff, &gf, c_ok, stale_as_of) {
		p.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_stale_forecast
		errors.destroy_error(err)
	}
}

fn test_authorize_and_run_dispatch_separation() ! {
	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	t0 := make_ts(1700000000, 0)!
	as_of := make_ts(1700000010, 0)!

	l_min := [5.0]
	l_max := [5.0]
	t_imp := [0.20]
	t_exp := [0.05]
	gen := [0.0]
	unc := [0.0]
	carb := [200.0]
	defer {
		unsafe {
			l_min.free()
			l_max.free()
			t_imp.free()
			t_exp.free()
			gen.free()
			unc.free()
			carb.free()
		}
	}

	mut l_owners := []Load{cap: 1}
	unsafe { l_owners.flags.set(.noslices) }
	defer {
		for mut lo in l_owners {
			lo.destroy()
		}
		unsafe { l_owners.free() }
	}
	l_owners << new_load(LoadConfig{
		id:           1
		kind:         .inflexible_base
		min_kw:       l_min
		max_kw:       l_max
		required_kwh: 5.0
		interval_sec: 3600
	})!
	mut tariff := new_tariff(TariffConfig{
		version:              1
		interval_sec:         3600
		import_price_per_kwh: t_imp
		export_price_per_kwh: t_exp
	})!
	defer {
		tariff.destroy()
	}
	mut gf := make_default_forecast(t0, t0, gen, unc, carb)!
	defer {
		gf.destroy()
	}
	storage := StorageState{
		capacity_kwh:         0.0
		soc_kwh:              0.0
		min_soc_kwh:          0.0
		max_soc_kwh:          0.0
		max_charge_kw:        0.0
		max_discharge_kw:     0.0
		charge_efficiency:    1.0
		discharge_efficiency: 1.0
		soc_uncertainty_kwh:  0.0
	}
	mut loads := []&Load{cap: 1}
	unsafe { loads.flags.set(.noslices) }
	defer {
		unsafe { loads.free() }
	}
	unsafe {
		loads << &l_owners[0]
	}
	mut plan := plan_dispatch(&ctx, loads, storage, &tariff, &gf, GridConstraints{
		site_scope:           '/site/a'
		max_import_kw:        20.0
		max_export_kw:        10.0
		terminal_soc_min_kwh: 0.0
		sign_convention:      .positive_import_from_grid
		carbon_price_per_kg:  0.0
		max_lp_iterations:    1000
	}, as_of)!
	defer {
		plan.destroy()
	}

	mut mc, mut reg := make_test_registry(1700000000)!
	defer {
		reg.destroy()
		mc.destroy()
	}
	mut mc2, mut reg2 := make_test_registry(1700000000)!
	defer {
		reg2.destroy()
		mc2.destroy()
	}

	tok_ok := reg.issue_root(capabilities.CapabilitySpec{
		scope:           '/site/a'
		tenant_id:       'plant'
		rights:          capabilities.right_exec
		expires_at_unix: 1700005000
	})!
	tok_ok2 := reg.issue_root(capabilities.CapabilitySpec{
		scope:           '/site/a'
		tenant_id:       'plant'
		rights:          capabilities.right_exec
		expires_at_unix: 1700005000
	})!
	tok_wrong_scope := reg.issue_root(capabilities.CapabilitySpec{
		scope:           '/site/b'
		tenant_id:       'plant'
		rights:          capabilities.right_exec
		expires_at_unix: 1700005000
	})!

	mut stub := TestActuator{}
	mut auth := new_dispatch_authority(DispatchAuthorityConfig{
		site_scope:       '/site/a'
		authority:        &reg
		max_plan_age_sec: 60
		actuate_fn:       stub_actuate_cb
		user_data:        voidptr(&stub)
	})!
	defer {
		auth.destroy()
	}
	mut auth_other := new_dispatch_authority(DispatchAuthorityConfig{
		site_scope:       '/site/a'
		authority:        &reg2
		max_plan_age_sec: 60
		actuate_fn:       stub_actuate_cb
		user_data:        voidptr(&stub)
	})!
	defer {
		auth_other.destroy()
	}

	// Wrong scope rejected with 0 calls
	if _ := authorize_dispatch(&auth, &plan, mut reg, tok_wrong_scope, as_of) {
		assert false
	} else {
		assert errors.code_of(err) == err_unauthorized
		errors.destroy_error(err)
	}
	assert stub.calls == 0

	// Wrong authority rejected with 0 calls
	if _ := authorize_dispatch(&auth, &plan, mut reg2, tok_ok, as_of) {
		assert false
	} else {
		assert errors.code_of(err) == err_unauthorized
		errors.destroy_error(err)
	}
	assert stub.calls == 0

	// Stale plan rejected with 0 calls
	stale_ts := make_ts(1700000100, 0)!
	if _ := authorize_dispatch(&auth, &plan, mut reg, tok_ok, stale_ts) {
		assert false
	} else {
		assert errors.code_of(err) == err_stale_plan
		errors.destroy_error(err)
	}
	assert stub.calls == 0

	// Valid authorize_dispatch produces permit with 0 calls
	permit := authorize_dispatch(&auth, &plan, mut reg, tok_ok, as_of)!
	assert permit.is_valid()
	assert stub.calls == 0

	// Mismatched authority in run_dispatch rejected
	if _ := run_dispatch(mut auth_other, &plan, permit, mut reg2, as_of) {
		assert false
	} else {
		assert errors.code_of(err) == err_unauthorized
		errors.destroy_error(err)
	}
	assert stub.calls == 0

	// Revoked token rejected in BOTH authorize_dispatch AND run_dispatch with 0 actuator calls
	_ = reg.revoke(tok_ok)!
	if _ := authorize_dispatch(&auth, &plan, mut reg, tok_ok, as_of) {
		assert false
	} else {
		assert errors.code_of(err) == err_unauthorized
		errors.destroy_error(err)
	}
	if _ := run_dispatch(mut auth, &plan, permit, mut reg, as_of) {
		assert false
	} else {
		assert errors.code_of(err) == err_unauthorized
		errors.destroy_error(err)
	}
	assert stub.calls == 0

	// Valid run_dispatch with fresh token executes once
	permit2 := authorize_dispatch(&auth, &plan, mut reg, tok_ok2, as_of)!
	receipt := run_dispatch(mut auth, &plan, permit2, mut reg, as_of)!
	assert receipt.actuation_ref == 77
	assert receipt.interval_count == 1
	assert receipt.authorized_scope_tag.equals(energy.new_tag('/site/a')!)
	assert stub.calls == 1

	// Permit replay (second run_dispatch on same permit/plan) rejected with 0 extra actuator calls
	if _ := run_dispatch(mut auth, &plan, permit2, mut reg, as_of) {
		assert false
	} else {
		assert errors.code_of(err) == err_unauthorized
		errors.destroy_error(err)
	}
	assert stub.calls == 1

	auth.destroy()
	auth.destroy()
	assert !auth.is_valid()
}

fn test_dispatch_plan_id_content_binding_and_authority_instance_isolation() ! {
	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	t0 := make_ts(1700000000, 0)!
	as_of := make_ts(1700000010, 0)!

	l_min := [5.0]
	l_max := [5.0]
	t_imp_a := [0.20]
	t_imp_b := [0.40]
	t_exp := [0.05]
	gen := [0.0]
	unc := [0.0]
	carb := [200.0]
	defer {
		unsafe {
			l_min.free()
			l_max.free()
			t_imp_a.free()
			t_imp_b.free()
			t_exp.free()
			gen.free()
			unc.free()
			carb.free()
		}
	}
	mut l_owners := []Load{cap: 1}
	unsafe { l_owners.flags.set(.noslices) }
	defer {
		for mut lo in l_owners {
			lo.destroy()
		}
		unsafe { l_owners.free() }
	}
	l_owners << new_load(LoadConfig{
		id:           1
		kind:         .inflexible_base
		min_kw:       l_min
		max_kw:       l_max
		required_kwh: 5.0
		interval_sec: 3600
	})!
	mut tariff_a := new_tariff(TariffConfig{
		version:              1
		interval_sec:         3600
		import_price_per_kwh: t_imp_a
		export_price_per_kwh: t_exp
	})!
	defer {
		tariff_a.destroy()
	}
	mut tariff_b := new_tariff(TariffConfig{
		version:              1
		interval_sec:         3600
		import_price_per_kwh: t_imp_b
		export_price_per_kwh: t_exp
	})!
	defer {
		tariff_b.destroy()
	}
	mut gf := make_default_forecast(t0, t0, gen, unc, carb)!
	defer {
		gf.destroy()
	}
	storage := StorageState{
		capacity_kwh:         0.0
		soc_kwh:              0.0
		min_soc_kwh:          0.0
		max_soc_kwh:          0.0
		max_charge_kw:        0.0
		max_discharge_kw:     0.0
		charge_efficiency:    1.0
		discharge_efficiency: 1.0
		soc_uncertainty_kwh:  0.0
	}
	constraints := GridConstraints{
		site_scope:           '/site/a'
		max_import_kw:        20.0
		max_export_kw:        10.0
		terminal_soc_min_kwh: 0.0
		sign_convention:      .positive_import_from_grid
		carbon_price_per_kg:  0.0
		max_lp_iterations:    1000
	}
	mut loads := []&Load{cap: 1}
	unsafe { loads.flags.set(.noslices) }
	defer {
		unsafe { loads.free() }
	}
	unsafe {
		loads << &l_owners[0]
	}

	mut plan_a := plan_dispatch(&ctx, loads, storage, &tariff_a, &gf, constraints, as_of)!
	defer {
		plan_a.destroy()
	}
	mut plan_b := plan_dispatch(&ctx, loads, storage, &tariff_b, &gf, constraints, as_of)!
	defer {
		plan_b.destroy()
	}
	// Distinct tariffs at identical as_of must produce distinct plan_ids
	assert plan_a.plan_id != plan_b.plan_id

	mut mc, mut reg := make_test_registry(1700000000)!
	defer {
		reg.destroy()
		mc.destroy()
	}
	tok := reg.issue_root(capabilities.CapabilitySpec{
		scope:           '/site/a'
		tenant_id:       'plant'
		rights:          capabilities.right_exec
		expires_at_unix: 1700005000
	})!

	mut stub1 := TestActuator{
		next_id: 11
	}
	mut stub2 := TestActuator{
		next_id: 22
	}
	mut auth1 := new_dispatch_authority(DispatchAuthorityConfig{
		site_scope:       '/site/a'
		authority:        &reg
		max_plan_age_sec: 60
		actuate_fn:       stub_actuate_cb
		user_data:        voidptr(&stub1)
	})!
	defer {
		auth1.destroy()
	}
	mut auth2 := new_dispatch_authority(DispatchAuthorityConfig{
		site_scope:       '/site/a'
		authority:        &reg
		max_plan_age_sec: 60
		actuate_fn:       stub_actuate_cb
		user_data:        voidptr(&stub2)
	})!
	defer {
		auth2.destroy()
	}

	permit_a := authorize_dispatch(&auth1, &plan_a, mut reg, tok, as_of)!

	// Permit for plan_a rejected on plan_b with 0 actuator calls
	if _ := run_dispatch(mut auth1, &plan_b, permit_a, mut reg, as_of) {
		assert false
	} else {
		assert errors.code_of(err) == err_unauthorized
		errors.destroy_error(err)
	}
	assert stub1.calls == 0

	// Permit for auth1 rejected on auth2 (same registry & site_scope) with 0 actuator calls
	if _ := run_dispatch(mut auth2, &plan_a, permit_a, mut reg, as_of) {
		assert false
	} else {
		assert errors.code_of(err) == err_unauthorized
		errors.destroy_error(err)
	}
	assert stub2.calls == 0

	// as_of < permit.authorized_at rejected with err_future_timestamp and 0 actuator calls
	earlier := make_ts(1700000009, 999_999_999)!
	if _ := run_dispatch(mut auth1, &plan_a, permit_a, mut reg, earlier) {
		assert false
	} else {
		assert errors.code_of(err) == err_future_timestamp
		errors.destroy_error(err)
	}
	assert stub1.calls == 0
}

fn test_plan_dispatch_rejects_simultaneous_charge_discharge_and_non_finite_carbon() ! {
	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	t0 := make_ts(1700000000, 0)!
	as_of := make_ts(1700000010, 0)!

	// 1. Simultaneous charge+discharge counterexample:
	// 1h interval, 1 kW surplus generation (load=0, gen=1), max_export_kw=0,
	// terminal_soc == initial_soc, eta_c=0.5, eta_d=1.0, max_charge=2, max_discharge=1.
	// Only way to absorb 1 kW surplus while keeping terminal_soc == initial_soc is
	// charging 2 kW (adds 1 kWh to SOC) and discharging 1 kW simultaneously!
	l_zero := [0.0]
	t_imp := [0.20]
	t_exp := [0.05]
	gen_surplus := [1.0]
	unc := [0.0]
	carb := [200.0]
	defer {
		unsafe {
			l_zero.free()
			t_imp.free()
			t_exp.free()
			gen_surplus.free()
			unc.free()
			carb.free()
		}
	}
	mut l_owners := []Load{cap: 2}
	unsafe { l_owners.flags.set(.noslices) }
	defer {
		for mut lo in l_owners {
			lo.destroy()
		}
		unsafe { l_owners.free() }
	}
	l_owners << new_load(LoadConfig{
		id:           1
		kind:         .inflexible_base
		min_kw:       l_zero
		max_kw:       l_zero
		required_kwh: 0.0
		interval_sec: 3600
	})!
	mut tariff := new_tariff(TariffConfig{
		version:              1
		interval_sec:         3600
		import_price_per_kwh: t_imp
		export_price_per_kwh: t_exp
	})!
	defer {
		tariff.destroy()
	}
	mut gf_surplus := make_default_forecast(t0, t0, gen_surplus, unc, carb)!
	defer {
		gf_surplus.destroy()
	}
	mut loads_nil := []&Load{cap: 1}
	unsafe { loads_nil.flags.set(.noslices) }
	defer {
		unsafe { loads_nil.free() }
	}
	unsafe {
		loads_nil << &l_owners[0]
	}

	if mut p := plan_dispatch(&ctx, loads_nil, StorageState{
		capacity_kwh:         10.0
		soc_kwh:              5.0
		min_soc_kwh:          5.0
		max_soc_kwh:          5.0
		max_charge_kw:        2.0
		max_discharge_kw:     1.0
		charge_efficiency:    0.5
		discharge_efficiency: 1.0
		soc_uncertainty_kwh:  0.0
	}, &tariff, &gf_surplus, GridConstraints{
		site_scope:           '/site/a'
		max_import_kw:        10.0
		max_export_kw:        0.0
		terminal_soc_min_kwh: 5.0
		sign_convention:      .positive_import_from_grid
		carbon_price_per_kg:  0.0
		max_lp_iterations:    1000
	}, as_of) {
		p.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_infeasible
		errors.destroy_error(err)
	}

	// 2. Finite LP objective (carbon_price_per_kg = 0.0) with 1e308 gCO2e/kWh
	// causing non-finite interval_carbon_gco2e -> rejected cleanly with err_solver_failed.
	l_five := [5.0]
	gen_zero := [0.0]
	carb_huge := [1e308]
	defer {
		unsafe {
			l_five.free()
			gen_zero.free()
			carb_huge.free()
		}
	}
	l_owners << new_load(LoadConfig{
		id:           1
		kind:         .inflexible_base
		min_kw:       l_five
		max_kw:       l_five
		required_kwh: 5.0
		interval_sec: 3600
	})!
	mut gf_huge := make_default_forecast(t0, t0, gen_zero, unc, carb_huge)!
	defer {
		gf_huge.destroy()
	}
	mut loads_five := []&Load{cap: 1}
	unsafe { loads_five.flags.set(.noslices) }
	defer {
		unsafe { loads_five.free() }
	}
	unsafe {
		loads_five << &l_owners[1]
	}

	if mut p := plan_dispatch(&ctx, loads_five, StorageState{
		capacity_kwh:         0.0
		soc_kwh:              0.0
		min_soc_kwh:          0.0
		max_soc_kwh:          0.0
		max_charge_kw:        0.0
		max_discharge_kw:     0.0
		charge_efficiency:    1.0
		discharge_efficiency: 1.0
		soc_uncertainty_kwh:  0.0
	}, &tariff, &gf_huge, GridConstraints{
		site_scope:           '/site/a'
		max_import_kw:        20.0
		max_export_kw:        10.0
		terminal_soc_min_kwh: 0.0
		sign_convention:      .positive_import_from_grid
		carbon_price_per_kg:  0.0
		max_lp_iterations:    1000
	}, as_of) {
		p.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_solver_failed
		errors.destroy_error(err)
	}
}

fn test_load_config_scale_invariant_required_kwh_bounds() ! {
	// Tiny inflexible_base load: required_kwh = 5e-7 is 5000x larger than 1e-10 and must be rejected.
	min_tiny := [1e-10]
	max_tiny := [1e-10]
	defer {
		unsafe {
			min_tiny.free()
			max_tiny.free()
		}
	}
	if mut l := new_load(LoadConfig{
		id:           1
		kind:         .inflexible_base
		min_kw:       min_tiny
		max_kw:       max_tiny
		required_kwh: 5e-7
		interval_sec: 3600
	}) {
		l.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	// Zero-power inflexible_base with non-zero required_kwh must be rejected.
	z_kw := [0.0]
	defer {
		unsafe { z_kw.free() }
	}
	if mut l := new_load(LoadConfig{
		id:           2
		kind:         .inflexible_base
		min_kw:       z_kw
		max_kw:       z_kw
		required_kwh: 1e-7
		interval_sec: 3600
	}) {
		l.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	// Tiny flexible_shiftable load: required_kwh = 5e-10 is 500x larger than max 1e-12 and must be rejected.
	flex_lo := [0.0]
	flex_hi := [1e-12]
	defer {
		unsafe {
			flex_lo.free()
			flex_hi.free()
		}
	}
	if mut l := new_load(LoadConfig{
		id:           3
		kind:         .flexible_shiftable
		min_kw:       flex_lo
		max_kw:       flex_hi
		required_kwh: 5e-10
		interval_sec: 3600
	}) {
		l.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	// Large-scale negative checks: tightening must not loosen checks above 1 kWh.
	kw_1e5 := [1e5]
	kw_1e10 := [1e10]
	kw_1e6_lo := [0.0]
	kw_1e6_hi := [1e6]
	kw_1e10_lo := [0.0]
	defer {
		unsafe {
			kw_1e5.free()
			kw_1e10.free()
			kw_1e6_lo.free()
			kw_1e6_hi.free()
			kw_1e10_lo.free()
		}
	}
	if mut l := new_load(LoadConfig{
		id:           10
		kind:         .inflexible_base
		min_kw:       kw_1e5
		max_kw:       kw_1e5
		required_kwh: 1e5 + 0.1
		interval_sec: 3600
	}) {
		l.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	if mut l := new_load(LoadConfig{
		id:           11
		kind:         .inflexible_base
		min_kw:       kw_1e10
		max_kw:       kw_1e10
		required_kwh: 1e10 + 5000.0
		interval_sec: 3600
	}) {
		l.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	if mut l := new_load(LoadConfig{
		id:           12
		kind:         .flexible_shiftable
		min_kw:       kw_1e6_lo
		max_kw:       kw_1e6_hi
		required_kwh: 1e6 + 1e-3
		interval_sec: 3600
	}) {
		l.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	if mut l := new_load(LoadConfig{
		id:           13
		kind:         .flexible_shiftable
		min_kw:       kw_1e10_lo
		max_kw:       kw_1e10
		required_kwh: 1e10 + 5.0
		interval_sec: 3600
	}) {
		l.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	// Large exact inflexible_base load over 96 x 1200s intervals (sum rounding > 1e-6) must succeed.
	mut big := []f64{len: 96, init: 1e10}
	defer {
		unsafe { big.free() }
	}
	exact_req := 96.0 * 1e10 / 3.0
	mut l_big := new_load(LoadConfig{
		id:           4
		kind:         .inflexible_base
		min_kw:       big
		max_kw:       big
		required_kwh: exact_req
		interval_sec: 1200
	})!
	defer {
		l_big.destroy()
	}
	assert l_big.is_valid()
}
