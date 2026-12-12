module energy

import base.errors
import kernels.units
import math

struct LcgRng {
mut:
	s u64
}

fn (mut r LcgRng) next() u64 {
	r.s = r.s * u64(6364136223846793005) + u64(1442695040888963407)
	return r.s
}

struct LawStubProvider {
mut:
	next_sample RawCounterSample
	fail        bool
}

fn law_stub_read(user_data voidptr) !RawCounterSample {
	st := unsafe { &LawStubProvider(user_data) }
	if st.fail {
		return errors.new_literal(err_provider_failed, .unavailable, 'law stub fail')
	}
	return st.next_sample
}

fn test_law_unit_conversion_roundtrip() ! {
	mut rng := LcgRng{
		s: u64(0x5eed1234abcd0001)
	}
	for _ in 0 .. 100 {
		r := f64(rng.next() & u64(0xffffffff)) / f64(u64(0xffffffff))
		j := r * 1.0e8
		e := new_energy_joules(j)!
		expected_kwh := j / 3_600_000.0
		assert math.abs(e.kwh() - expected_kwh) <= 1e-12 * math.max(1.0, expected_kwh)

		e_from_kwh := energy_from_kwh(expected_kwh)!
		assert math.abs(e_from_kwh.joules() - j) <= 1e-12 * math.max(1.0, j)

		q := e.to_quantity()!
		q_j := q.convert(units.unit_joule())!
		assert math.abs(q_j.value() - j) <= 1e-12 * math.max(1.0, j)
		e_from_q := energy_from_quantity(q_j)!
		assert math.abs(e_from_q.joules() - j) <= 1e-12 * math.max(1.0, j)
	}
}

// Independent split-64 modular oracle: computes (end - start) mod (max_raw + 1)
// using 128-bit (hi, lo) arithmetic without sharing SUT formula.
fn oracle_mod_delta(start u64, end u64, max_raw u64) u64 {
	if end >= start {
		return end - start
	}
	// mod_val = max_raw + 1 (represented as (hi, lo) in 128-bit)
	mod_hi := if max_raw == ~u64(0) { u64(1) } else { u64(0) }
	mod_lo := max_raw + u64(1)
	// diff = mod_val + end - start
	lo1 := mod_lo + end
	carry1 := if lo1 < mod_lo { u64(1) } else { u64(0) }
	_ = mod_hi + carry1
	return lo1 - start
}

fn test_law_counter_wrap_modular_conservation() ! {
	widths := [u8(16), 32, 48, 64]
	defer {
		unsafe { widths.free() }
	}
	mut rng := LcgRng{
		s: u64(0x9876543210fedcba)
	}
	for w in widths {
		max_raw := if w == 64 { ~u64(0) } else { (u64(1) << u64(w)) - u64(1) }
		spec := CounterSpec{
			width_bits:             w
			max_raw:                max_raw
			joules_per_tick:        0.01
			wrap_policy:            .single_wrap_modulo
			max_sample_interval_ns: 60_000_000_000
		}
		for _ in 0 .. 50 {
			s_raw := rng.next() & max_raw
			e_raw := rng.next() & max_raw
			got, wrapped := counter_delta_ticks(s_raw, e_raw, spec)!
			expected := oracle_mod_delta(s_raw, e_raw, max_raw)
			assert got == expected
			assert wrapped == (e_raw < s_raw)
		}
		// Exact boundary cases at max_raw
		d_wrap, w_wrap := counter_delta_ticks(max_raw, u64(0), spec)!
		assert d_wrap == u64(1) && w_wrap
		d_same, w_same := counter_delta_ticks(max_raw, max_raw, spec)!
		assert d_same == u64(0) && !w_same
	}
}

fn test_law_average_power_energy_conservation() ! {
	d := new_domain(1, .package, 0, false)!
	j_per_tick := 0.01
	mut prov := LawStubProvider{}
	mut m := new_meter(MeterConfig{
		domain:                      d
		counter:                     CounterSpec{
			width_bits:             64
			max_raw:                ~u64(0)
			joules_per_tick:        j_per_tick
			wrap_policy:            .single_wrap_modulo
			max_sample_interval_ns: 60_000_000_000
		}
		read_fn:                     law_stub_read
		user_data:                   voidptr(&prov)
		clock_domain_id:             1
		calibration_uncertainty_rel: 0.01
	})!
	zero_p := new_power_watts(0.0)!
	mut rng := LcgRng{
		s: u64(0x1122334455667788)
	}
	mut cur_ticks := u64(1000)
	mut cur_ns := u64(1_000_000)
	for _ in 0 .. 80 {
		m.reset_baseline()!
		delta_ticks := (rng.next() % u64(1_000_000)) + u64(1)
		dur_ns := (rng.next() % u64(10_000_000_000)) + u64(1_000_000)
		prov.next_sample = RawCounterSample{
			raw_ticks:       cur_ticks
			mono_ns:         cur_ns
			clock_domain_id: 1
			quality:         .direct_calibrated
		}
		r0 := m.read()!
		cur_ticks += delta_ticks
		cur_ns += dur_ns
		prov.next_sample = RawCounterSample{
			raw_ticks:       cur_ticks
			mono_ns:         cur_ns
			clock_domain_id: 1
			quality:         .direct_calibrated
		}
		r1 := m.read()!
		smp := measure_delta(r0, r1, zero_p, 0.0, .gross_no_idle_subtraction)!
		p := smp.average_power()!
		expected_w := (f64(delta_ticks) * j_per_tick) / (f64(dur_ns) * 1e-9)
		assert math.abs(p.watts() - expected_w) <= 1e-12 * math.max(1.0, expected_w)
	}
}

// Independent BFS ancestry-matrix oracle for MeasureScope antichain non-overlap.
fn oracle_has_overlap(doms []Domain, sample_ids []u32) bool {
	n := doms.len
	// Build adjacency: adj[parent_idx][child_idx] = true
	mut reach := []bool{len: n * n, init: false}
	defer {
		unsafe { reach.free() }
	}
	for c := 0; c < n; c++ {
		if doms[c].has_parent {
			for p := 0; p < n; p++ {
				if doms[p].id == doms[c].parent_id {
					reach[p * n + c] = true
				}
			}
		}
	}
	// Transitive closure (Floyd-Warshall)
	for k := 0; k < n; k++ {
		for i := 0; i < n; i++ {
			if reach[i * n + k] {
				for j := 0; j < n; j++ {
					if reach[k * n + j] {
						reach[i * n + j] = true
					}
				}
			}
		}
	}
	for i := 0; i < sample_ids.len; i++ {
		for j := i + 1; j < sample_ids.len; j++ {
			if sample_ids[i] == sample_ids[j] {
				return true
			}
			mut idx_i := -1
			mut idx_j := -1
			for d := 0; d < n; d++ {
				if doms[d].id == sample_ids[i] {
					idx_i = d
				}
				if doms[d].id == sample_ids[j] {
					idx_j = d
				}
			}
			if idx_i < 0 || idx_j < 0 {
				return true
			}
			if reach[idx_i * n + idx_j] || reach[idx_j * n + idx_i] {
				return true
			}
		}
	}
	return false
}

fn run_antichain_oracle_iter(mut scope MeasureScope, doms []Domain, mask int) ! {
	mut ids := []u32{cap: 6}
	unsafe { ids.flags.set(.noslices) }
	defer {
		unsafe { ids.free() }
	}
	mut smps := []EnergySample{cap: 6}
	unsafe { smps.flags.set(.noslices) }
	defer {
		unsafe { smps.free() }
	}
	mut expected_net := 0.0
	for i := 0; i < 6; i++ {
		if (mask & (1 << i)) != 0 {
			e_val := f64(i + 1) * 2.5
			expected_net += e_val
			ids << doms[i].id
			smps << EnergySample{
				domain:          doms[i]
				gross_energy:    new_energy_joules(e_val)!
				net_energy:      new_energy_joules(e_val)!
				idle_energy:     new_energy_joules(0.0)!
				start_mono_ns:   1_000_000
				end_mono_ns:     2_000_000
				duration_ns:     1_000_000
				clock_domain_id: 1
				idle_policy:     .gross_no_idle_subtraction
				quality:         .direct_calibrated
				uncertainty_rel: 0.01
			}
		}
	}
	has_ov := oracle_has_overlap(doms, ids)
	if res := scope.sum_non_overlapping(smps) {
		assert !has_ov
		assert math.abs(res.net_energy.joules() - expected_net) <= 1e-12
	} else {
		assert has_ov
		assert errors.code_of(err) == err_overlapping_domains
		errors.destroy_error(err)
	}
}

fn test_law_measure_scope_antichain_oracle() ! {
	// Tree: 1 -> {2 -> {4, 5}, 3 -> {6}}
	mut doms := []Domain{cap: 6}
	unsafe { doms.flags.set(.noslices) }
	defer {
		unsafe { doms.free() }
	}
	doms << new_domain(1, .system, 0, false)!
	doms << new_domain(2, .package, 1, true)!
	doms << new_domain(3, .package, 1, true)!
	doms << new_domain(4, .core, 2, true)!
	doms << new_domain(5, .core, 2, true)!
	doms << new_domain(6, .dram, 3, true)!

	mut scope := new_measure_scope(doms)!
	defer {
		scope.destroy()
	}

	mut rng := LcgRng{
		s: u64(0xdeadbeefcafebabe)
	}
	for _ in 0 .. 60 {
		mask := int(rng.next() & u64(0x3f))
		if mask == 0 {
			continue
		}
		run_antichain_oracle_iter(mut scope, doms, mask)!
	}
}

fn test_law_meter_error_atomicity_snapshot() ! {
	d := new_domain(1, .package, 0, false)!
	mut prov := LawStubProvider{
		next_sample: RawCounterSample{
			raw_ticks:       100
			mono_ns:         1_000_000_000
			clock_domain_id: 1
			quality:         .direct_calibrated
		}
	}
	mut m := new_meter(MeterConfig{
		domain:                      d
		counter:                     CounterSpec{
			width_bits:             16
			max_raw:                u64(0xffff)
			joules_per_tick:        0.5
			wrap_policy:            .reject_wrap
			max_sample_interval_ns: 2_000_000_000
		}
		read_fn:                     law_stub_read
		user_data:                   voidptr(&prov)
		clock_domain_id:             1
		calibration_uncertainty_rel: 0.01
	})!
	_ = m.read()!
	prov.next_sample = RawCounterSample{
		raw_ticks:       120
		mono_ns:         2_000_000_000
		clock_domain_id: 1
		quality:         .direct_calibrated
	}
	_ = m.read()!

	// Snapshot internal state before invalid reads
	snap_has := m.has_prev
	snap_raw := m.prev_raw
	snap_mono := m.prev_mono_ns
	snap_cum := m.cumulative_j
	snap_wraps := m.wrap_count

	bad_samples := [
		RawCounterSample{
			raw_ticks:       130
			mono_ns:         2_500_000_000
			clock_domain_id: 1
			quality:         .unavailable
		},
		RawCounterSample{
			raw_ticks:       130
			mono_ns:         1_500_000_000
			clock_domain_id: 1
			quality:         .direct_calibrated
		},
		RawCounterSample{
			raw_ticks:       130
			mono_ns:         2_500_000_000
			clock_domain_id: 9
			quality:         .direct_calibrated
		},
		RawCounterSample{
			raw_ticks:       50
			mono_ns:         2_500_000_000
			clock_domain_id: 1
			quality:         .direct_calibrated
		},
		RawCounterSample{
			raw_ticks:       70000
			mono_ns:         2_500_000_000
			clock_domain_id: 1
			quality:         .direct_calibrated
		},
	]
	defer {
		unsafe { bad_samples.free() }
	}
	for bs in bad_samples {
		prov.next_sample = bs
		if _ := m.read() {
			assert false
		} else {
			errors.destroy_error(err)
		}
		assert m.has_prev == snap_has
		assert m.prev_raw == snap_raw
		assert m.prev_mono_ns == snap_mono
		assert m.cumulative_j == snap_cum
		assert m.wrap_count == snap_wraps
	}
}
