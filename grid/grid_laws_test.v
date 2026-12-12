module grid

import base.clock
import base.context as bctx
import energy
import energy.carbon
import math
import observe
import security.capabilities

struct LawActuator {
mut:
	calls int
}

fn law_actuate_cb(plan &DispatchPlan, user_data voidptr) !u64 {
	_ = plan
	mut st := unsafe { &LawActuator(user_data) }
	st.calls++
	return 101
}

fn law_ts(sec i64) !clock.Timestamp {
	return clock.new_timestamp(sec, 0, 0, .utc_z, 9, .manual)
}

fn test_law_forward_simulation_power_balance_and_soc_dynamics() ! {
	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	t0 := law_ts(1700000000)!
	as_of := law_ts(1700000030)!

	l1_min := [4.0, 6.0, 4.0, 2.0]
	l1_max := [4.0, 6.0, 4.0, 2.0]
	l2_min := [0.0, 0.0, 0.0, 0.0]
	l2_max := [8.0, 8.0, 8.0, 8.0]
	t_imp := [0.10, 0.45, 0.35, 0.12]
	t_exp := [0.05, 0.10, 0.08, 0.05]
	gen := [3.0, 1.0, 2.0, 5.0]
	unc := [0.1, 0.1, 0.1, 0.1]
	carb := [50.0, 120.0, 90.0, 40.0]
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
		required_kwh: 16.0
		interval_sec: 3600
	})!
	l_owners << new_load(LoadConfig{
		id:           2
		kind:         .flexible_shiftable
		min_kw:       l2_min
		max_kw:       l2_max
		required_kwh: 12.0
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
	mut gf := new_grid_forecast(GridForecastConfig{
		region:                     carbon.Region{
			code:          'FR'
			boundary_kind: .country
		}
		accounting_method:          .marginal
		source_tag:                 'rte-v1'
		horizon_start:              t0
		interval_sec:               3600
		generation_kw:              gen
		generation_uncertainty_rel: unc
		carbon_gco2e_per_kwh:       carb
		issued_at:                  t0
		max_age_sec:                300
	})!
	defer {
		gf.destroy()
	}

	storage := StorageState{
		capacity_kwh:         20.0
		soc_kwh:              4.0
		min_soc_kwh:          2.0
		max_soc_kwh:          20.0
		max_charge_kw:        6.0
		max_discharge_kw:     6.0
		charge_efficiency:    0.9
		discharge_efficiency: 0.95
		soc_uncertainty_kwh:  0.1
	}
	constraints := GridConstraints{
		site_scope:                  '/site/law'
		max_import_kw:               25.0
		max_export_kw:               15.0
		terminal_soc_min_kwh:        3.0
		sign_convention:             .positive_import_from_grid
		carbon_price_per_kg:         0.05
		max_lp_iterations:           3000
		use_conservative_generation: true
	}

	mut loads := []&Load{cap: 2}
	unsafe { loads.flags.set(.noslices) }
	defer {
		unsafe { loads.free() }
	}
	unsafe {
		loads << &l_owners[0]
		loads << &l_owners[1]
	}

	mut plan := plan_dispatch(&ctx, loads, storage, &tariff, &gf, constraints, as_of)!
	defer {
		plan.destroy()
	}

	// Independent forward-simulation oracle
	dt_h := 1.0
	mut sim_soc := storage.soc_kwh
	for t := 0; t < plan.len(); t++ {
		iv := plan.interval_at(t) or {
			assert false
			return
		}
		eff_gen := gf.generation_kw[t] * (1.0 - gf.generation_uncertainty_rel[t])
		pb_err := math.abs(iv.grid_import_kw - iv.grid_export_kw + eff_gen + iv.discharge_kw -
			iv.charge_kw - iv.total_load_kw)
		assert pb_err <= 1e-6

		sim_soc = sim_soc + storage.charge_efficiency * iv.charge_kw * dt_h -
			(iv.discharge_kw * dt_h) / storage.discharge_efficiency
		assert math.abs(sim_soc - iv.soc_end_kwh) <= 1e-6
		assert iv.soc_end_kwh >= storage.min_soc_kwh - 1e-6
		assert iv.soc_end_kwh <= storage.max_soc_kwh + 1e-6
	}
	assert sim_soc >= constraints.terminal_soc_min_kwh - 1e-6
}

fn test_law_storage_cost_optimality_vs_zero_storage_baseline() ! {
	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	t0 := law_ts(1700000000)!
	as_of := law_ts(1700000010)!

	l_min := [2.0, 10.0]
	l_max := [2.0, 10.0]
	t_imp := [0.05, 0.50]
	t_exp := [0.02, 0.10]
	gen := [0.0, 0.0]
	unc := [0.0, 0.0]
	carb := [100.0, 100.0]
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
		required_kwh: 12.0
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
	mut gf := new_grid_forecast(GridForecastConfig{
		region:                     carbon.Region{
			code:          'US-CA'
			boundary_kind: .grid_zone
		}
		accounting_method:          .location_based
		source_tag:                 'caiso'
		horizon_start:              t0
		interval_sec:               3600
		generation_kw:              gen
		generation_uncertainty_rel: unc
		carbon_gco2e_per_kwh:       carb
		issued_at:                  t0
		max_age_sec:                300
	})!
	defer {
		gf.destroy()
	}
	constraints := GridConstraints{
		site_scope:           '/site/opt'
		max_import_kw:        20.0
		max_export_kw:        10.0
		terminal_soc_min_kwh: 0.0
		sign_convention:      .positive_import_from_grid
		carbon_price_per_kg:  0.0
		max_lp_iterations:    2000
	}
	mut loads := []&Load{cap: 1}
	unsafe { loads.flags.set(.noslices) }
	defer {
		unsafe { loads.free() }
	}
	unsafe {
		loads << &l_owners[0]
	}
	mut plan_zero := plan_dispatch(&ctx, loads, StorageState{
		capacity_kwh:         0.0
		soc_kwh:              0.0
		min_soc_kwh:          0.0
		max_soc_kwh:          0.0
		max_charge_kw:        0.0
		max_discharge_kw:     0.0
		charge_efficiency:    1.0
		discharge_efficiency: 1.0
	}, &tariff, &gf, constraints, as_of)!
	defer {
		plan_zero.destroy()
	}

	mut plan_bat := plan_dispatch(&ctx, loads, StorageState{
		capacity_kwh:         10.0
		soc_kwh:              0.0
		min_soc_kwh:          0.0
		max_soc_kwh:          10.0
		max_charge_kw:        10.0
		max_discharge_kw:     10.0
		charge_efficiency:    0.95
		discharge_efficiency: 0.95
	}, &tariff, &gf, constraints, as_of)!
	defer {
		plan_bat.destroy()
	}

	assert plan_bat.total_cost <= plan_zero.total_cost + 1e-9
	assert plan_bat.total_cost < plan_zero.total_cost - 1.0
}

fn test_law_simulation_only_and_zero_call_authorization() ! {
	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	t0 := law_ts(1700000000)!
	as_of := law_ts(1700000010)!

	l_min := [5.0]
	l_max := [5.0]
	t_imp := [0.20]
	t_exp := [0.05]
	gen := [0.0]
	unc := [0.0]
	carb := [150.0]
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
	mut gf := new_grid_forecast(GridForecastConfig{
		region:                     carbon.Region{
			code:          'GB'
			boundary_kind: .country
		}
		accounting_method:          .location_based
		source_tag:                 'ngeso'
		horizon_start:              t0
		interval_sec:               3600
		generation_kw:              gen
		generation_uncertainty_rel: unc
		carbon_gco2e_per_kwh:       carb
		issued_at:                  t0
		max_age_sec:                300
	})!
	defer {
		gf.destroy()
	}
	mut loads := []&Load{cap: 1}
	unsafe { loads.flags.set(.noslices) }
	defer {
		unsafe { loads.free() }
	}
	unsafe {
		loads << &l_owners[0]
	}
	mut plan := plan_dispatch(&ctx, loads, StorageState{
		capacity_kwh:         0.0
		soc_kwh:              0.0
		min_soc_kwh:          0.0
		max_soc_kwh:          0.0
		max_charge_kw:        0.0
		max_discharge_kw:     0.0
		charge_efficiency:    1.0
		discharge_efficiency: 1.0
	}, &tariff, &gf, GridConstraints{
		site_scope:           '/site/law-auth'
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
	assert plan.is_simulated_only

	mut mc := clock.new_manual_clock(t0, 0)!
	defer {
		mc.destroy()
	}
	clk := observe.manual_clock_ref(mc)!
	mut reg := capabilities.new_registry(capabilities.RegistryConfig{
		max_capabilities:     8
		max_delegation_depth: 2
		clock:                clk
	})!
	defer {
		reg.destroy()
	}
	tok := reg.issue_root(capabilities.CapabilitySpec{
		scope:           '/site/law-auth'
		tenant_id:       'ops'
		rights:          capabilities.right_exec
		expires_at_unix: 1700005000
	})!
	mut stub := LawActuator{}
	mut auth := new_dispatch_authority(DispatchAuthorityConfig{
		site_scope:       '/site/law-auth'
		authority:        &reg
		max_plan_age_sec: 120
		actuate_fn:       law_actuate_cb
		user_data:        voidptr(&stub)
	})!
	defer {
		auth.destroy()
	}

	permit := authorize_dispatch(&auth, &plan, mut reg, tok, as_of)!
	assert permit.is_valid()
	assert stub.calls == 0
	receipt := run_dispatch(mut auth, &plan, permit, mut reg, as_of)!
	assert receipt.authorized_scope_tag.equals(energy.new_tag('/site/law-auth')!)
	assert stub.calls == 1
}
