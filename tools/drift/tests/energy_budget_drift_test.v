module main

import base.context as bctx
import base.errors
import drift_v
import energy
import energy.budget
import math
import x.json2

fn default_budget_cfg() budget.BudgetConfig {
	return budget.BudgetConfig{
		limit:                   budget.EnergyLimit{
			period_ns:   60_000_000_000
			soft_joules: 50.0
			hard_joules: 100.0
		}
		enforcement:             .cooperative_accounting
		thermal_policy:          .ignore
		thermal_freshness:       .ignore
		thermal_max_age_ns:      0
		quality_floor:           budget.QualityFloor{
			policy:       .disabled
			min_score:    0.0
			require_pass: false
		}
		reservation_basis:       .expected
		max_active_reservations: 8
		clock_domain_id:         1
		initial_mono_ns:         1_000_000_000
	}
}

fn run_budget_case(mut ctx drift_v.DriftContext, case_id string) ! {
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
		'budget_unset_quality_floor' {
			base_cfg := default_budget_cfg()
			bad_cfg := budget.BudgetConfig{
				...base_cfg
				quality_floor: budget.QualityFloor{}
			}
			if mut b := budget.new_budget(bad_cfg) {
				b.destroy()
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'budget_acquire_settle_separation' {
			est_j := ctx.when_any(case_id, 'float_input')!.f64()
			meas_j := ctx.when_any(case_id, 'float_secondary')!.f64()
			mut b := budget.new_budget(default_budget_cfg())!
			defer {
				b.destroy()
			}
			bctx_bg := bctx.background()
			est := budget.new_estimate(est_j, est_j, 0.1, 1, .estimated)!
			mut res := b.acquire(&bctx_bg, est, 1.0, true, 1_000_000_000)!
			_ = b.settle(mut res, energy.new_energy_joules(meas_j)!, .direct_calibrated,
				1.0, true)!
			snap := b.snapshot()!
			float_out = snap.measured_joules
			float_sec = snap.reserved_estimated_joules
			bool_out = math.abs(snap.settled_estimated_joules - est_j) < 1e-9
				&& snap.active_reservations == 0
		}
		'budget_sub_uj_ceil' {
			est_j := ctx.when_any(case_id, 'float_input')!.f64()
			mut b := budget.new_budget(default_budget_cfg())!
			defer {
				b.destroy()
			}
			bctx_bg := bctx.background()
			est := budget.new_estimate(est_j, est_j, 0.1, 1, .estimated)!
			mut res := b.acquire(&bctx_bg, est, 1.0, true, 1_000_000_000)!
			int_out = i64(res.reserved_microjoules())
			b.release(mut res)!
		}
		'budget_overshoot_declared' {
			est_j := ctx.when_any(case_id, 'float_input')!.f64()
			meas_j := ctx.when_any(case_id, 'float_secondary')!.f64()
			mut b := budget.new_budget(default_budget_cfg())!
			defer {
				b.destroy()
			}
			bctx_bg := bctx.background()
			est := budget.new_estimate(est_j, est_j, 0.1, 1, .estimated)!
			mut res := b.acquire(&bctx_bg, est, 1.0, true, 1_000_000_000)!
			rep := b.settle(mut res, energy.new_energy_joules(meas_j)!, .direct_calibrated,
				1.0, true)!
			snap := b.snapshot()!
			float_out = rep.reservation_overshoot_joules
			bool_out = math.abs(snap.cumulative_overshoot_joules - (meas_j - est_j)) < 1e-9
		}
		'budget_hard_limit_atomic' {
			est_j := ctx.when_any(case_id, 'float_input')!.f64()
			mut b := budget.new_budget(default_budget_cfg())!
			defer {
				b.destroy()
			}
			bctx_bg := bctx.background()
			est := budget.new_estimate(est_j, est_j, 0.1, 1, .estimated)!
			if mut res := b.acquire(&bctx_bg, est, 1.0, true, 1_000_000_000) {
				res.close()
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			snap := b.snapshot()!
			int_out = i64(snap.active_reservations)
			bool_out = snap.reserved_estimated_uj == 0 && snap.measured_joules == 0.0
		}
		'budget_release_no_fake_measure' {
			est_j := ctx.when_any(case_id, 'float_input')!.f64()
			mut b := budget.new_budget(default_budget_cfg())!
			defer {
				b.destroy()
			}
			bctx_bg := bctx.background()
			est := budget.new_estimate(est_j, est_j, 0.1, 1, .estimated)!
			mut res := b.acquire(&bctx_bg, est, 1.0, true, 1_000_000_000)!
			b.release(mut res)!
			snap := b.snapshot()!
			float_out = snap.measured_joules
			int_out = i64(snap.active_reservations)
		}
		'budget_missing_thermal_atomic' {
			base_cfg := default_budget_cfg()
			cfg := budget.BudgetConfig{
				...base_cfg
				thermal_policy: .reject_critical
			}
			mut b := budget.new_budget(cfg)!
			defer {
				b.destroy()
			}
			bctx_bg := bctx.background()
			est := budget.new_estimate(10.0, 10.0, 0.1, 1, .estimated)!
			if mut res := b.acquire(&bctx_bg, est, 1.0, true, 1_000_000_000) {
				res.close()
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			snap := b.snapshot()!
			bool_out = snap.active_reservations == 0 && snap.reserved_estimated_uj == 0
		}
		'budget_stale_thermal_atomic' {
			base_cfg := default_budget_cfg()
			cfg := budget.BudgetConfig{
				...base_cfg
				thermal_policy:     .reject_critical
				thermal_freshness:  .require_fresh
				thermal_max_age_ns: 1_000_000_000
			}
			mut b := budget.new_budget(cfg)!
			defer {
				b.destroy()
			}
			b.update_thermal(budget.ThermalState{
				level:            .nominal
				observed_mono_ns: 1_000_000_000
				clock_domain_id:  1
			})!
			bctx_bg := bctx.background()
			est := budget.new_estimate(10.0, 10.0, 0.1, 1, .estimated)!
			if mut res := b.acquire(&bctx_bg, est, 1.0, true, 3_000_000_000) {
				res.close()
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			snap := b.snapshot()!
			bool_out = snap.active_reservations == 0 && snap.reserved_estimated_uj == 0
		}
		'budget_critical_thermal_atomic' {
			base_cfg := default_budget_cfg()
			cfg := budget.BudgetConfig{
				...base_cfg
				thermal_policy:     .reject_critical
				thermal_freshness:  .require_fresh
				thermal_max_age_ns: 1_000_000_000
			}
			mut b := budget.new_budget(cfg)!
			defer {
				b.destroy()
			}
			b.update_thermal(budget.ThermalState{
				level:            .critical
				observed_mono_ns: 1_000_000_000
				clock_domain_id:  1
			})!
			bctx_bg := bctx.background()
			est := budget.new_estimate(10.0, 10.0, 0.1, 1, .estimated)!
			if mut res := b.acquire(&bctx_bg, est, 1.0, true, 1_500_000_000) {
				res.close()
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			snap := b.snapshot()!
			bool_out = snap.active_reservations == 0 && snap.reserved_estimated_uj == 0
		}
		'budget_quality_floor_atomic' {
			q_score := ctx.when_any(case_id, 'float_input')!.f64()
			base_cfg := default_budget_cfg()
			cfg := budget.BudgetConfig{
				...base_cfg
				quality_floor: budget.QualityFloor{
					policy:       .enforce_floor
					min_score:    0.9
					require_pass: true
				}
			}
			mut b := budget.new_budget(cfg)!
			defer {
				b.destroy()
			}
			bctx_bg := bctx.background()
			est := budget.new_estimate(10.0, 10.0, 0.1, 1, .estimated)!
			if mut res := b.acquire(&bctx_bg, est, q_score, true, 1_000_000_000) {
				res.close()
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			snap := b.snapshot()!
			bool_out = snap.active_reservations == 0 && snap.reserved_estimated_uj == 0
		}
		'budget_reset_with_active_lease' {
			mut b := budget.new_budget(default_budget_cfg())!
			defer {
				b.destroy()
			}
			bctx_bg := bctx.background()
			est := budget.new_estimate(10.0, 10.0, 0.1, 1, .estimated)!
			mut res := b.acquire(&bctx_bg, est, 1.0, true, 1_000_000_000)!
			defer {
				res.close()
			}
			if _ := b.reset_period(2_000_000_000) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			int_out = i64(b.snapshot()!.active_reservations)
		}
		'budget_enforcement_honesty' {
			base_cfg := default_budget_cfg()
			cfg := budget.BudgetConfig{
				...base_cfg
				enforcement: .declared_external_cap
			}
			mut b := budget.new_budget(cfg)!
			defer {
				b.destroy()
			}
			bool_out = b.has_verified_hardware_enforcement()
			bool_sec = b.declares_external_enforcement()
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

fn test_energy_budget_contract() ! {
	cases := [
		'budget-unset-quality-floor-fails-closed',
		'budget-acquire-and-settle-separates-estimate-and-measure',
		'budget-sub-microjoule-estimate-rounds-up-to-1uj',
		'budget-overshoot-declared-explicitly',
		'budget-hard-limit-exceeded-atomic',
		'budget-release-returns-reservation-without-fake-measure',
		'budget-missing-thermal-observation-rejected-atomic',
		'budget-stale-thermal-rejected-atomic',
		'budget-critical-thermal-rejected-atomic',
		'budget-quality-floor-violation-rejected-atomic',
		'budget-reset-refused-with-active-reservation',
		'budget-enforcement-honesty-never-claims-verified-hw',
	]
	outcome := drift_v.run_drift_case(drift_v.RunOptions{
		contract: 'energy-budget'
		test:     'tools.drift.tests.energy_budget_drift_test#test_energy_budget_contract'
		cases:    cases
	}, fn (mut ctx drift_v.DriftContext) ! {
		for cid in ctx.cases {
			run_budget_case(mut ctx, cid)!
		}
	})!
	assert outcome == 'passed'
}
