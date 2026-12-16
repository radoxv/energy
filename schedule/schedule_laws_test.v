module schedule

import base.clock
import base.context as bctx
import base.errors
import energy.carbon
import linalg.optimize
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

struct LawRng {
mut:
	s u64
}

fn (mut r LawRng) next_u64() u64 {
	r.s += u64(0x9e3779b97f4a7c15)
	mut z := r.s
	z = (z ^ (z >> 30)) * u64(0xbf58476d1ce4e5b9)
	z = (z ^ (z >> 27)) * u64(0x94d049bb133111eb)
	return z ^ (z >> 31)
}

fn (mut r LawRng) next_f64() f64 {
	return f64(r.next_u64() >> 11) * (1.0 / 9007199254740992.0)
}

fn (mut r LawRng) next_range(lo int, hi int) int {
	if hi <= lo {
		return lo
	}
	return lo + int(r.next_u64() % u64(hi - lo))
}

struct OracleWinEval {
	feasible   bool
	raw_carbon f64
	eff_carbon f64
	total_cost f64
}

// Independent oracle helpers (do not call production schedule.v helpers).
fn oracle_sort_i64(mut a []i64) {
	// Independent iterative bottom-up merge sort (distinct from production heapsort).
	n := a.len
	if n <= 1 {
		return
	}
	mut buf := []i64{len: n, init: 0}
	unsafe { buf.flags.set(.noslices) }
	defer {
		unsafe { buf.free() }
	}
	mut width := 1
	for width < n {
		mut left := 0
		for left < n {
			mid := if left + width < n { left + width } else { n }
			right := if left + width * 2 < n { left + width * 2 } else { n }
			mut i := left
			mut j := mid
			mut k := left
			for i < mid && j < right {
				if a[i] <= a[j] {
					buf[k] = a[i]
					i++
				} else {
					buf[k] = a[j]
					j++
				}
				k++
			}
			for i < mid {
				buf[k] = a[i]
				i++
				k++
			}
			for j < right {
				buf[k] = a[j]
				j++
				k++
			}
			left += width * 2
		}
		for idx := 0; idx < n; idx++ {
			a[idx] = buf[idx]
		}
		width *= 2
	}
}

fn oracle_eff_deadline(job FlexibleJob) i64 {
	dl_span := u64(job.deadline_sec) - u64(job.earliest_start_sec)
	def_span := u64(job.max_deferral_sec) + u64(job.duration_sec)
	return i64(u64(job.earliest_start_sec) + if def_span < dl_span { def_span } else { dl_span })
}

fn oracle_eff_intensity(slot ForecastSlot, pol UncertaintyPolicy) f64 {
	return if pol == .upper_confidence_robust {
		slot.gco2e_per_kwh * (1.0 + slot.uncertainty_rel)
	} else {
		slot.gco2e_per_kwh
	}
}

// Completely independent linear-scan O(S) window oracle (does not share schedule.v helpers).
fn oracle_eval_window_linear(cost CostModel, job FlexibleJob, slots []ForecastSlot, start_sec i64) !OracleWinEval {
	dl_span := u64(job.deadline_sec) - u64(job.earliest_start_sec)
	max_s_dl := dl_span - u64(job.duration_sec)
	max_s_def := u64(job.max_deferral_sec)
	latest := i64(u64(job.earliest_start_sec) + if max_s_def < max_s_dl {
		max_s_def
	} else {
		max_s_dl
	})
	if start_sec < job.earliest_start_sec || start_sec > latest {
		return OracleWinEval{
			feasible: false
		}
	}
	end_sec := i64(u64(start_sec) + u64(job.duration_sec))
	mut cursor := start_sec
	mut raw_c := 0.0
	mut eff_c := 0.0
	mut tar_c := 0.0
	for i := 0; i < slots.len; i++ {
		s := slots[i]
		if s.end_sec <= cursor {
			continue
		}
		if s.start_sec > cursor {
			return OracleWinEval{
				feasible: false
			}
		}
		if cost.energy_cost_weight > 0.0 && !s.has_price {
			return errors.new_literal(err_invalid_forecast, .invalid_input, 'oracle missing price')
		}
		if s.available_capacity_kw < job.power_kw {
			return OracleWinEval{
				feasible: false
			}
		}
		ov_end := if s.end_sec < end_sec { s.end_sec } else { end_sec }
		dt := u64(ov_end) - u64(cursor)
		e_sub := job.energy_kwh * (f64(dt) / f64(job.duration_sec))
		ei := if cost.uncertainty_policy == .upper_confidence_robust {
			s.gco2e_per_kwh * (1.0 + s.uncertainty_rel)
		} else {
			s.gco2e_per_kwh
		}
		raw_c += e_sub * s.gco2e_per_kwh
		eff_c += e_sub * ei
		if s.has_price {
			tar_c += e_sub * s.price_per_kwh
		}
		cursor = ov_end
		if cursor == end_sec {
			break
		}
	}
	if cursor < end_sec {
		return OracleWinEval{
			feasible: false
		}
	}
	dh := f64(u64(start_sec) - u64(job.earliest_start_sec)) / 3600.0
	tc := cost.carbon_weight * eff_c + cost.energy_cost_weight * tar_c +
		cost.deferral_penalty_per_hour * dh
	if !math.is_finite(raw_c) || !math.is_finite(eff_c) || !math.is_finite(tar_c)
		|| !math.is_finite(tc) {
		return errors.new_literal(err_invalid_input, .invalid_input, 'oracle non-finite')
	}
	return OracleWinEval{
		feasible:   true
		raw_carbon: raw_c
		eff_carbon: eff_c
		total_cost: tc
	}
}

fn oracle_choose_linear(cost CostModel, policy SchedulePolicy, job FlexibleJob, slots []ForecastSlot, method carbon.AccountingMethod) !ScheduleDecision {
	base_ev := oracle_eval_window_linear(cost, job, slots, job.earliest_start_sec)!
	dl_span := u64(job.deadline_sec) - u64(job.earliest_start_sec)
	max_s_dl := dl_span - u64(job.duration_sec)
	max_s_def := u64(job.max_deferral_sec)
	latest := i64(u64(job.earliest_start_sec) + if max_s_def < max_s_dl {
		max_s_def
	} else {
		max_s_dl
	})
	mut cands := []i64{cap: slots.len * 2 + 2}
	unsafe { cands.flags.set(.noslices) }
	defer {
		unsafe { cands.free() }
	}
	cands << job.earliest_start_sec
	for s in slots {
		if s.start_sec >= job.earliest_start_sec && s.start_sec <= latest {
			cands << s.start_sec
		}
		if s.end_sec > job.earliest_start_sec
			&& u64(s.end_sec) - u64(job.earliest_start_sec) >= u64(job.duration_sec) {
			ea := i64(u64(s.end_sec) - u64(job.duration_sec))
			if ea <= latest {
				cands << ea
			}
		}
	}
	cands << latest
	oracle_sort_i64(mut cands)

	mut has_f := false
	mut ear_s := i64(0)
	mut ear_ev := OracleWinEval{}
	mut best_s := i64(0)
	mut best_ev := OracleWinEval{}
	for i := 0; i < cands.len; i++ {
		c := cands[i]
		if i > 0 && c == cands[i - 1] {
			continue
		}
		ev := oracle_eval_window_linear(cost, job, slots, c)!
		if !ev.feasible {
			continue
		}
		if !has_f {
			has_f = true
			ear_s = c
			ear_ev = ev
			best_s = c
			best_ev = ev
		} else if ev.total_cost < best_ev.total_cost {
			best_s = c
			best_ev = ev
		}
	}
	if !has_f {
		return errors.new_literal(err_infeasible, .conflict, 'oracle infeasible')
	}
	ref_s := if base_ev.feasible { job.earliest_start_sec } else { ear_s }
	ref_ev := if base_ev.feasible { base_ev } else { ear_ev }
	if base_ev.feasible && best_s != job.earliest_start_sec && policy.min_savings_ratio > 0.0
		&& base_ev.total_cost > 0.0 {
		ratio := (base_ev.total_cost - best_ev.total_cost) / base_ev.total_cost
		if ratio < policy.min_savings_ratio {
			return ScheduleDecision{
				job_id:                job.job_id
				accounting_method:     method
				chosen_start_sec:      job.earliest_start_sec
				chosen_end_sec:        i64(u64(job.earliest_start_sec) + u64(job.duration_sec))
				baseline_start_sec:    job.earliest_start_sec
				chosen_carbon_gco2e:   base_ev.raw_carbon
				baseline_carbon_gco2e: base_ev.raw_carbon
				carbon_savings_gco2e:  0.0
				chosen_cost:           base_ev.total_cost
				baseline_cost:         base_ev.total_cost
				used_fallback:         true
				fallback_reason:       .below_min_savings
				feasible:              true
			}
		}
	}
	sav := ref_ev.raw_carbon - best_ev.raw_carbon
	if !math.is_finite(sav) {
		return errors.new_literal(err_invalid_input, .invalid_input, 'oracle non-finite savings')
	}
	return ScheduleDecision{
		job_id:                job.job_id
		accounting_method:     method
		chosen_start_sec:      best_s
		chosen_end_sec:        i64(u64(best_s) + u64(job.duration_sec))
		baseline_start_sec:    ref_s
		chosen_carbon_gco2e:   best_ev.raw_carbon
		baseline_carbon_gco2e: ref_ev.raw_carbon
		carbon_savings_gco2e:  sav
		chosen_cost:           best_ev.total_cost
		baseline_cost:         ref_ev.total_cost
		used_fallback:         false
		fallback_reason:       .none
		feasible:              true
	}
}

fn assert_decisions_bit_equal(a ScheduleDecision, b ScheduleDecision) {
	assert a.job_id == b.job_id
	assert a.accounting_method == b.accounting_method
	assert a.chosen_start_sec == b.chosen_start_sec
	assert a.chosen_end_sec == b.chosen_end_sec
	assert a.baseline_start_sec == b.baseline_start_sec
	assert math.f64_bits(a.chosen_carbon_gco2e) == math.f64_bits(b.chosen_carbon_gco2e)
	assert math.f64_bits(a.baseline_carbon_gco2e) == math.f64_bits(b.baseline_carbon_gco2e)
	assert math.f64_bits(a.carbon_savings_gco2e) == math.f64_bits(b.carbon_savings_gco2e)
	assert math.f64_bits(a.chosen_cost) == math.f64_bits(b.chosen_cost)
	assert math.f64_bits(a.baseline_cost) == math.f64_bits(b.baseline_cost)
	assert a.used_fallback == b.used_fallback
	assert a.fallback_reason == b.fallback_reason
	assert a.feasible == b.feasible
}

fn check_ad79_oracle_case(mut rng LawRng, tc int, n int, ctx &bctx.Context, as_of clock.Timestamp) ! {
	mut slots := []ForecastSlot{cap: n}
	unsafe { slots.flags.set(.noslices) }
	defer {
		unsafe { slots.free() }
	}
	mut t := i64(1700000000)
	with_gaps := tc % 3 == 0 && n <= 512
	with_mp := tc % 4 == 0 && n <= 512
	for i := 0; i < n; i++ {
		if with_gaps && i > 0 && rng.next_range(0, 12) == 0 {
			t += i64(rng.next_range(1, 5) * 300)
		}
		dur := i64(rng.next_range(1, 9) * 300)
		has_p := if with_mp { rng.next_range(0, 15) != 0 } else { true }
		slots << ForecastSlot{
			start_sec:             t
			end_sec:               t + dur
			gco2e_per_kwh:         20.0 + rng.next_f64() * 500.0
			uncertainty_rel:       rng.next_f64() * 0.4
			price_per_kwh:         0.02 + rng.next_f64() * 0.40
			has_price:             has_p
			available_capacity_kw: 2.0 + rng.next_f64() * 18.0
		}
		t += dur
	}
	if tc % 11 == 0 && n > 4 {
		slots[0] = ForecastSlot{
			...slots[0]
			gco2e_per_kwh: 1e16
		}
	}
	if tc % 19 == 0 && n > 4 && n <= 512 {
		slots[n / 2] = ForecastSlot{
			...slots[n / 2]
			gco2e_per_kwh: 1e308
		}
	}
	if tc % 13 == 0 && n <= 512 {
		// Strictly decreasing staircase to stress shortlist compaction.
		mut ft := i64(1700000000)
		for i := 0; i < n; i++ {
			slots[i] = ForecastSlot{
				start_sec:             ft
				end_sec:               ft + 600
				gco2e_per_kwh:         f64(n - i) * 2.0 + 10.0
				uncertainty_rel:       0.05
				price_per_kwh:         0.10
				has_price:             true
				available_capacity_kw: 10.0
			}
			ft += 600
		}
	}
	if tc % 17 == 0 && n <= 512 {
		// Flat uniform run to verify bit-identical tie-breaking.
		mut ft := i64(1700000000)
		for i := 0; i < n; i++ {
			slots[i] = ForecastSlot{
				start_sec:             ft
				end_sec:               ft + 900
				gco2e_per_kwh:         150.0
				uncertainty_rel:       0.1
				price_per_kwh:         0.15
				has_price:             true
				available_capacity_kw: 10.0
			}
			ft += 900
		}
	}

	mut f := new_forecast(ForecastConfig{
		region:            carbon.Region{
			code:          'EU-PL'
			boundary_kind: .grid_zone
		}
		accounting_method: .marginal
		source_tag:        'ad79-oracle'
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

	total_span := slots[n - 1].end_sec - slots[0].start_sec
	es := slots[0].start_sec + i64(rng.next_range(0, int(math.max(1.0, f64(total_span) * 0.15))))
	dur := i64(rng.next_range(150, int(math.max(300.0, f64(total_span) * 0.25))))
	dl := es + dur + i64(rng.next_range(0, int(math.max(300.0, f64(total_span) * 0.85))))
	max_def := i64(rng.next_range(0, int(math.max(300.0, f64(dl - es)))))
	pwr := 1.0 + rng.next_f64() * 14.0
	job := FlexibleJob{
		job_id:                 u64(1000 + tc)
		flexibility:            .deferrable_window
		earliest_start_sec:     es
		deadline_sec:           dl
		duration_sec:           dur
		energy_kwh:             pwr * (f64(dur) / 3600.0) * (0.3 + rng.next_f64() * 0.7)
		power_kw:               pwr
		min_quality_score:      0.5
		baseline_quality_score: 0.9
		max_deferral_sec:       max_def
	}
	cost := CostModel{
		carbon_weight:             1.0
		energy_cost_weight:        if tc % 2 == 0 { 100.0 } else { 0.0 }
		deferral_penalty_per_hour: if tc % 5 == 0 { 5.0 } else { 0.0 }
		uncertainty_policy:        if tc % 2 == 0 {
			UncertaintyPolicy.upper_confidence_robust
		} else {
			UncertaintyPolicy.expected_mean
		}
	}
	pol := SchedulePolicy{
		stale_policy:      .fail_closed
		max_slots:         if n > 512 { n } else { 512 }
		min_savings_ratio: if tc % 6 == 0 { 0.05 } else { 0.0 }
		max_lp_iterations: 2000
	}
	p := new_planner(cost, pol)!

	mut ref_ok := true
	mut ref_code := 0
	mut ref_dec := ScheduleDecision{}
	if d := oracle_choose_linear(cost, pol, job, slots, .marginal) {
		ref_dec = d
	} else {
		ref_ok = false
		ref_code = errors.code_of(err)
		errors.destroy_error(err)
	}

	mut got_ok := true
	mut got_code := 0
	mut got_dec := ScheduleDecision{}
	if d := p.choose(ctx, job, &f, as_of) {
		got_dec = d
	} else {
		got_ok = false
		got_code = errors.code_of(err)
		errors.destroy_error(err)
	}

	assert ref_ok == got_ok
	if !ref_ok {
		assert ref_code == got_code
	} else {
		assert_decisions_bit_equal(ref_dec, got_dec)
	}
}

fn check_ad79_guaranteed_feasible_case(mut rng LawRng, n int, base_t i64, flat_aligned bool, with_spike bool, with_gap_and_mp bool, ctx &bctx.Context, as_of clock.Timestamp) ! {
	mut slots := []ForecastSlot{cap: n}
	unsafe { slots.flags.set(.noslices) }
	defer {
		unsafe { slots.free() }
	}
	mut t := base_t
	for i := 0; i < n; i++ {
		if with_gap_and_mp && i == 2 {
			// Early gap + missing price in first 3 slots while the rest of the horizon is feasible!
			t += 600
		}
		dur := if flat_aligned { i64(600) } else { i64(rng.next_range(1, 7) * 300) }
		mut c_val := if flat_aligned { 150.0 } else { 30.0 + rng.next_f64() * 450.0 }
		if with_spike && i == 0 {
			c_val = 1e16
		}
		has_p := !(with_gap_and_mp && i == 1)
		slots << ForecastSlot{
			start_sec:             t
			end_sec:               t + dur
			gco2e_per_kwh:         c_val
			uncertainty_rel:       if flat_aligned { 0.1 } else { rng.next_f64() * 0.35 }
			price_per_kwh:         if flat_aligned { 0.12 } else { 0.03 + rng.next_f64() * 0.35 }
			has_price:             has_p
			available_capacity_kw: 12.0
		}
		t += dur
	}
	mut f := new_forecast(ForecastConfig{
		region:            carbon.Region{
			code:          'EU-PL'
			boundary_kind: .grid_zone
		}
		accounting_method: .marginal
		source_tag:        'ad79-large'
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

	// Choose job duration & start guaranteeing hundreds/thousands of feasible windows.
	es := if with_gap_and_mp && n > 6 { slots[4].start_sec } else { slots[0].start_sec }
	total_span := slots[n - 1].end_sec - es
	dur := if flat_aligned { i64(2400) } else { total_span / 10 }
	job := FlexibleJob{
		job_id:                 u64(5000 + n)
		flexibility:            .deferrable_window
		earliest_start_sec:     es
		deadline_sec:           slots[n - 1].end_sec
		duration_sec:           dur
		energy_kwh:             2.0 * (f64(dur) / 3600.0)
		power_kw:               4.0
		min_quality_score:      0.5
		baseline_quality_score: 0.9
		max_deferral_sec:       total_span
	}
	cost := CostModel{
		carbon_weight:             1.0
		energy_cost_weight:        if with_gap_and_mp { 0.0 } else { 50.0 }
		deferral_penalty_per_hour: 0.0
		uncertainty_policy:        .upper_confidence_robust
	}
	pol := SchedulePolicy{
		stale_policy:      .fail_closed
		max_slots:         if n > 512 { n } else { 512 }
		min_savings_ratio: if flat_aligned { 0.0 } else { 0.01 }
		max_lp_iterations: 2000
	}
	p := new_planner(cost, pol)!

	ref_dec := oracle_choose_linear(cost, pol, job, slots, .marginal)!
	got_dec := p.choose(ctx, job, &f, as_of)!
	assert_decisions_bit_equal(ref_dec, got_dec)
	assert got_dec.feasible
}

fn test_law_ad79_differential_oracle_nonuniform_tariffs() ! {
	ctx := bctx.background()
	as_of := law_ts(1700000100)!
	mut rng := LawRng{
		s: 0xa1b2c3d4e5f60708
	}
	// 55 randomized edge cases across T = 64..512 (gaps, missing price, 1e16 spikes, 1e308 overflow,
	// decreasing staircase compaction, and flat runs).
	for tc := 0; tc < 55; tc++ {
		n := if tc < 35 { 64 } else { rng.next_range(128, 513) }
		check_ad79_oracle_case(mut rng, tc, n, &ctx, as_of)!
	}

	// Guaranteed-feasible large-T bit-exact oracle cases:
	// - T = 64, 512, 4096 non-uniform irregular tariffs with 1e16 cancellation spikes
	// - T = 512 aligned flat uniform run (> 300 identical windows exercising uniform-run skip)
	// - T = 4096 with gap + missing price + negative signed i64 timestamps
	check_ad79_guaranteed_feasible_case(mut rng, 64, 1700000000, false, true, false,
		&ctx, as_of)!
	check_ad79_guaranteed_feasible_case(mut rng, 512, 1700000000, false, true, false,
		&ctx, as_of)!
	check_ad79_guaranteed_feasible_case(mut rng, 512, 1700000000, true, false, false,
		&ctx, as_of)!
	check_ad79_guaranteed_feasible_case(mut rng, 512, -100_000_000, false, false, true,
		&ctx, as_of)!
	check_ad79_guaranteed_feasible_case(mut rng, 4096, 1700000000, false, true, false,
		&ctx, as_of)!
	check_ad79_guaranteed_feasible_case(mut rng, 4096, -500_000_000, false, false, true,
		&ctx, as_of)!
}

fn verify_batch_schedule_feasibility(bs &BatchSchedule, jobs []FlexibleJob, slots []ForecastSlot, tol f64) ! {
	mut job_totals := []NeumaierSum{len: jobs.len, init: NeumaierSum{}}
	unsafe { job_totals.flags.set(.noslices) }
	defer {
		unsafe { job_totals.free() }
	}
	mut slot_totals := []NeumaierSum{len: slots.len, init: NeumaierSum{}}
	unsafe { slot_totals.flags.set(.noslices) }
	defer {
		unsafe { slot_totals.free() }
	}
	for i := 0; i < bs.allocation_count(); i++ {
		al := bs.allocation_at(i) or {
			return errors.new_literal(err_solver_failed, .internal, 'missing alloc')
		}
		assert al.slot_index >= 0 && al.slot_index < slots.len
		assert al.energy_kwh > 0.0 && math.is_finite(al.energy_kwh)
		assert al.power_kw > 0.0 && math.is_finite(al.power_kw)
		mut found := -1
		for j := 0; j < jobs.len; j++ {
			if jobs[j].job_id == al.job_id {
				found = j
				break
			}
		}
		assert found >= 0
		job := jobs[found]
		slot := slots[al.slot_index]
		ed := oracle_eff_deadline(job)
		assert slot.end_sec > job.earliest_start_sec && slot.start_sec < ed
		ov_start := if slot.start_sec > job.earliest_start_sec {
			slot.start_sec
		} else {
			job.earliest_start_sec
		}
		ov_end := if slot.end_sec < ed { slot.end_sec } else { ed }
		ov_h := f64(u64(ov_end) - u64(ov_start)) / 3600.0
		expected_pw := al.energy_kwh / ov_h
		assert math.abs(al.power_kw - expected_pw) <= 1e-9 * math.max(1.0, expected_pw)
		assert al.power_kw <= job.power_kw * (1.0 + 1e-6)
		job_totals[found].add(al.energy_kwh)
		slot_totals[al.slot_index].add(al.energy_kwh)
	}
	mut observed_max_res := 0.0
	for j := 0; j < jobs.len; j++ {
		res := math.abs(job_totals[j].diff_from(jobs[j].energy_kwh))
		assert res <= tol
		if res > observed_max_res {
			observed_max_res = res
		}
	}
	// Public allocations conservation residual must match reported max_conservation_residual_kwh.
	assert math.abs(observed_max_res - bs.max_conservation_residual_kwh) <= 1e-12
	for s := 0; s < slots.len; s++ {
		slot_h := f64(u64(slots[s].end_sec) - u64(slots[s].start_sec)) / 3600.0
		assert slot_totals[s].value() <= slots[s].available_capacity_kw * slot_h * (1.0 + 1e-6)
	}
}

fn check_ad80_oracle_case(mut rng LawRng, tc int, ctx &bctx.Context, as_of clock.Timestamp) !(bool, bool) {
	n_s := rng.next_range(4, 18)
	n_j := rng.next_range(2, 12)
	tight := tc % 4 == 0
	mut slots := []ForecastSlot{cap: n_s}
	unsafe { slots.flags.set(.noslices) }
	defer {
		unsafe { slots.free() }
	}
	mut t := i64(1700000000)
	for s := 0; s < n_s; s++ {
		if tc % 7 == 0 && s > 0 && rng.next_range(0, 6) == 0 {
			t += 600
		}
		dur := i64(rng.next_range(1, 5) * 900)
		slots << ForecastSlot{
			start_sec:             t
			end_sec:               t + dur
			gco2e_per_kwh:         30.0 + rng.next_f64() * 450.0
			uncertainty_rel:       rng.next_f64() * 0.35
			price_per_kwh:         0.05 + rng.next_f64() * 0.30
			has_price:             true
			available_capacity_kw: if tight {
				1.0 + rng.next_f64() * 4.0
			} else {
				4.0 + rng.next_f64() * 20.0
			}
		}
		t += dur
	}
	mut f := new_forecast(ForecastConfig{
		region:            carbon.Region{
			code:          'EU-PL'
			boundary_kind: .grid_zone
		}
		accounting_method: .marginal
		source_tag:        'ad80-oracle'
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

	span := slots[n_s - 1].end_sec - slots[0].start_sec
	mut jobs := []FlexibleJob{cap: n_j}
	unsafe { jobs.flags.set(.noslices) }
	defer {
		unsafe { jobs.free() }
	}
	for j := 0; j < n_j; j++ {
		es := slots[0].start_sec + i64(rng.next_range(0, int(span / 2)))
		rem := slots[n_s - 1].end_sec - es
		dur := i64(rng.next_range(300, int(math.max(600.0, f64(rem) * 0.6))))
		dl := es + dur + i64(rng.next_range(0, int(math.max(300.0, f64(rem - dur)))))
		max_def := i64(rng.next_range(0, int(math.max(300.0, f64(dl - es)))))
		pwr := 1.0 + rng.next_f64() * 8.0
		e_kwh := pwr * (f64(dur) / 3600.0) * (if tight {
			0.4 + rng.next_f64() * 0.55
		} else {
			0.1 + rng.next_f64() * 0.5
		})
		jobs << FlexibleJob{
			job_id:                 u64(j + 1)
			flexibility:            .interruptible_slots
			earliest_start_sec:     es
			deadline_sec:           dl
			duration_sec:           dur
			energy_kwh:             e_kwh
			power_kw:               pwr
			min_quality_score:      0.5
			baseline_quality_score: 0.9
			max_deferral_sec:       max_def
		}
	}

	cost := CostModel{
		carbon_weight:             1.0
		energy_cost_weight:        if tc % 2 == 0 { 100.0 } else { 0.0 }
		deferral_penalty_per_hour: 0.0
		uncertainty_policy:        if tc % 3 == 0 {
			UncertaintyPolicy.upper_confidence_robust
		} else {
			UncertaintyPolicy.expected_mean
		}
	}
	pol := SchedulePolicy{
		stale_policy:      .fail_closed
		max_slots:         512
		min_savings_ratio: 0.0
		max_lp_iterations: 20000
	}
	p := new_planner(cost, pol)!
	flow_cfg := BatchFlowConfig{
		max_jobs:             64
		max_subintervals:     512
		max_edges:            16_384
		max_augmentations:    10_000
		conservation_tol_kwh: 1e-6
		optimality_check:     .primal_and_dual
	}

	mut lp_ok := true
	mut lp_cost := 0.0
	mut lp_code := 0
	if mut bs_lp := plan_batch_lp(ctx, p, jobs, &f, as_of) {
		lp_cost = bs_lp.total_cost
		bs_lp.destroy()
	} else {
		lp_ok = false
		lp_code = errors.code_of(err)
		errors.destroy_error(err)
	}
	if !lp_ok && lp_code == err_limit_exceeded {
		return false, false
	}

	mut fl_ok := true
	mut fl_cost := 0.0
	mut fl_code := 0
	if mut bs_fl := plan_batch_flow(ctx, p, jobs, &f, as_of, flow_cfg) {
		fl_cost = bs_fl.total_cost
		verify_batch_schedule_feasibility(&bs_fl, jobs, slots, 1e-6)!
		bs_fl.destroy()
	} else {
		fl_ok = false
		fl_code = errors.code_of(err)
		errors.destroy_error(err)
	}

	assert lp_ok == fl_ok
	if lp_ok {
		assert math.abs(fl_cost - lp_cost) <= 1e-9 * math.max(1.0, lp_cost)
		assert math.abs(fl_cost - lp_cost) <= 1e-9
		return true, true
	}
	assert lp_code == fl_code
	return true, false
}

fn test_law_ad80_differential_oracle_200_instances_vs_lp() ! {
	ctx := bctx.background()
	as_of := law_ts(1700000100)!
	mut rng := LawRng{
		s: 0x0f1e2d3c4b5a6978
	}
	mut checked := 0
	mut feasible_cnt := 0
	mut infeasible_cnt := 0
	for tc := 0; tc < 200; tc++ {
		ran, feas := check_ad80_oracle_case(mut rng, tc, &ctx, as_of)!
		if ran {
			checked++
			if feas {
				feasible_cnt++
			} else {
				infeasible_cnt++
			}
		}
	}
	assert checked == 200
	assert feasible_cnt > 100
	assert infeasible_cnt > 10
}

fn test_law_ad80_scales_beyond_lp_2048_cap_with_dual_certificate() ! {
	ctx := bctx.background()
	as_of := law_ts(1700000100)!
	mut rng := LawRng{
		s: 0x55aa33cc77119922
	}
	// 80 jobs x 64 slots (> max_batch_jobs=64 and > max_lp_variables=2048).
	n_j := 80
	n_s := 64
	mut slots := []ForecastSlot{cap: n_s}
	unsafe { slots.flags.set(.noslices) }
	defer {
		unsafe { slots.free() }
	}
	for s := 0; s < n_s; s++ {
		slots << ForecastSlot{
			start_sec:             1700000000 + i64(s) * 900
			end_sec:               1700000000 + i64(s + 1) * 900
			gco2e_per_kwh:         40.0 + rng.next_f64() * 380.0
			uncertainty_rel:       0.1
			price_per_kwh:         0.04 + rng.next_f64() * 0.25
			has_price:             true
			available_capacity_kw: 200.0
		}
	}
	mut f := new_forecast(ForecastConfig{
		region:            carbon.Region{
			code:          'DE'
			boundary_kind: .grid_zone
		}
		accounting_method: .location_based
		source_tag:        'ad80-scale'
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

	mut jobs := []FlexibleJob{cap: n_j}
	unsafe { jobs.flags.set(.noslices) }
	defer {
		unsafe { jobs.free() }
	}
	for j := 0; j < n_j; j++ {
		es_s := rng.next_range(0, n_s / 3)
		dl_s := rng.next_range(n_s * 2 / 3, n_s + 1)
		es := 1700000000 + i64(es_s) * 900
		dl := 1700000000 + i64(dl_s) * 900
		dur := (dl - es) / 2
		pwr := 3.0 + rng.next_f64() * 5.0
		jobs << FlexibleJob{
			job_id:                 u64(j + 1)
			flexibility:            .interruptible_slots
			earliest_start_sec:     es
			deadline_sec:           dl
			duration_sec:           dur
			energy_kwh:             pwr * (f64(dur) / 3600.0) * 0.45
			power_kw:               pwr
			min_quality_score:      0.5
			baseline_quality_score: 0.9
			max_deferral_sec:       dl - es
		}
	}
	p := new_planner(CostModel{
		carbon_weight:      1.0
		energy_cost_weight: 50.0
		uncertainty_policy: .expected_mean
	}, SchedulePolicy{
		stale_policy:      .fail_closed
		max_slots:         128
		min_savings_ratio: 0.0
		max_lp_iterations: 2000
	})!

	// Confirm plan_batch_lp rejects at max_batch_jobs bound (0 drift).
	if mut bs_lp := plan_batch_lp(&ctx, p, jobs, &f, as_of) {
		bs_lp.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		errors.destroy_error(err)
	}

	// Specialized min-cost flow solves cleanly with primal+dual verification.
	mut bs := plan_batch_flow(&ctx, p, jobs, &f, as_of, BatchFlowConfig{
		max_jobs:             128
		max_subintervals:     512
		max_edges:            32_768
		max_augmentations:    10_000
		conservation_tol_kwh: 1e-8
		optimality_check:     .primal_and_dual
	})!
	defer {
		bs.destroy()
	}
	assert bs.max_conservation_residual_kwh <= 1e-8
	verify_batch_schedule_feasibility(&bs, jobs, slots, 1e-8)!
}

fn solve_piecewise_oracle_lp(ctx &bctx.Context, cost CostModel, jobs []FlexibleJob, slots []ForecastSlot, tranches []TariffTranche) !f64 {
	// Independent breakpoint-aligned sub-interval LP supporting mixed linear + multi-tranche slots.
	n_slots := slots.len
	mut bp := []i64{cap: n_slots * 2 + jobs.len * 2}
	unsafe { bp.flags.set(.noslices) }
	defer {
		unsafe { bp.free() }
	}
	for s in slots {
		bp << s.start_sec
		bp << s.end_sec
	}
	first_s := slots[0].start_sec
	last_e := slots[n_slots - 1].end_sec
	for j := 0; j < jobs.len; j++ {
		es := jobs[j].earliest_start_sec
		ed := oracle_eff_deadline(jobs[j])
		if es > first_s && es < last_e {
			bp << es
		}
		if ed > first_s && ed < last_e {
			bp << ed
		}
	}
	oracle_sort_i64(mut bp)

	mut sub_a := []i64{cap: bp.len}
	unsafe { sub_a.flags.set(.noslices) }
	defer {
		unsafe { sub_a.free() }
	}
	mut sub_b := []i64{cap: bp.len}
	unsafe { sub_b.flags.set(.noslices) }
	defer {
		unsafe { sub_b.free() }
	}
	mut sub_si := []int{cap: bp.len}
	unsafe { sub_si.flags.set(.noslices) }
	defer {
		unsafe { sub_si.free() }
	}
	mut sc := 0
	for i := 0; i + 1 < bp.len; i++ {
		if bp[i] == bp[i + 1] {
			continue
		}
		for sc < n_slots && slots[sc].end_sec <= bp[i] {
			sc++
		}
		if sc < n_slots && slots[sc].start_sec <= bp[i] && bp[i + 1] <= slots[sc].end_sec {
			sub_a << bp[i]
			sub_b << bp[i + 1]
			sub_si << sc
		}
	}
	n_subs := sub_a.len

	// Build unified effective tranche list covering BOTH tranche-bearing slots and linear-fallback slots.
	mut has_tr := []bool{len: n_slots, init: false}
	unsafe { has_tr.flags.set(.noslices) }
	defer {
		unsafe { has_tr.free() }
	}
	for tr in tranches {
		has_tr[tr.slot_index] = true
	}
	mut eff_tr := []TariffTranche{cap: tranches.len + n_slots}
	unsafe { eff_tr.flags.set(.noslices) }
	defer {
		unsafe { eff_tr.free() }
	}
	for tr in tranches {
		eff_tr << tr
	}
	for si := 0; si < n_slots; si++ {
		if !has_tr[si] {
			eff_tr << TariffTranche{
				slot_index:    si
				capacity_kw:   slots[si].available_capacity_kw
				price_per_kwh: if slots[si].has_price { slots[si].price_per_kwh } else { 0.0 }
			}
		}
	}

	mut var_job := []int{cap: 1024}
	unsafe { var_job.flags.set(.noslices) }
	defer {
		unsafe { var_job.free() }
	}
	mut var_sub := []int{cap: 1024}
	unsafe { var_sub.flags.set(.noslices) }
	defer {
		unsafe { var_sub.free() }
	}
	mut var_tr := []int{cap: 1024}
	unsafe { var_tr.flags.set(.noslices) }
	defer {
		unsafe { var_tr.free() }
	}
	mut var_ub := []f64{cap: 1024}
	unsafe { var_ub.flags.set(.noslices) }
	defer {
		unsafe { var_ub.free() }
	}
	mut var_c := []f64{cap: 1024}
	unsafe { var_c.flags.set(.noslices) }
	defer {
		unsafe { var_c.free() }
	}

	for j := 0; j < jobs.len; j++ {
		job := jobs[j]
		ed := oracle_eff_deadline(job)
		mut j_vars := 0
		for k := 0; k < n_subs; k++ {
			if sub_a[k] < job.earliest_start_sec || sub_b[k] > ed {
				continue
			}
			si := sub_si[k]
			s := slots[si]
			dt_h := f64(u64(sub_b[k]) - u64(sub_a[k])) / 3600.0
			ei := oracle_eff_intensity(s, cost.uncertainty_policy)
			for t_idx := 0; t_idx < eff_tr.len; t_idx++ {
				if eff_tr[t_idx].slot_index != si {
					continue
				}
				tr := eff_tr[t_idx]
				ub := (if job.power_kw < tr.capacity_kw { job.power_kw } else { tr.capacity_kw }) * dt_h
				uc := cost.carbon_weight * ei + cost.energy_cost_weight * tr.price_per_kwh
				var_job << j
				var_sub << k
				var_tr << t_idx
				var_ub << ub
				var_c << uc
				j_vars++
			}
		}
		if j_vars == 0 {
			return errors.new_literal(err_infeasible, .conflict, 'piecewise oracle no eligible sub')
		}
	}
	n_vars := var_job.len
	n_cons := jobs.len + n_subs * eff_tr.len + jobs.len * n_subs
	mut prob := optimize.new_problem(.minimize, optimize.ProblemLimits{
		max_vars:        n_vars
		max_constraints: n_cons
	})!
	defer {
		prob.destroy()
	}
	for v := 0; v < n_vars; v++ {
		_ = prob.add_variable(var_c[v], 0.0, var_ub[v])!
	}
	mut coeffs := []f64{len: n_vars, init: 0.0}
	unsafe { coeffs.flags.set(.noslices) }
	defer {
		unsafe { coeffs.free() }
	}
	// Job demand == energy_kwh
	for j := 0; j < jobs.len; j++ {
		for v := 0; v < n_vars; v++ {
			coeffs[v] = if var_job[v] == j { 1.0 } else { 0.0 }
		}
		_ = prob.add_constraint(coeffs, .eq, jobs[j].energy_kwh)!
	}
	// Per-(sub-interval, tranche) aggregate capacity <= tranche.capacity_kw * dt_h
	for k := 0; k < n_subs; k++ {
		si := sub_si[k]
		dt_h := f64(u64(sub_b[k]) - u64(sub_a[k])) / 3600.0
		for t_idx := 0; t_idx < eff_tr.len; t_idx++ {
			if eff_tr[t_idx].slot_index != si {
				continue
			}
			mut has_any := false
			for v := 0; v < n_vars; v++ {
				if var_sub[v] == k && var_tr[v] == t_idx {
					coeffs[v] = 1.0
					has_any = true
				} else {
					coeffs[v] = 0.0
				}
			}
			if has_any {
				_ = prob.add_constraint(coeffs, .le, eff_tr[t_idx].capacity_kw * dt_h)!
			}
		}
	}
	// Per-(job, sub-interval) power cap across tranches <= job.power_kw * dt_h
	for j := 0; j < jobs.len; j++ {
		for k := 0; k < n_subs; k++ {
			mut cnt := 0
			for v := 0; v < n_vars; v++ {
				if var_job[v] == j && var_sub[v] == k {
					coeffs[v] = 1.0
					cnt++
				} else {
					coeffs[v] = 0.0
				}
			}
			if cnt > 1 {
				dt_h := f64(u64(sub_b[k]) - u64(sub_a[k])) / 3600.0
				_ = prob.add_constraint(coeffs, .le, jobs[j].power_kw * dt_h)!
			}
		}
	}
	lp_cfg := optimize.strict_lp_config(20000)!
	solver := optimize.new_solver(lp_cfg)!
	mut sol := solver.solve(ctx, &prob)!
	defer {
		sol.destroy()
	}
	if sol.status() == .infeasible {
		return errors.new_literal(err_infeasible, .conflict, 'piecewise oracle lp infeasible')
	}
	if sol.status() != .optimal {
		return errors.new_literal(err_solver_failed, .internal, 'piecewise oracle lp failed')
	}
	mut obj := 0.0
	for v := 0; v < n_vars; v++ {
		xv := sol.value_at(v) or { 0.0 }
		obj += xv * var_c[v]
	}
	return obj
}

fn check_ad80_piecewise_case(mut rng LawRng, tc int, ctx &bctx.Context, as_of clock.Timestamp) ! {
	n_s := rng.next_range(3, 6)
	n_j := rng.next_range(2, 5)
	mut slots := []ForecastSlot{cap: n_s}
	unsafe { slots.flags.set(.noslices) }
	defer {
		unsafe { slots.free() }
	}
	mut tranches := []TariffTranche{cap: n_s * 3}
	unsafe { tranches.flags.set(.noslices) }
	defer {
		unsafe { tranches.free() }
	}
	for s := 0; s < n_s; s++ {
		cap_a := 2.0 + rng.next_f64() * 4.0
		cap_b := 2.0 + rng.next_f64() * 4.0
		cap_c := 2.0 + rng.next_f64() * 4.0
		p_a := 0.04 + rng.next_f64() * 0.10
		p_b := p_a + rng.next_f64() * 0.15
		p_c := p_b + rng.next_f64() * 0.25
		// Mix linear-fallback slots (odd slots on even tc) with 3-tranche piecewise slots!
		is_linear_slot := tc % 2 == 0 && s % 2 == 1
		mut cap_sum := NeumaierSum{}
		cap_sum.add(cap_a)
		cap_sum.add(cap_b)
		cap_sum.add(cap_c)
		mut avail_cap := cap_sum.value()
		if cap_sum.diff_from(avail_cap) > 0.0 {
			avail_cap = math.nextafter(avail_cap, math.inf(1))
		}
		slots << ForecastSlot{
			start_sec:             1700000000 + i64(s) * 3600
			end_sec:               1700000000 + i64(s + 1) * 3600
			gco2e_per_kwh:         50.0 + rng.next_f64() * 300.0
			uncertainty_rel:       rng.next_f64() * 0.25
			price_per_kwh:         p_b
			has_price:             is_linear_slot
			available_capacity_kw: avail_cap
		}
		if !is_linear_slot {
			tranches << TariffTranche{
				slot_index:    s
				capacity_kw:   cap_a
				price_per_kwh: p_a
			}
			tranches << TariffTranche{
				slot_index:    s
				capacity_kw:   cap_b
				price_per_kwh: p_b
			}
			tranches << TariffTranche{
				slot_index:    s
				capacity_kw:   cap_c
				price_per_kwh: p_c
			}
		}
	}
	mut f := new_forecast(ForecastConfig{
		region:            carbon.Region{
			code:          'EU-PL'
			boundary_kind: .grid_zone
		}
		accounting_method: .marginal
		source_tag:        'ad80-pw-oracle'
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
	mut jobs := []FlexibleJob{cap: n_j}
	unsafe { jobs.flags.set(.noslices) }
	defer {
		unsafe { jobs.free() }
	}
	// Partial-slot half-hour boundaries to stress sub-interval splitting across mixed tranches!
	for j := 0; j < n_j; j++ {
		es_h := rng.next_range(0, n_s * 2 - 2)
		dl_h := rng.next_range(es_h + 2, n_s * 2 + 1)
		es := 1700000000 + i64(es_h) * 1800
		dl := 1700000000 + i64(dl_h) * 1800
		dur := dl - es
		pwr := 2.0 + rng.next_f64() * 6.0
		jobs << FlexibleJob{
			job_id:                 u64(j + 1)
			flexibility:            .interruptible_slots
			earliest_start_sec:     es
			deadline_sec:           dl
			duration_sec:           dur
			energy_kwh:             pwr * (f64(dur) / 3600.0) * (0.2 + rng.next_f64() * 0.45)
			power_kw:               pwr
			min_quality_score:      0.5
			baseline_quality_score: 0.9
			max_deferral_sec:       dl - es
		}
	}
	cost := CostModel{
		carbon_weight:      if tc % 2 == 0 { 1.0 } else { 0.0 }
		energy_cost_weight: 200.0
		uncertainty_policy: if tc % 2 == 0 {
			UncertaintyPolicy.upper_confidence_robust
		} else {
			UncertaintyPolicy.expected_mean
		}
	}
	p := new_planner(cost, SchedulePolicy{
		stale_policy:      .fail_closed
		max_slots:         64
		min_savings_ratio: 0.0
		max_lp_iterations: 20000
	})!
	cfg := BatchFlowConfig{
		max_jobs:             32
		max_subintervals:     128
		max_edges:            4096
		max_augmentations:    10_000
		conservation_tol_kwh: 1e-7
		optimality_check:     .primal_and_dual
	}

	mut lp_ok := true
	mut lp_code := 0
	mut lp_obj := 0.0
	if obj := solve_piecewise_oracle_lp(ctx, cost, jobs, slots, tranches) {
		lp_obj = obj
	} else {
		lp_ok = false
		lp_code = errors.code_of(err)
		errors.destroy_error(err)
	}

	mut fl_ok := true
	mut fl_code := 0
	mut fl_obj := 0.0
	if mut bs := plan_batch_flow_piecewise(ctx, p, jobs, &f, as_of, tranches, cfg) {
		fl_obj = bs.total_cost
		verify_batch_schedule_feasibility(&bs, jobs, slots, 1e-7)!
		bs.destroy()
	} else {
		fl_ok = false
		fl_code = errors.code_of(err)
		errors.destroy_error(err)
	}
	assert lp_ok == fl_ok
	if !lp_ok {
		assert lp_code == fl_code
	} else {
		assert math.abs(fl_obj - lp_obj) <= 1e-9 * math.max(1.0, lp_obj)
	}
}

fn test_law_ad80_piecewise_tariff_oracle_vs_lp() ! {
	ctx := bctx.background()
	as_of := law_ts(1700000100)!
	mut rng := LawRng{
		s: 0xfeedfacecafebeef
	}
	for tc := 0; tc < 25; tc++ {
		check_ad80_piecewise_case(mut rng, tc, &ctx, as_of)!
	}

	// Coincident vs disjoint partial-slot sub-interval capacity law for plan_batch_flow.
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
		region:            carbon.Region{
			code:          'EU-PL'
			boundary_kind: .grid_zone
		}
		accounting_method: .marginal
		source_tag:        'ad80-coinc'
		issued_at:         law_ts(1700000000)!
		max_age_sec:       900
		timezone:          tsched.TimezoneSpec{
			offset_minutes: 60
			dst_policy:     .fixed_offset
		}
		slots:             one_slot
	})!
	defer {
		f_one.destroy()
	}
	p := law_planner(.expected_mean)!
	cfg := BatchFlowConfig{
		max_jobs:             16
		max_subintervals:     32
		max_edges:            256
		max_augmentations:    1000
		conservation_tol_kwh: 1e-9
		optimality_check:     .primal_and_dual
	}
	mut coinc := []FlexibleJob{cap: 2}
	unsafe { coinc.flags.set(.noslices) }
	defer {
		unsafe { coinc.free() }
	}
	coinc << FlexibleJob{
		job_id:                 301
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
		...coinc[0]
		job_id: 302
	}
	if mut bs_c := plan_batch_flow(&ctx, p, coinc, &f_one, as_of, cfg) {
		bs_c.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_infeasible
		errors.destroy_error(err)
	}
	mut disj := []FlexibleJob{cap: 2}
	unsafe { disj.flags.set(.noslices) }
	defer {
		unsafe { disj.free() }
	}
	disj << coinc[0]
	disj << FlexibleJob{
		...coinc[0]
		job_id:             303
		earliest_start_sec: 1700001800
		deadline_sec:       1700003600
	}
	mut bs_d := plan_batch_flow(&ctx, p, disj, &f_one, as_of, cfg)!
	defer {
		bs_d.destroy()
	}
	assert math.abs(bs_d.total_cost - 200.0) <= 1e-9
	verify_batch_schedule_feasibility(&bs_d, disj, one_slot, 1e-9)!
}
