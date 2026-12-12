module budget

import base.context as bctx
import base.errors
import energy
import math

struct LawLcg {
mut:
	s u64
}

fn (mut r LawLcg) next() u64 {
	r.s = r.s * u64(6364136223846793005) + u64(1442695040888963407)
	return r.s
}

fn run_law_simulation(mut b EnergyBudget, ctx &bctx.Context, max_active int) ! {
	mut now_ns := u64(1_000_000_000)
	b.update_thermal(ThermalState{
		level:            .nominal
		observed_mono_ns: now_ns
		clock_domain_id:  1
	})!

	mut active := []Reservation{cap: 6}
	unsafe { active.flags.set(.noslices) }
	defer {
		for i := 0; i < active.len; i++ {
			active[i].close()
		}
		unsafe { active.free() }
	}

	mut model_reserved_uj := u64(0)
	mut model_settled_est_j := 0.0
	mut model_measured_j := 0.0
	mut model_overshoot_j := 0.0
	mut rng := LawLcg{
		s: u64(0xcafebabe12345678)
	}

	for step in 0 .. 120 {
		now_ns += u64(100_000_000)
		b.update_thermal(ThermalState{
			level:            .nominal
			observed_mono_ns: now_ns
			clock_domain_id:  1
		})!

		op := rng.next() % u64(4)
		if op == 0 || active.len == 0 {
			// Attempt acquire (mix valid and intentionally failing inputs).
			exp_j := f64((rng.next() % u64(35)) + u64(1))
			q_score := if step % 7 == 0 { 0.5 } else { 0.9 }
			est := new_estimate(exp_j, exp_j + 2.0, 0.1, 1, .estimated)!
			snap_before := b.snapshot()!
			if res := b.acquire(ctx, est, q_score, true, now_ns) {
				active << res
				model_reserved_uj += res.reserved_microjoules()
			} else {
				errors.destroy_error(err)
				snap_after := b.snapshot()!
				assert snap_after.reserved_estimated_uj == snap_before.reserved_estimated_uj
				assert snap_after.active_reservations == snap_before.active_reservations
				assert math.abs(snap_after.measured_joules - snap_before.measured_joules) < 1e-12
			}
		} else if op == 1 {
			// Settle one active reservation (mix valid and invalid quality).
			idx := int(rng.next() % u64(active.len))
			mut res := active[idx]
			meas_j := f64((rng.next() % u64(45)) + u64(1)) * 0.75
			if step % 9 == 0 {
				snap_before := b.snapshot()!
				if _ := b.settle(mut res, energy.new_energy_joules(meas_j)!, .unavailable,
					0.9, true) {
					assert false
				} else {
					errors.destroy_error(err)
				}
				assert res.is_active()
				snap_after := b.snapshot()!
				assert snap_after.active_reservations == snap_before.active_reservations
				assert math.abs(snap_after.measured_joules - snap_before.measured_joules) < 1e-12
			} else {
				res_j := res.reserved_joules()
				res_uj := res.reserved_microjoules()
				rep := b.settle(mut res, energy.new_energy_joules(meas_j)!, .direct_calibrated,
					0.9, true)!
				expected_over := if meas_j > res_j { meas_j - res_j } else { 0.0 }
				assert math.abs(rep.reservation_overshoot_joules - expected_over) < 1e-9
				model_reserved_uj -= res_uj
				model_settled_est_j += res_j
				model_measured_j += meas_j
				model_overshoot_j += expected_over
				active.delete(idx)
			}
		} else if op == 2 {
			// Release one active reservation without recording measured energy.
			idx := int(rng.next() % u64(active.len))
			mut res := active[idx]
			res_uj := res.reserved_microjoules()
			b.release(mut res)!
			model_reserved_uj -= res_uj
			active.delete(idx)
		} else if active.len == 0 {
			b.reset_period(now_ns)!
			model_settled_est_j = 0.0
			model_measured_j = 0.0
			model_overshoot_j = 0.0
		}

		snap := b.snapshot()!
		assert snap.reserved_estimated_uj == model_reserved_uj
		assert snap.reserved_estimated_uj <= u64(100_000_000)
		assert snap.active_reservations == active.len
		assert snap.active_reservations <= max_active
		assert math.abs(snap.settled_estimated_joules - model_settled_est_j) < 1e-9
		assert math.abs(snap.measured_joules - model_measured_j) < 1e-9
		assert math.abs(snap.cumulative_overshoot_joules - model_overshoot_j) < 1e-9
	}
}

fn test_law_ledger_separation_overshoot_and_atomicity() ! {
	cfg := BudgetConfig{
		limit:                   EnergyLimit{
			period_ns:   60_000_000_000
			soft_joules: 40.0
			hard_joules: 100.0
		}
		enforcement:             .cooperative_accounting
		thermal_policy:          .reject_critical
		thermal_freshness:       .require_fresh
		thermal_max_age_ns:      10_000_000_000
		quality_floor:           QualityFloor{
			policy:       .enforce_floor
			min_score:    0.75
			require_pass: true
		}
		reservation_basis:       .expected
		max_active_reservations: 6
		clock_domain_id:         1
		initial_mono_ns:         1_000_000_000
	}
	mut b := new_budget(cfg)!
	ctx := bctx.background()
	run_law_simulation(mut b, &ctx, cfg.max_active_reservations)!
	b.destroy()
}
