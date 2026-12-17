module budget

import base.context as bctx
import base.errors
import energy
import math

fn make_valid_config() BudgetConfig {
	return BudgetConfig{
		limit:                   EnergyLimit{
			period_ns:   60_000_000_000
			soft_joules: 50.0
			hard_joules: 100.0
		}
		enforcement:             .cooperative_accounting
		thermal_policy:          .ignore
		thermal_freshness:       .ignore
		thermal_max_age_ns:      0
		quality_floor:           QualityFloor{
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

fn make_est(expected f64, upper f64) !Estimate {
	return new_estimate(expected, upper, 0.1, 1, .estimated)
}

fn expect_err_code(res_err IError, expected_code int) {
	assert errors.code_of(res_err) == expected_code
	errors.destroy_error(res_err)
}

fn test_config_and_value_validation_fail_closed() {
	if mut b := new_budget(BudgetConfig{}) {
		b.destroy()
		assert false
	} else {
		expect_err_code(err, err_invalid_config)
	}

	mut cfg := make_valid_config()
	cfg = BudgetConfig{
		...cfg
		quality_floor: QualityFloor{}
	}
	if mut b := new_budget(cfg) {
		b.destroy()
		assert false
	} else {
		expect_err_code(err, err_invalid_config)
	}

	cfg = make_valid_config()
	cfg = BudgetConfig{
		...cfg
		thermal_freshness:  .require_fresh
		thermal_max_age_ns: 0
	}
	if mut b := new_budget(cfg) {
		b.destroy()
		assert false
	} else {
		expect_err_code(err, err_invalid_config)
	}

	cfg = make_valid_config()
	cfg = BudgetConfig{
		...cfg
		thermal_freshness:  .ignore
		thermal_max_age_ns: 100
	}
	if mut b := new_budget(cfg) {
		b.destroy()
		assert false
	} else {
		expect_err_code(err, err_invalid_config)
	}

	cfg = make_valid_config()
	cfg = BudgetConfig{
		...cfg
		quality_floor: QualityFloor{
			policy:       .disabled
			min_score:    0.5
			require_pass: false
		}
	}
	if mut b := new_budget(cfg) {
		b.destroy()
		assert false
	} else {
		expect_err_code(err, err_invalid_config)
	}

	cfg = make_valid_config()
	cfg = BudgetConfig{
		...cfg
		limit: EnergyLimit{
			period_ns:   1000
			soft_joules: 120.0
			hard_joules: 100.0
		}
	}
	if mut b := new_budget(cfg) {
		b.destroy()
		assert false
	} else {
		expect_err_code(err, err_invalid_config)
	}

	if _ := new_estimate(1.0, 2.0, 0.1, 1, .unavailable) {
		assert false
	} else {
		expect_err_code(err, err_invalid_input)
	}
	if _ := new_estimate(1.0, 2.0, 0.1, 1, .measured) {
		assert false
	} else {
		expect_err_code(err, err_invalid_input)
	}
	if _ := new_estimate(0.0, 2.0, 0.1, 1, .estimated) {
		assert false
	} else {
		expect_err_code(err, err_invalid_input)
	}
	if _ := new_estimate(3.0, 2.0, 0.1, 1, .estimated) {
		assert false
	} else {
		expect_err_code(err, err_invalid_input)
	}
}

fn test_microjoule_quantization_ceil_and_floor() ! {
	assert joules_to_uj_ceil(1e-9)! == u64(1)
	assert joules_to_uj_ceil(1e-6)! == u64(1)
	assert joules_to_uj_ceil(1.000001e-6)! == u64(2)
	assert joules_to_uj_floor(0.0)! == u64(0)
	assert joules_to_uj_floor(1.999e-6)! == u64(1)
	assert joules_to_uj_floor(2.0e-6)! == u64(2)

	if _ := joules_to_uj_ceil(0.0) {
		assert false
	} else {
		expect_err_code(err, err_invalid_input)
	}
	if _ := joules_to_uj_ceil(-1.0) {
		assert false
	} else {
		expect_err_code(err, err_invalid_input)
	}
	if _ := joules_to_uj_ceil(math.nan()) {
		assert false
	} else {
		expect_err_code(err, err_invalid_input)
	}
	if _ := joules_to_uj_floor(-1e-9) {
		assert false
	} else {
		expect_err_code(err, err_invalid_input)
	}
}

fn test_uninitialized_budget_fails_closed() ! {
	mut uninit := EnergyBudget{}
	assert !uninit.is_valid()
	assert !uninit.declares_external_enforcement()
	assert !uninit.has_verified_hardware_enforcement()
	if _ := uninit.snapshot() {
		assert false
	} else {
		expect_err_code(err, err_uninitialized)
	}
	if _ := uninit.reset_period(100) {
		assert false
	} else {
		expect_err_code(err, err_uninitialized)
	}
	ctx := bctx.background()
	est := make_est(1.0, 2.0)!
	if mut r := uninit.acquire(&ctx, est, 1.0, true, 100) {
		r.close()
		assert false
	} else {
		expect_err_code(err, err_uninitialized)
	}
}

fn test_acquire_settle_overshoot_and_release_lifecycle() ! {
	mut b := new_budget(make_valid_config())!
	defer {
		b.destroy()
	}
	ctx := bctx.background()
	est := make_est(20.0, 30.0)!

	mut r1 := b.acquire(&ctx, est, 0.95, true, 1_000_000_000)!
	assert r1.is_active()
	assert r1.reserved_microjoules() == u64(20_000_000)
	assert math.abs(r1.reserved_joules() - 20.0) < 1e-9
	assert r1.model_id() == 1

	// Reject .unset and .unavailable quality atomically without closing r1.
	if _ := b.settle(mut r1, energy.new_energy_joules(18.0)!, .unset, 0.95, true) {
		assert false
	} else {
		expect_err_code(err, err_invalid_input)
	}
	if _ := b.settle(mut r1, energy.new_energy_joules(18.0)!, .unavailable, 0.95, true) {
		assert false
	} else {
		expect_err_code(err, err_invalid_input)
	}
	assert r1.is_active()

	// Settle r1 with overshoot (35 J > 20 J reserved).
	rep1 := b.settle(mut r1, energy.new_energy_joules(35.0)!, .direct_calibrated, 0.95,
		true)!
	assert !r1.is_active()
	assert math.abs(rep1.reservation_overshoot_joules - 15.0) < 1e-9
	assert math.abs(rep1.period_hard_overshoot_joules - 0.0) < 1e-9
	assert !rep1.soft_limit_exceeded
	assert !rep1.hard_limit_exceeded
	assert rep1.quality_floor_met
	assert !rep1.should_stop

	// Double settle & release-after-settle must fail with err_reservation_mismatch.
	if _ := b.settle(mut r1, energy.new_energy_joules(1.0)!, .direct_calibrated, 1.0,
		true) {
		assert false
	} else {
		expect_err_code(err, err_reservation_mismatch)
	}
	if _ := b.release(mut r1) {
		assert false
	} else {
		expect_err_code(err, err_reservation_mismatch)
	}

	// Acquire r2 and release without measured energy.
	mut r2 := b.acquire(&ctx, est, 0.95, true, 1_000_000_000)!
	b.release(mut r2)!
	assert !r2.is_active()
	snap := b.snapshot()!
	assert math.abs(snap.measured_joules - 35.0) < 1e-9
	assert math.abs(snap.settled_estimated_joules - 20.0) < 1e-9
	assert math.abs(snap.cumulative_overshoot_joules - 15.0) < 1e-9
	assert snap.active_reservations == 0
	assert snap.reserved_estimated_uj == 0
}

fn test_cross_budget_rejection_and_atomic_hard_limit() ! {
	mut b1 := new_budget(make_valid_config())!
	defer {
		b1.destroy()
	}
	mut b2 := new_budget(make_valid_config())!
	defer {
		b2.destroy()
	}
	ctx := bctx.background()
	est := make_est(60.0, 60.0)!
	mut r1 := b1.acquire(&ctx, est, 1.0, true, 1_000_000_000)!

	// Cross-budget settle/release must fail without consuming r1.
	if _ := b2.settle(mut r1, energy.new_energy_joules(10.0)!, .direct_calibrated, 1.0,
		true) {
		assert false
	} else {
		expect_err_code(err, err_reservation_mismatch)
	}
	if _ := b2.release(mut r1) {
		assert false
	} else {
		expect_err_code(err, err_reservation_mismatch)
	}
	assert r1.is_active()

	// Exceeding remaining 40 J hard limit on b1 fails atomically.
	if mut r_bad := b1.acquire(&ctx, est, 1.0, true, 1_000_000_000) {
		r_bad.close()
		assert false
	} else {
		expect_err_code(err, err_limit_exceeded)
	}
	snap := b1.snapshot()!
	assert snap.active_reservations == 1
	assert snap.reserved_estimated_uj == u64(60_000_000)

	b1.release(mut r1)!
}

fn test_close_drains_existing_and_destroy_with_open_reservation_no_leak() ! {
	mut b := new_budget(make_valid_config())!
	ctx := bctx.background()
	est := make_est(10.0, 10.0)!
	mut r1 := b.acquire(&ctx, est, 1.0, true, 1_000_000_000)!
	mut r2 := b.acquire(&ctx, est, 1.0, true, 1_000_000_000)!
	b.close()

	// New acquisitions rejected after close().
	if mut r3 := b.acquire(&ctx, est, 1.0, true, 1_000_000_000) {
		r3.close()
		assert false
	} else {
		expect_err_code(err, err_closed)
	}

	// Existing reservations still settle/release cleanly after close().
	_ = b.settle(mut r1, energy.new_energy_joules(9.0)!, .direct_calibrated, 1.0, true)!
	// Destroy b while r2 is still open, then close r2 afterwards: must not leak under LSan.
	b.destroy()
	b.destroy()
	assert r2.is_active()
	r2.close()
	r2.close()
	assert !r2.is_active()
}

fn test_context_cancellation_and_deadline() ! {
	mut b := new_budget(make_valid_config())!
	defer {
		b.destroy()
	}
	mut root := bctx.background()
	mut c_ctx, mut cancel := bctx.with_cancel(mut root, bctx.ContextOptions{
		max_callbacks: 1
		max_children:  1
	})!
	defer {
		c_ctx.destroy()
		cancel.close()
	}
	cancel.cancel()
	est := make_est(5.0, 5.0)!
	if mut r := b.acquire(&c_ctx, est, 1.0, true, 1_000_000_000) {
		r.close()
		assert false
	} else {
		expect_err_code(err, err_canceled)
	}

	mut dl_ctx, mut dl_cancel := bctx.with_deadline(mut root, u64(1), bctx.ContextOptions{
		max_callbacks: 1
		max_children:  1
	})!
	defer {
		dl_ctx.destroy()
		dl_cancel.close()
	}
	if mut r := b.acquire(&dl_ctx, est, 1.0, true, 1_000_000_000) {
		r.close()
		assert false
	} else {
		expect_err_code(err, err_deadline_exceeded)
	}
}

fn test_thermal_matrix_and_quality_floor_and_reset() ! {
	mut cfg := make_valid_config()
	cfg = BudgetConfig{
		...cfg
		thermal_policy:     .reject_throttled_or_worse
		thermal_freshness:  .require_fresh
		thermal_max_age_ns: 1_000_000_000
		quality_floor:      QualityFloor{
			policy:       .enforce_floor
			min_score:    0.85
			require_pass: true
		}
		reservation_basis:  .upper_bound
	}
	mut b := new_budget(cfg)!
	defer {
		b.destroy()
	}
	ctx := bctx.background()
	est := make_est(5.0, 12.0)!

	// Missing thermal rejected.
	if mut r := b.acquire(&ctx, est, 0.9, true, 2_000_000_000) {
		r.close()
		assert false
	} else {
		expect_err_code(err, err_thermal_rejected)
	}

	// Wrong clock domain rejected on update_thermal.
	if _ := b.update_thermal(ThermalState{
		level:            .nominal
		observed_mono_ns: 2_000_000_000
		clock_domain_id:  2
	}) {
		assert false
	} else {
		expect_err_code(err, err_clock_domain_mismatch)
	}

	// Unknown thermal rejected.
	b.update_thermal(ThermalState{
		level:            .unknown
		observed_mono_ns: 2_000_000_000
		clock_domain_id:  1
	})!
	if mut r := b.acquire(&ctx, est, 0.9, true, 2_500_000_000) {
		r.close()
		assert false
	} else {
		expect_err_code(err, err_thermal_rejected)
	}

	// Throttled rejected under reject_throttled_or_worse.
	b.update_thermal(ThermalState{
		level:            .throttled
		observed_mono_ns: 2_000_000_000
		clock_domain_id:  1
	})!
	if mut r := b.acquire(&ctx, est, 0.9, true, 2_500_000_000) {
		r.close()
		assert false
	} else {
		expect_err_code(err, err_thermal_rejected)
	}

	// Warm allowed when fresh, but future-dated / stale rejected.
	b.update_thermal(ThermalState{
		level:            .warm
		observed_mono_ns: 2_000_000_000
		clock_domain_id:  1
	})!
	if mut r := b.acquire(&ctx, est, 0.9, true, 1_500_000_000) {
		r.close()
		assert false
	} else {
		expect_err_code(err, err_thermal_stale)
	}
	if mut r := b.acquire(&ctx, est, 0.9, true, 3_000_000_001) {
		r.close()
		assert false
	} else {
		expect_err_code(err, err_thermal_stale)
	}

	// Quality floor check (low score or !passed).
	if mut r := b.acquire(&ctx, est, 0.80, true, 2_500_000_000) {
		r.close()
		assert false
	} else {
		expect_err_code(err, err_quality_floor_violated)
	}
	if mut r := b.acquire(&ctx, est, 0.95, false, 2_500_000_000) {
		r.close()
		assert false
	} else {
		expect_err_code(err, err_quality_floor_violated)
	}

	// Valid acquire uses upper_bound_joules (12.0 J).
	mut res := b.acquire(&ctx, est, 0.95, true, 2_500_000_000)!
	assert res.reserved_microjoules() == u64(12_000_000)

	// Reset rejected while active.
	if _ := b.reset_period(3_000_000_000) {
		assert false
	} else {
		expect_err_code(err, err_active_reservations)
	}

	_ = b.settle(mut res, energy.new_energy_joules(11.0)!, .direct_calibrated, 0.95, true)!
	if _ := b.reset_period(500_000_000) {
		assert false
	} else {
		expect_err_code(err, err_invalid_input)
	}
	b.reset_period(3_000_000_000)!
	snap := b.snapshot()!
	assert snap.period_start_mono_ns == 3_000_000_000
	assert snap.measured_joules == 0.0
	assert snap.settled_estimated_joules == 0.0
	assert snap.cumulative_overshoot_joules == 0.0
}

fn make_budget_helper(cfg BudgetConfig) !EnergyBudget {
	return new_budget(cfg)!
}

fn test_reinit_same_slot_rejects_old_reservation() ! {
	cfg := make_valid_config()
	mut b := new_budget(cfg)!
	ctx := bctx.background()
	est := make_est(15.0, 15.0)!
	mut res_old := b.acquire(&ctx, est, 1.0, true, 1_000_000_000)!
	b.destroy()

	// Reinitialize the exact same stack variable.
	b = new_budget(cfg)!
	mut res_new := b.acquire(&ctx, est, 1.0, true, 1_000_000_000)!

	if _ := b.settle(mut res_old, energy.new_energy_joules(10.0)!, .direct_calibrated, 1.0,
		true) {
		assert false
	} else {
		expect_err_code(err, err_reservation_mismatch)
	}
	if _ := b.release(mut res_old) {
		assert false
	} else {
		expect_err_code(err, err_reservation_mismatch)
	}

	snap := b.snapshot()!
	assert snap.active_reservations == 1
	assert snap.reserved_estimated_uj == res_new.reserved_microjoules()
	assert snap.measured_joules == 0.0

	res_old.close()
	b.release(mut res_new)!
	b.destroy()
}

fn test_budget_move_by_value_preserves_settle() ! {
	mut b_src := make_budget_helper(make_valid_config())!
	ctx := bctx.background()
	est := make_est(10.0, 12.0)!
	mut res := b_src.acquire(&ctx, est, 1.0, true, 1_000_000_000)!

	// Move EnergyBudget by value to a distinct stack variable before settle.
	mut b_moved := b_src
	defer {
		b_moved.destroy()
	}
	rep := b_moved.settle(mut res, energy.new_energy_joules(8.0)!, .direct_calibrated,
		1.0, true)!
	assert !res.is_active()
	assert math.abs(rep.measured_joules - 8.0) < 1e-9
	snap := b_moved.snapshot()!
	assert snap.active_reservations == 0
	assert snap.reserved_estimated_uj == 0
}

fn test_direct_reservation_close_syncs_snapshot_and_reset_period() ! {
	mut b := new_budget(make_valid_config())!
	defer {
		b.destroy()
	}
	ctx := bctx.background()
	est := make_est(25.0, 25.0)!
	mut res := b.acquire(&ctx, est, 1.0, true, 1_000_000_000)!
	res.close()

	snap := b.snapshot()!
	assert snap.active_reservations == 0
	assert snap.reserved_estimated_uj == 0

	mut res2 := b.acquire(&ctx, est, 1.0, true, 1_000_000_000)!
	b.release(mut res2)!
	b.reset_period(2_000_000_000)!
	snap2 := b.snapshot()!
	assert snap2.period_start_mono_ns == 2_000_000_000
}

fn test_settle_exceeding_hard_limit_sets_hard_overshoot_and_should_stop() ! {
	mut b := new_budget(make_valid_config())!
	defer {
		b.destroy()
	}
	ctx := bctx.background()
	est := make_est(10.0, 10.0)!
	mut res := b.acquire(&ctx, est, 1.0, true, 1_000_000_000)!

	settlement := b.settle(mut res, energy.new_energy_joules(125.0)!, .direct_calibrated,
		1.0, true)!
	assert settlement.hard_limit_exceeded
	assert settlement.should_stop
	assert settlement.period_hard_overshoot_joules > 0.0
	assert math.abs(settlement.period_hard_overshoot_joules - 25.0) < 1e-9
}

fn test_thermal_is_fresh_rejects_non_finite_and_out_of_range_temperature() {
	t_nan := ThermalState{
		level:            .nominal
		temp_celsius:     math.nan()
		has_temp:         true
		observed_mono_ns: 1_000_000_000
		clock_domain_id:  1
	}
	assert !t_nan.is_fresh(1_500_000_000, 1, 1_000_000_000)

	t_inf := ThermalState{
		level:            .nominal
		temp_celsius:     math.inf(1)
		has_temp:         true
		observed_mono_ns: 1_000_000_000
		clock_domain_id:  1
	}
	assert !t_inf.is_fresh(1_500_000_000, 1, 1_000_000_000)

	t_ninf := ThermalState{
		level:            .nominal
		temp_celsius:     math.inf(-1)
		has_temp:         true
		observed_mono_ns: 1_000_000_000
		clock_domain_id:  1
	}
	assert !t_ninf.is_fresh(1_500_000_000, 1, 1_000_000_000)

	t_below := ThermalState{
		level:            .nominal
		temp_celsius:     -273.16
		has_temp:         true
		observed_mono_ns: 1_000_000_000
		clock_domain_id:  1
	}
	assert !t_below.is_fresh(1_500_000_000, 1, 1_000_000_000)

	t_oob := ThermalState{
		level:            .nominal
		temp_celsius:     500.0
		has_temp:         true
		observed_mono_ns: 1_000_000_000
		clock_domain_id:  1
	}
	assert !t_oob.is_fresh(1_500_000_000, 1, 1_000_000_000)

	t_lo_ok := ThermalState{
		level:            .nominal
		temp_celsius:     -273.15
		has_temp:         true
		observed_mono_ns: 1_000_000_000
		clock_domain_id:  1
	}
	assert t_lo_ok.is_fresh(1_500_000_000, 1, 1_000_000_000)

	t_hi_ok := ThermalState{
		level:            .nominal
		temp_celsius:     300.0
		has_temp:         true
		observed_mono_ns: 1_000_000_000
		clock_domain_id:  1
	}
	assert t_hi_ok.is_fresh(1_500_000_000, 1, 1_000_000_000)

	t_ok := ThermalState{
		level:            .nominal
		temp_celsius:     42.0
		has_temp:         true
		observed_mono_ns: 1_000_000_000
		clock_domain_id:  1
	}
	assert t_ok.is_fresh(1_500_000_000, 1, 1_000_000_000)
}
