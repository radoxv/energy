module carbon

import base.clock
import energy
import math

struct CarbonLcg {
mut:
	s u64
}

fn (mut r CarbonLcg) next_unit_f64() f64 {
	r.s = r.s * u64(6364136223846793005) + u64(1442695040888963407)
	return f64(r.s & u64(0xffffffff)) / f64(u64(0xffffffff))
}

fn law_ts(sec i64, nsec int) !clock.Timestamp {
	return clock.new_timestamp(sec, nsec, 0, .utc_z, 9, .manual)
}

fn law_intensity(gco2e f64, unc f64) !Intensity {
	t0 := law_ts(1700000000, 0)!
	t1 := law_ts(1700003600, 0)!
	win := new_time_window(t0, t1)!
	return new_intensity(IntensityConfig{
		gco2e_per_kwh:   gco2e
		uncertainty_rel: unc
		region:          Region{
			code:          'US-LAW'
			boundary_kind: .grid_zone
		}
		window:          win
		method:          .location_based
		source_tag:      'law-oracle'
		max_age_sec:     3600
		observed_at:     t0
	})
}

fn test_law_operational_linearity_and_uncertainty_symmetry() ! {
	mut rng := CarbonLcg{
		s: u64(0x123456789abcdef1)
	}
	as_of := law_ts(1700000100, 0)!
	for _ in 0 .. 50 {
		e1_kwh := 0.1 + rng.next_unit_f64() * 100.0
		e2_kwh := 0.1 + rng.next_unit_f64() * 100.0
		i_val := rng.next_unit_f64() * 800.0
		unc := rng.next_unit_f64()
		inten := law_intensity(i_val, unc)!

		op1 := compute_operational(energy.energy_from_kwh(e1_kwh)!, inten, as_of, .require_fresh)!
		op2 := compute_operational(energy.energy_from_kwh(e2_kwh)!, inten, as_of, .require_fresh)!
		op_sum := compute_operational(energy.energy_from_kwh(e1_kwh + e2_kwh)!, inten,
			as_of, .require_fresh)!

		tol := 1e-11 * math.max(1.0, op_sum.gco2e)
		assert math.abs((op1.gco2e + op2.gco2e) - op_sum.gco2e) <= tol

		// Symmetric uncertainty band around gco2e (since unc in [0, 1], lower >= 0)
		assert op1.lower_gco2e >= 0.0
		assert op1.lower_gco2e <= op1.gco2e
		assert op1.gco2e <= op1.upper_gco2e
		half := op1.gco2e * unc
		assert math.abs((op1.upper_gco2e - op1.gco2e) - half) <= 1e-11 * math.max(1.0,
			op1.upper_gco2e)
		assert math.abs((op1.gco2e - op1.lower_gco2e) - half) <= 1e-11 * math.max(1.0,
			op1.gco2e)
	}
}

fn test_law_embodied_time_partition_additivity() ! {
	mut rng := CarbonLcg{
		s: u64(0xfeedfacecafebeef)
	}
	for _ in 0 .. 50 {
		te := 1000.0 + rng.next_unit_f64() * 1.0e6
		el := 1000.0 + rng.next_unit_f64() * 1.0e5
		ti_total := rng.next_unit_f64() * el
		frac := rng.next_unit_f64()
		ti1 := ti_total * frac
		ti2 := ti_total - ti1
		rs := 0.05 + rng.next_unit_f64() * 0.95

		// .time_share additivity
		a1 := compute_embodied(EmbodiedSpec{
			total_embodied_gco2e:    te
			expected_lifespan_sec:   el
			active_duration_sec:     ti1
			reserved_resource_share: 1.0
			method:                  .time_share
			assumptions_tag:         'law-ts'
		})!
		a2 := compute_embodied(EmbodiedSpec{
			total_embodied_gco2e:    te
			expected_lifespan_sec:   el
			active_duration_sec:     ti2
			reserved_resource_share: 1.0
			method:                  .time_share
			assumptions_tag:         'law-ts'
		})!
		a_sum := compute_embodied(EmbodiedSpec{
			total_embodied_gco2e:    te
			expected_lifespan_sec:   el
			active_duration_sec:     ti_total
			reserved_resource_share: 1.0
			method:                  .time_share
			assumptions_tag:         'law-ts'
		})!
		assert math.abs((a1.gco2e + a2.gco2e) - a_sum.gco2e) <= 1e-10 * math.max(1.0, a_sum.gco2e)

		// .time_and_resource_share additivity
		b1 := compute_embodied(EmbodiedSpec{
			total_embodied_gco2e:    te
			expected_lifespan_sec:   el
			active_duration_sec:     ti1
			reserved_resource_share: rs
			method:                  .time_and_resource_share
			assumptions_tag:         'law-trs'
		})!
		b2 := compute_embodied(EmbodiedSpec{
			total_embodied_gco2e:    te
			expected_lifespan_sec:   el
			active_duration_sec:     ti2
			reserved_resource_share: rs
			method:                  .time_and_resource_share
			assumptions_tag:         'law-trs'
		})!
		b_sum := compute_embodied(EmbodiedSpec{
			total_embodied_gco2e:    te
			expected_lifespan_sec:   el
			active_duration_sec:     ti_total
			reserved_resource_share: rs
			method:                  .time_and_resource_share
			assumptions_tag:         'law-trs'
		})!
		assert math.abs((b1.gco2e + b2.gco2e) - b_sum.gco2e) <= 1e-10 * math.max(1.0, b_sum.gco2e)
	}
}

fn test_law_gsf_sci_formula_identity() ! {
	mut rng := CarbonLcg{
		s: u64(0x0badc0de11223344)
	}
	as_of := law_ts(1700000100, 0)!
	for _ in 0 .. 50 {
		e_kwh := 0.01 + rng.next_unit_f64() * 50.0
		i_val := rng.next_unit_f64() * 600.0
		te := rng.next_unit_f64() * 50000.0
		el := 10000.0
		ti := rng.next_unit_f64() * el
		rs := 0.1 + rng.next_unit_f64() * 0.9
		r_units := 1.0 + rng.next_unit_f64() * 1000.0

		inten := law_intensity(i_val, 0.05)!
		emb_spec := EmbodiedSpec{
			total_embodied_gco2e:    te
			expected_lifespan_sec:   el
			active_duration_sec:     ti
			reserved_resource_share: rs
			method:                  .time_and_resource_share
			assumptions_tag:         'sci-oracle'
		}
		cfg := SciConfig{
			functional_unit_count: r_units
			functional_unit_label: 'tx'
			freshness_policy:      .require_fresh
		}
		rep := compute_sci(energy.energy_from_kwh(e_kwh)!, inten, emb_spec, as_of, cfg)!

		// Independent GSF SCI oracle: ((E * I) + (TE * (Ti / EL) * RS)) / R
		oracle_m := te * (ti / el) * rs
		oracle_sci := (e_kwh * i_val + oracle_m) / r_units
		assert math.abs(rep.sci_gco2e_per_unit - oracle_sci) <= 1e-11 * math.max(1.0, oracle_sci)
	}
}

fn test_law_aggregate_intensities_naive_oracle() ! {
	mut rng := CarbonLcg{
		s: u64(0x778899aabbccddee)
	}
	n := 12
	mut samples := []Intensity{cap: 12}
	unsafe { samples.flags.set(.noslices) }
	defer {
		unsafe { samples.free() }
	}
	mut vals := []f64{cap: 12}
	unsafe { vals.flags.set(.noslices) }
	defer {
		unsafe { vals.free() }
	}
	for _ in 0 .. n {
		v := 50.0 + rng.next_unit_f64() * 700.0
		vals << v
		samples << law_intensity(v, 0.05)!
	}

	got := aggregate_intensities(samples)!

	// Naive two-pass oracle
	mut sum := 0.0
	mut min_v := vals[0]
	mut max_v := vals[0]
	for v in vals {
		sum += v
		if v < min_v {
			min_v = v
		}
		if v > max_v {
			max_v = v
		}
	}
	mean_v := sum / f64(n)
	mut ss := 0.0
	for v in vals {
		d := v - mean_v
		ss += d * d
	}
	sd_v := math.sqrt(ss / f64(n - 1))

	assert got.count == u64(n)
	assert math.abs(got.mean_gco2e_per_kwh - mean_v) <= 1e-11 * math.max(1.0, mean_v)
	assert math.abs(got.min_gco2e_per_kwh - min_v) <= 1e-12
	assert math.abs(got.max_gco2e_per_kwh - max_v) <= 1e-12
	assert math.abs(got.std_dev_gco2e_per_kwh - sd_v) <= 1e-10 * math.max(1.0, sd_v)
}
