module main

import base.clock
import base.context as bctx
import base.errors
import drift_v
import energy.carbon
import energy.grid
import flow.telemetry
import kernels.units
import math
import observe
import security.capabilities
import x.json2

struct DriftGridActuator {
mut:
	calls   int
	next_id u64 = 77
}

fn drift_grid_actuate_cb(plan &grid.DispatchPlan, user_data voidptr) !u64 {
	_ = plan
	mut st := unsafe { &DriftGridActuator(user_data) }
	st.calls++
	return st.next_id
}

fn grid_ts(sec i64) !clock.Timestamp {
	return clock.new_timestamp(sec, 0, 0, .utc_z, 9, .manual)
}

fn make_grid_registry(now_sec i64) !(clock.ManualClock, capabilities.CapabilityRegistry) {
	ts := grid_ts(now_sec)!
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

fn make_grid_plan(site_scope string, as_of_sec i64) !grid.DispatchPlan {
	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	t0 := grid_ts(1700000000)!
	as_of := grid_ts(as_of_sec)!
	mut l1 := grid.new_load(grid.LoadConfig{
		id:           1
		kind:         .flexible_shiftable
		min_kw:       [0.0, 0.0]
		max_kw:       [10.0, 10.0]
		required_kwh: 10.0
		interval_sec: 3600
	})!
	defer {
		l1.destroy()
	}
	mut tariff := grid.new_tariff(grid.TariffConfig{
		version:              1
		interval_sec:         3600
		import_price_per_kwh: [0.10, 0.50]
		export_price_per_kwh: [0.05, 0.10]
	})!
	defer {
		tariff.destroy()
	}
	mut gf := grid.new_grid_forecast(grid.GridForecastConfig{
		region:                     carbon.Region{
			code:          'DE-LU'
			boundary_kind: .grid_zone
		}
		accounting_method:          .location_based
		source_tag:                 'entsoe'
		horizon_start:              t0
		interval_sec:               3600
		generation_kw:              [0.0, 0.0]
		generation_uncertainty_rel: [0.0, 0.0]
		carbon_gco2e_per_kwh:       [200.0, 200.0]
		issued_at:                  t0
		max_age_sec:                300
	})!
	defer {
		gf.destroy()
	}
	mut loads := []&grid.Load{cap: 1}
	unsafe { loads.flags.set(.noslices) }
	defer {
		unsafe { loads.free() }
	}
	loads << &l1
	return grid.plan_dispatch(&ctx, loads, grid.StorageState{
		capacity_kwh:         10.0
		soc_kwh:              0.0
		min_soc_kwh:          0.0
		max_soc_kwh:          10.0
		max_charge_kw:        10.0
		max_discharge_kw:     10.0
		charge_efficiency:    1.0
		discharge_efficiency: 1.0
	}, &tariff, &gf, grid.GridConstraints{
		site_scope:           site_scope
		max_import_kw:        25.0
		max_export_kw:        10.0
		terminal_soc_min_kwh: 0.0
		sign_convention:      .positive_import_from_grid
		carbon_price_per_kg:  0.0
		max_lp_iterations:    2000
	}, as_of)
}

fn run_grid_case(mut ctx drift_v.DriftContext, case_id string) ! {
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

	match op {
		'grid_unset_sign_convention' {
			ts := grid_ts(1700000000)!
			smp := telemetry.new_sample(1, 0, 1, ts, units.new_quantity(1000.0, units.unit_watt())!,
				.good)!
			if _ := grid.new_meter_reading(smp, .unset, 0.01, .good_only) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'grid_meter_bad_quality' {
			ts := grid_ts(1700000000)!
			smp := telemetry.new_sample(1, 0, 1, ts, units.new_quantity(1000.0, units.unit_watt())!,
				.bad)!
			if _ := grid.new_meter_reading(smp, .positive_import_from_grid, 0.01, .good_and_uncertain) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'grid_storage_invalid' {
			st := grid.StorageState{
				capacity_kwh:         0.0
				soc_kwh:              0.0
				min_soc_kwh:          0.0
				max_soc_kwh:          0.0
				max_charge_kw:        5.0
				max_discharge_kw:     0.0
				charge_efficiency:    1.0
				discharge_efficiency: 1.0
			}
			if _ := st.validate() {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'grid_dispatch_power_balance' {
			mut plan := make_grid_plan('/site/a', 1700000010)!
			defer {
				plan.destroy()
			}
			int_out = i64(plan.len())
			int_sec = i64(plan.load_allocation_count())
			bool_out = plan.is_simulated_only && plan.max_power_balance_residual_kw <= 1e-6
			mut total_alloc_kwh := 0.0
			for idx := 0; idx < plan.load_allocation_count(); idx++ {
				al := plan.load_allocation_at(idx) or {
					return error('missing load allocation')
				}
				total_alloc_kwh += al.power_kw
			}
			bool_sec = math.abs(total_alloc_kwh - 10.0) <= 1e-6
		}
		'grid_dispatch_tariff_arbitrage' {
			mut b_ctx := bctx.background()
			defer {
				b_ctx.destroy()
			}
			t0 := grid_ts(1700000000)!
			as_of := grid_ts(1700000010)!
			mut l1 := grid.new_load(grid.LoadConfig{
				id:           1
				kind:         .inflexible_base
				min_kw:       [2.0, 10.0]
				max_kw:       [2.0, 10.0]
				required_kwh: 12.0
				interval_sec: 3600
			})!
			defer {
				l1.destroy()
			}
			mut tariff := grid.new_tariff(grid.TariffConfig{
				version:              1
				interval_sec:         3600
				import_price_per_kwh: [0.05, 0.50]
				export_price_per_kwh: [0.02, 0.10]
			})!
			defer {
				tariff.destroy()
			}
			mut gf := grid.new_grid_forecast(grid.GridForecastConfig{
				region:                     carbon.Region{
					code:          'DE-LU'
					boundary_kind: .grid_zone
				}
				accounting_method:          .location_based
				source_tag:                 'entsoe'
				horizon_start:              t0
				interval_sec:               3600
				generation_kw:              [0.0, 0.0]
				generation_uncertainty_rel: [0.0, 0.0]
				carbon_gco2e_per_kwh:       [200.0, 200.0]
				issued_at:                  t0
				max_age_sec:                300
			})!
			defer {
				gf.destroy()
			}
			mut loads := []&grid.Load{cap: 1}
			unsafe { loads.flags.set(.noslices) }
			defer {
				unsafe { loads.free() }
			}
			loads << &l1
			constraints := grid.GridConstraints{
				site_scope:           '/site/a'
				max_import_kw:        25.0
				max_export_kw:        10.0
				terminal_soc_min_kwh: 0.0
				sign_convention:      .positive_import_from_grid
				carbon_price_per_kg:  0.0
				max_lp_iterations:    2000
			}
			mut p_zero := grid.plan_dispatch(&b_ctx, loads, grid.StorageState{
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
				p_zero.destroy()
			}
			mut p_bat := grid.plan_dispatch(&b_ctx, loads, grid.StorageState{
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
				p_bat.destroy()
			}
			bool_out = p_bat.total_cost < p_zero.total_cost - 1e-6
			bool_sec = p_bat.is_simulated_only
		}
		'grid_dispatch_infeasible_import' {
			mut b_ctx := bctx.background()
			defer {
				b_ctx.destroy()
			}
			t0 := grid_ts(1700000000)!
			mut l1 := grid.new_load(grid.LoadConfig{
				id:           1
				kind:         .inflexible_base
				min_kw:       [15.0]
				max_kw:       [15.0]
				required_kwh: 15.0
				interval_sec: 3600
			})!
			defer {
				l1.destroy()
			}
			mut tariff := grid.new_tariff(grid.TariffConfig{
				version:              1
				interval_sec:         3600
				import_price_per_kwh: [0.10]
				export_price_per_kwh: [0.05]
			})!
			defer {
				tariff.destroy()
			}
			mut gf := grid.new_grid_forecast(grid.GridForecastConfig{
				region:                     carbon.Region{
					code:          'DE-LU'
					boundary_kind: .grid_zone
				}
				accounting_method:          .location_based
				source_tag:                 'entsoe'
				horizon_start:              t0
				interval_sec:               3600
				generation_kw:              [0.0]
				generation_uncertainty_rel: [0.0]
				carbon_gco2e_per_kwh:       [200.0]
				issued_at:                  t0
				max_age_sec:                300
			})!
			defer {
				gf.destroy()
			}
			mut loads := []&grid.Load{cap: 1}
			unsafe { loads.flags.set(.noslices) }
			defer {
				unsafe { loads.free() }
			}
			loads << &l1
			if mut p := grid.plan_dispatch(&b_ctx, loads, grid.StorageState{
				capacity_kwh:         0.0
				soc_kwh:              0.0
				min_soc_kwh:          0.0
				max_soc_kwh:          0.0
				max_charge_kw:        0.0
				max_discharge_kw:     0.0
				charge_efficiency:    1.0
				discharge_efficiency: 1.0
			}, &tariff, &gf, grid.GridConstraints{
				site_scope:           '/site/a'
				max_import_kw:        5.0
				max_export_kw:        0.0
				terminal_soc_min_kwh: 0.0
				sign_convention:      .positive_import_from_grid
				carbon_price_per_kg:  0.0
				max_lp_iterations:    1000
			}, t0) {
				p.destroy()
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'grid_dispatch_stale_forecast' {
			mut b_ctx := bctx.background()
			defer {
				b_ctx.destroy()
			}
			t0 := grid_ts(1700000000)!
			stale := grid_ts(1700001000)!
			mut l1 := grid.new_load(grid.LoadConfig{
				id:           1
				kind:         .inflexible_base
				min_kw:       [5.0]
				max_kw:       [5.0]
				required_kwh: 5.0
				interval_sec: 3600
			})!
			defer {
				l1.destroy()
			}
			mut tariff := grid.new_tariff(grid.TariffConfig{
				version:              1
				interval_sec:         3600
				import_price_per_kwh: [0.10]
				export_price_per_kwh: [0.05]
			})!
			defer {
				tariff.destroy()
			}
			mut gf := grid.new_grid_forecast(grid.GridForecastConfig{
				region:                     carbon.Region{
					code:          'DE-LU'
					boundary_kind: .grid_zone
				}
				accounting_method:          .location_based
				source_tag:                 'entsoe'
				horizon_start:              t0
				interval_sec:               3600
				generation_kw:              [0.0]
				generation_uncertainty_rel: [0.0]
				carbon_gco2e_per_kwh:       [200.0]
				issued_at:                  t0
				max_age_sec:                300
			})!
			defer {
				gf.destroy()
			}
			mut loads := []&grid.Load{cap: 1}
			unsafe { loads.flags.set(.noslices) }
			defer {
				unsafe { loads.free() }
			}
			loads << &l1
			if mut p := grid.plan_dispatch(&b_ctx, loads, grid.StorageState{
				capacity_kwh:         0.0
				soc_kwh:              0.0
				min_soc_kwh:          0.0
				max_soc_kwh:          0.0
				max_charge_kw:        0.0
				max_discharge_kw:     0.0
				charge_efficiency:    1.0
				discharge_efficiency: 1.0
			}, &tariff, &gf, grid.GridConstraints{
				site_scope:           '/site/a'
				max_import_kw:        20.0
				max_export_kw:        10.0
				terminal_soc_min_kwh: 0.0
				sign_convention:      .positive_import_from_grid
				carbon_price_per_kg:  0.0
				max_lp_iterations:    1000
			}, stale) {
				p.destroy()
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'grid_authorize_no_effect' {
			mut plan := make_grid_plan('/site/a', 1700000010)!
			defer {
				plan.destroy()
			}
			mut mc, mut reg := make_grid_registry(1700000000)!
			defer {
				reg.destroy()
				mc.destroy()
			}
			tok := reg.issue_root(capabilities.CapabilitySpec{
				scope:           '/site/a'
				tenant_id:       'ops'
				rights:          capabilities.right_exec
				expires_at_unix: 1700005000
			})!
			mut stub := DriftGridActuator{}
			mut auth := grid.new_dispatch_authority(grid.DispatchAuthorityConfig{
				site_scope:       '/site/a'
				authority:        &reg
				max_plan_age_sec: 120
				actuate_fn:       drift_grid_actuate_cb
				user_data:        voidptr(&stub)
			})!
			defer {
				auth.destroy()
			}
			permit := grid.authorize_dispatch(&auth, &plan, mut reg, tok, grid_ts(1700000020)!)!
			int_out = i64(stub.calls)
			bool_out = permit.is_valid()
		}
		'grid_authorize_wrong_scope' {
			mut plan := make_grid_plan('/site/a', 1700000010)!
			defer {
				plan.destroy()
			}
			mut mc, mut reg := make_grid_registry(1700000000)!
			defer {
				reg.destroy()
				mc.destroy()
			}
			tok := reg.issue_root(capabilities.CapabilitySpec{
				scope:           '/site/b'
				tenant_id:       'ops'
				rights:          capabilities.right_exec
				expires_at_unix: 1700005000
			})!
			mut stub := DriftGridActuator{}
			mut auth := grid.new_dispatch_authority(grid.DispatchAuthorityConfig{
				site_scope:       '/site/a'
				authority:        &reg
				max_plan_age_sec: 120
				actuate_fn:       drift_grid_actuate_cb
				user_data:        voidptr(&stub)
			})!
			defer {
				auth.destroy()
			}
			if _ := grid.authorize_dispatch(&auth, &plan, mut reg, tok, grid_ts(1700000020)!) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			int_out = i64(stub.calls)
		}
		'grid_authorize_wrong_authority' {
			mut plan := make_grid_plan('/site/a', 1700000010)!
			defer {
				plan.destroy()
			}
			mut mc1, mut reg1 := make_grid_registry(1700000000)!
			defer {
				reg1.destroy()
				mc1.destroy()
			}
			mut mc2, mut reg2 := make_grid_registry(1700000000)!
			defer {
				reg2.destroy()
				mc2.destroy()
			}
			tok2 := reg2.issue_root(capabilities.CapabilitySpec{
				scope:           '/site/a'
				tenant_id:       'ops'
				rights:          capabilities.right_exec
				expires_at_unix: 1700005000
			})!
			mut stub := DriftGridActuator{}
			mut auth := grid.new_dispatch_authority(grid.DispatchAuthorityConfig{
				site_scope:       '/site/a'
				authority:        &reg1
				max_plan_age_sec: 120
				actuate_fn:       drift_grid_actuate_cb
				user_data:        voidptr(&stub)
			})!
			defer {
				auth.destroy()
			}
			if _ := grid.authorize_dispatch(&auth, &plan, mut reg2, tok2, grid_ts(1700000020)!) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			int_out = i64(stub.calls)
		}
		'grid_authorize_stale_plan' {
			mut plan := make_grid_plan('/site/a', 1700000010)!
			defer {
				plan.destroy()
			}
			mut mc, mut reg := make_grid_registry(1700000000)!
			defer {
				reg.destroy()
				mc.destroy()
			}
			tok := reg.issue_root(capabilities.CapabilitySpec{
				scope:           '/site/a'
				tenant_id:       'ops'
				rights:          capabilities.right_exec
				expires_at_unix: 1700005000
			})!
			mut stub := DriftGridActuator{}
			mut auth := grid.new_dispatch_authority(grid.DispatchAuthorityConfig{
				site_scope:       '/site/a'
				authority:        &reg
				max_plan_age_sec: 60
				actuate_fn:       drift_grid_actuate_cb
				user_data:        voidptr(&stub)
			})!
			defer {
				auth.destroy()
			}
			if _ := grid.authorize_dispatch(&auth, &plan, mut reg, tok, grid_ts(1700000100)!) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			int_out = i64(stub.calls)
		}
		'grid_run_dispatch_allowed' {
			mut plan := make_grid_plan('/site/a', 1700000010)!
			defer {
				plan.destroy()
			}
			mut mc, mut reg := make_grid_registry(1700000000)!
			defer {
				reg.destroy()
				mc.destroy()
			}
			tok := reg.issue_root(capabilities.CapabilitySpec{
				scope:           '/site/a'
				tenant_id:       'ops'
				rights:          capabilities.right_exec
				expires_at_unix: 1700005000
			})!
			mut stub := DriftGridActuator{}
			mut auth := grid.new_dispatch_authority(grid.DispatchAuthorityConfig{
				site_scope:       '/site/a'
				authority:        &reg
				max_plan_age_sec: 120
				actuate_fn:       drift_grid_actuate_cb
				user_data:        voidptr(&stub)
			})!
			defer {
				auth.destroy()
			}
			as_of := grid_ts(1700000020)!
			permit := grid.authorize_dispatch(&auth, &plan, mut reg, tok, as_of)!
			receipt := grid.run_dispatch(mut auth, &plan, permit, mut reg, as_of)!
			int_out = i64(receipt.actuation_ref)
			int_sec = i64(stub.calls)
			bool_out = receipt.authorized_scope_tag.equals(plan.site_scope_tag)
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

fn test_energy_grid_contract() ! {
	cases := [
		'grid-unset-sign-convention-fails-closed',
		'grid-meter-reading-bad-quality-rejected',
		'grid-storage-invalid-soc-or-zero-cap-rate-rejected',
		'grid-dispatch-lp-power-balance-and-per-load-allocation',
		'grid-dispatch-lp-arbitrages-tariff-with-lower-cost',
		'grid-dispatch-infeasible-import-cap-rejected',
		'grid-dispatch-stale-forecast-rejected',
		'grid-authorize-dispatch-produces-permit-without-actuating',
		'grid-authorize-dispatch-rejects-wrong-scope-token',
		'grid-authorize-dispatch-rejects-wrong-authority',
		'grid-authorize-dispatch-rejects-stale-plan',
		'grid-run-dispatch-executes-with-valid-permit',
	]
	outcome := drift_v.run_drift_case(drift_v.RunOptions{
		contract: 'energy-grid'
		test:     'tools.drift.tests.energy_grid_drift_test#test_energy_grid_contract'
		cases:    cases
	}, fn (mut ctx drift_v.DriftContext) ! {
		for cid in ctx.cases {
			run_grid_case(mut ctx, cid)!
		}
	})!
	assert outcome == 'passed'
}
