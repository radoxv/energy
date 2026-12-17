module carbon

import base.clock
import base.errors
import energy
import math

fn make_ts(sec i64, nsec int) !clock.Timestamp {
	return clock.new_timestamp(sec, nsec, 0, .utc_z, 9, .manual)
}

fn make_sample_intensity(gco2e f64, region_code string, method AccountingMethod, obs_sec i64, obs_nsec int, max_age i64) !Intensity {
	t0 := make_ts(1700000000, 0)!
	t1 := make_ts(1700003600, 0)!
	win := new_time_window(t0, t1)!
	obs := make_ts(obs_sec, obs_nsec)!
	return new_intensity(IntensityConfig{
		gco2e_per_kwh:   gco2e
		uncertainty_rel: 0.1
		region:          Region{
			code:          region_code
			boundary_kind: .grid_zone
		}
		window:          win
		method:          method
		source_tag:      'grid-feed-v1'
		max_age_sec:     max_age
		observed_at:     obs
	})
}

fn test_time_window_ordering_and_extreme_bounds() ! {
	t_min := make_ts(min_i64, 0)!
	t_max := make_ts(max_i64, 0)!
	w_ext := new_time_window(t_min, t_max)!
	assert w_ext.is_valid()
	dur_ext := w_ext.duration_seconds()!
	assert math.is_finite(dur_ext)
	assert dur_ext > 1.8e19

	// 1 ns crossing second boundary
	t_a := make_ts(1000, 999_999_999)!
	t_b := make_ts(1001, 0)!
	w_ns := new_time_window(t_a, t_b)!
	assert math.abs(w_ns.duration_seconds()! - 1e-9) < 1e-18

	// Inverted and equal windows rejected
	if _ := new_time_window(t_b, t_a) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_window
		errors.destroy_error(err)
	}
	if _ := new_time_window(t_a, t_a) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_window
		errors.destroy_error(err)
	}
	// Uninitialized TimeWindow fails closed
	w_zero := TimeWindow{}
	assert !w_zero.is_valid()
	if _ := w_zero.duration_seconds() {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
}

fn test_unset_enums_and_invalid_configs_fail_closed() ! {
	t0 := make_ts(1700000000, 0)!
	t1 := make_ts(1700003600, 0)!
	win := new_time_window(t0, t1)!

	// BoundaryKind.unset
	if _ := (Region{
		code:          'US-CAL'
		boundary_kind: .unset
	}).validate() {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}

	// AccountingMethod.unset
	if _ := new_intensity(IntensityConfig{
		gco2e_per_kwh:   250.0
		uncertainty_rel: 0.05
		region:          Region{
			code:          'US-CAL'
			boundary_kind: .grid_zone
		}
		window:          win
		method:          .unset
		source_tag:      'watttime'
		max_age_sec:     300
		observed_at:     t0
	}) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	// Negative / NaN gco2e_per_kwh
	if _ := new_intensity(IntensityConfig{
		gco2e_per_kwh:   -1.0
		uncertainty_rel: 0.05
		region:          Region{
			code:          'US-CAL'
			boundary_kind: .grid_zone
		}
		window:          win
		method:          .location_based
		source_tag:      'watttime'
		max_age_sec:     300
		observed_at:     t0
	}) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	if _ := new_intensity(IntensityConfig{
		gco2e_per_kwh:   math.nan()
		uncertainty_rel: 0.05
		region:          Region{
			code:          'US-CAL'
			boundary_kind: .grid_zone
		}
		window:          win
		method:          .location_based
		source_tag:      'watttime'
		max_age_sec:     300
		observed_at:     t0
	}) {
		assert false
	} else {
		assert errors.code_of(err) == err_nan_or_inf
		errors.destroy_error(err)
	}

	// FreshnessPolicy.unset
	inten := make_sample_intensity(300.0, 'US-CAL', .location_based, 1700000000, 0, 300)!
	usage := energy.energy_from_kwh(1.0)!
	if _ := compute_operational(usage, inten, t0, .unset) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}
}

fn test_freshness_stale_vs_future_and_second_boundary() ! {
	inten := make_sample_intensity(300.0, 'EU-DE', .location_based, 1000, 500_000_000,
		60)!

	// Exact same instant -> fresh
	assert inten.is_fresh(make_ts(1000, 500_000_000)!)!

	// 1 ns before max_age_sec boundary (crossing second boundary) -> fresh
	assert inten.is_fresh(make_ts(1060, 499_999_999)!)!

	// Exact max_age_sec boundary -> fresh
	assert inten.is_fresh(make_ts(1060, 500_000_000)!)!

	// 1 ns past max_age_sec -> stale
	assert !inten.is_fresh(make_ts(1060, 500_000_001)!)!

	// 1 ns in the future -> err_future_timestamp
	if _ := inten.is_fresh(make_ts(1000, 499_999_999)!) {
		assert false
	} else {
		assert errors.code_of(err) == err_future_timestamp
		assert errors.category_of(err) == .invalid_input
		errors.destroy_error(err)
	}

	// Even with allow_stale, future-dated observation is rejected
	usage := energy.energy_from_kwh(2.0)!
	if _ := compute_operational(usage, inten, make_ts(999, 999_999_999)!, .allow_stale) {
		assert false
	} else {
		assert errors.code_of(err) == err_future_timestamp
		errors.destroy_error(err)
	}

	// Stale with require_fresh -> err_stale_intensity (.unavailable)
	stale_as_of := make_ts(1060, 500_000_001)!
	if _ := compute_operational(usage, inten, stale_as_of, .require_fresh) {
		assert false
	} else {
		assert errors.code_of(err) == err_stale_intensity
		assert errors.category_of(err) == .unavailable
		errors.destroy_error(err)
	}

	// Stale with allow_stale -> succeeds
	op_stale_ok := compute_operational(usage, inten, stale_as_of, .allow_stale)!
	assert math.abs(op_stale_ok.gco2e - 600.0) < 1e-12
}

fn test_operational_emissions_and_unit_quantities() ! {
	inten := make_sample_intensity(300.0, 'US-EAST', .market_based_residual, 1700000000,
		0, 600)!
	usage := energy.energy_from_kwh(2.5)!
	as_of := make_ts(1700000100, 0)!
	op := compute_operational(usage, inten, as_of, .require_fresh)!
	assert math.abs(op.energy_kwh - 2.5) < 1e-12
	assert math.abs(op.intensity_gco2e_per_kwh - 300.0) < 1e-12
	assert math.abs(op.gco2e - 750.0) < 1e-12
	assert math.abs(op.lower_gco2e - 675.0) < 1e-12
	assert math.abs(op.upper_gco2e - 825.0) < 1e-12
	assert op.method == .market_based_residual
	assert op.region_tag.equals(energy.new_tag('US-EAST')!)

	qg := op.to_grams_quantity()!
	assert math.abs(qg.value() - 750.0) < 1e-12
	qkg := op.to_kilograms_quantity()!
	assert math.abs(qkg.value() - 0.75) < 1e-12
}

fn test_embodied_methods_and_contradictory_inputs() ! {
	// 1. time_share
	a_ts := compute_embodied(EmbodiedSpec{
		total_embodied_gco2e:    100000.0
		expected_lifespan_sec:   1000.0
		active_duration_sec:     5.0
		reserved_resource_share: 1.0
		method:                  .time_share
		assumptions_tag:         'te-100kg-3yr'
	})!
	assert math.abs(a_ts.gco2e - 500.0) < 1e-12
	assert math.abs(a_ts.time_ratio - 0.005) < 1e-12
	assert math.abs(a_ts.resource_share - 1.0) < 1e-12

	// 2. resource_share
	a_rs := compute_embodied(EmbodiedSpec{
		total_embodied_gco2e:    100000.0
		expected_lifespan_sec:   0.0
		active_duration_sec:     0.0
		reserved_resource_share: 0.25
		method:                  .resource_share
		assumptions_tag:         'quarter-node'
	})!
	assert math.abs(a_rs.gco2e - 25000.0) < 1e-12
	assert a_rs.time_ratio == 0.0
	assert math.abs(a_rs.resource_share - 0.25) < 1e-12

	// 3. time_and_resource_share
	a_tr := compute_embodied(EmbodiedSpec{
		total_embodied_gco2e:    100000.0
		expected_lifespan_sec:   1000.0
		active_duration_sec:     5.0
		reserved_resource_share: 0.5
		method:                  .time_and_resource_share
		assumptions_tag:         'shared-vm'
	})!
	assert math.abs(a_tr.gco2e - 250.0) < 1e-12
	assert math.abs(a_tr.time_ratio - 0.005) < 1e-12
	assert math.abs(a_tr.resource_share - 0.5) < 1e-12

	// Rejected contradictory inputs
	// AllocationMethod.unset
	if _ := compute_embodied(EmbodiedSpec{
		total_embodied_gco2e: 100.0
		method:               .unset
		assumptions_tag:      'x'
	}) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}
	// time_share with RS != 1.0
	if _ := compute_embodied(EmbodiedSpec{
		total_embodied_gco2e:    1000.0
		expected_lifespan_sec:   100.0
		active_duration_sec:     10.0
		reserved_resource_share: 0.5
		method:                  .time_share
		assumptions_tag:         'bad-rs'
	}) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}
	// resource_share with non-zero lifespan
	if _ := compute_embodied(EmbodiedSpec{
		total_embodied_gco2e:    1000.0
		expected_lifespan_sec:   100.0
		active_duration_sec:     0.0
		reserved_resource_share: 0.5
		method:                  .resource_share
		assumptions_tag:         'bad-el'
	}) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}
	// Ti > EL
	if _ := compute_embodied(EmbodiedSpec{
		total_embodied_gco2e:    1000.0
		expected_lifespan_sec:   100.0
		active_duration_sec:     101.0
		reserved_resource_share: 1.0
		method:                  .time_share
		assumptions_tag:         'over-el'
	}) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}
}

fn test_sci_with_none_and_some_and_invalid_functional_unit() ! {
	inten := make_sample_intensity(300.0, 'US-WEST', .location_based, 1700000000, 0, 600)!
	usage := energy.energy_from_kwh(2.0)!
	as_of := make_ts(1700000050, 0)!
	cfg := SciConfig{
		functional_unit_count: 100.0
		functional_unit_label: 'requests'
		freshness_policy:      .require_fresh
	}

	// embodied == none
	rep_none := compute_sci(usage, inten, none, as_of, cfg)!
	assert !rep_none.has_embodied
	assert rep_none.embodied.gco2e == 0.0
	assert math.abs(rep_none.total_gco2e - 600.0) < 1e-12
	assert math.abs(rep_none.sci_gco2e_per_unit - 6.0) < 1e-12
	assert !rep_none.is_audited_ghg_inventory
	assert rep_none.functional_unit_tag.equals(energy.new_tag('requests')!)

	// embodied == some
	emb_spec := EmbodiedSpec{
		total_embodied_gco2e:    100000.0
		expected_lifespan_sec:   1000.0
		active_duration_sec:     5.0
		reserved_resource_share: 0.5
		method:                  .time_and_resource_share
		assumptions_tag:         'node-shared'
	}
	rep_some := compute_sci(usage, inten, emb_spec, as_of, cfg)!
	assert rep_some.has_embodied
	assert math.abs(rep_some.embodied.gco2e - 250.0) < 1e-12
	assert math.abs(rep_some.total_gco2e - 850.0) < 1e-12
	assert math.abs(rep_some.sci_gco2e_per_unit - 8.5) < 1e-12
	assert !rep_some.is_audited_ghg_inventory

	// Zero functional unit rejected
	bad_cfg := SciConfig{
		functional_unit_count: 0.0
		functional_unit_label: 'requests'
		freshness_policy:      .require_fresh
	}
	if _ := compute_sci(usage, inten, none, as_of, bad_cfg) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_functional_unit
		errors.destroy_error(err)
	}
}

fn test_aggregate_intensities_and_mismatches() ! {
	// Empty samples -> err_empty_samples
	mut empty := []Intensity{}
	defer {
		unsafe { empty.free() }
	}
	if _ := aggregate_intensities(empty) {
		assert false
	} else {
		assert errors.code_of(err) == err_empty_samples
		errors.destroy_error(err)
	}

	s1 := make_sample_intensity(100.0, 'DE', .location_based, 1700000000, 0, 300)!
	s2 := make_sample_intensity(200.0, 'DE', .location_based, 1700000100, 0, 300)!
	s3 := make_sample_intensity(300.0, 'DE', .location_based, 1700000200, 0, 300)!

	// Single sample -> std_dev == 0.0
	mut single := []Intensity{cap: 1}
	unsafe { single.flags.set(.noslices) }
	defer {
		unsafe { single.free() }
	}
	single << s1
	st1 := aggregate_intensities(single)!
	assert st1.count == u64(1)
	assert math.abs(st1.mean_gco2e_per_kwh - 100.0) < 1e-12
	assert st1.std_dev_gco2e_per_kwh == 0.0

	// Multi-sample stats
	mut multi := []Intensity{cap: 3}
	unsafe { multi.flags.set(.noslices) }
	defer {
		unsafe { multi.free() }
	}
	multi << s1
	multi << s2
	multi << s3
	st3 := aggregate_intensities(multi)!
	assert st3.count == u64(3)
	assert math.abs(st3.mean_gco2e_per_kwh - 200.0) < 1e-12
	assert math.abs(st3.min_gco2e_per_kwh - 100.0) < 1e-12
	assert math.abs(st3.max_gco2e_per_kwh - 300.0) < 1e-12
	assert math.abs(st3.std_dev_gco2e_per_kwh - 100.0) < 1e-12

	// Region mismatch -> err_region_mismatch
	s_fr := make_sample_intensity(50.0, 'FR', .location_based, 1700000200, 0, 300)!
	mut reg_bad := []Intensity{cap: 2}
	unsafe { reg_bad.flags.set(.noslices) }
	defer {
		unsafe { reg_bad.free() }
	}
	reg_bad << s1
	reg_bad << s_fr
	if _ := aggregate_intensities(reg_bad) {
		assert false
	} else {
		assert errors.code_of(err) == err_region_mismatch
		errors.destroy_error(err)
	}

	// Method mismatch -> err_method_mismatch
	s_marg := make_sample_intensity(400.0, 'DE', .marginal, 1700000200, 0, 300)!
	mut meth_bad := []Intensity{cap: 2}
	unsafe { meth_bad.flags.set(.noslices) }
	defer {
		unsafe { meth_bad.free() }
	}
	meth_bad << s1
	meth_bad << s_marg
	if _ := aggregate_intensities(meth_bad) {
		assert false
	} else {
		assert errors.code_of(err) == err_method_mismatch
		errors.destroy_error(err)
	}

	// Same region code ('EU-IT') but different boundary_kind -> err_region_mismatch
	t0 := make_ts(1700000000, 0)!
	t1 := make_ts(1700003600, 0)!
	win := new_time_window(t0, t1)!
	s_it_country := new_intensity(IntensityConfig{
		gco2e_per_kwh:   250.0
		uncertainty_rel: 0.1
		region:          Region{
			code:          'EU-IT'
			boundary_kind: .country
		}
		window:          win
		method:          .location_based
		source_tag:      'grid-feed-v1'
		max_age_sec:     300
		observed_at:     t0
	})!
	s_it_dc := new_intensity(IntensityConfig{
		gco2e_per_kwh:   260.0
		uncertainty_rel: 0.1
		region:          Region{
			code:          'EU-IT'
			boundary_kind: .datacenter
		}
		window:          win
		method:          .location_based
		source_tag:      'grid-feed-v1'
		max_age_sec:     300
		observed_at:     t0
	})!
	mut bnd_bad := []Intensity{cap: 2}
	unsafe { bnd_bad.flags.set(.noslices) }
	defer {
		unsafe { bnd_bad.free() }
	}
	bnd_bad << s_it_country
	bnd_bad << s_it_dc
	if _ := aggregate_intensities(bnd_bad) {
		assert false
	} else {
		assert errors.code_of(err) == err_region_mismatch
		errors.destroy_error(err)
	}
}

fn test_zero_value_operational_emissions_quantities_fail_closed() ! {
	zero_op := OperationalEmissions{}
	if _ := zero_op.to_grams_quantity() {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
	if _ := zero_op.to_kilograms_quantity() {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
}

fn test_aggregate_intensities_extreme_scale_underflow_and_negative_zero_normalization() ! {
	i0 := make_sample_intensity(0.0, 'DE', .location_based, 1700000000, 0, 300)!
	i_huge := make_sample_intensity(1e200, 'DE', .location_based, 1700000100, 0, 300)!
	mut extreme_hi := []Intensity{cap: 2}
	unsafe { extreme_hi.flags.set(.noslices) }
	defer {
		unsafe { extreme_hi.free() }
	}
	extreme_hi << i0
	extreme_hi << i_huge
	st_hi := aggregate_intensities(extreme_hi)!
	assert math.abs(st_hi.mean_gco2e_per_kwh - 5e199) <= 1e187
	assert math.abs(st_hi.std_dev_gco2e_per_kwh - math.sqrt(0.5) * 1e200) <= 1e187

	// Tiny intensities [0, 1e-200] must not underflow std_dev to 0.0.
	i_tiny := make_sample_intensity(1e-200, 'DE', .location_based, 1700000100, 0, 300)!
	mut extreme_lo := []Intensity{cap: 2}
	unsafe { extreme_lo.flags.set(.noslices) }
	defer {
		unsafe { extreme_lo.free() }
	}
	extreme_lo << i0
	extreme_lo << i_tiny
	st_lo := aggregate_intensities(extreme_lo)!
	assert math.abs(st_lo.mean_gco2e_per_kwh - 5e-201) <= 1e-213
	assert math.abs(st_lo.std_dev_gco2e_per_kwh - math.sqrt(0.5) * 1e-200) <= 1e-213

	// Extreme wide-range samples [1e-100, 1e308]: min and max must remain exact original values (not underflowed to 0.0).
	i_wide_lo := make_sample_intensity(1e-100, 'DE', .location_based, 1700000000, 0, 300)!
	i_wide_hi := make_sample_intensity(1e308, 'DE', .location_based, 1700000100, 0, 300)!
	mut wide := []Intensity{cap: 2}
	unsafe { wide.flags.set(.noslices) }
	defer {
		unsafe { wide.free() }
	}
	wide << i_wide_lo
	wide << i_wide_hi
	st_wide := aggregate_intensities(wide)!
	assert st_wide.min_gco2e_per_kwh == 1e-100
	assert st_wide.max_gco2e_per_kwh == 1e308

	// Operational emissions underflow guard: 1e-320 J * 1e308 gCO2e/kWh -> ~2.7778e-19 gCO2e.
	t0 := make_ts(1700000000, 0)!
	t1 := make_ts(1700003600, 0)!
	win := new_time_window(t0, t1)!
	i_max := make_sample_intensity(1e308, 'DE', .location_based, 1700000000, 0, 300)!
	op_sub := compute_operational(energy.new_energy_joules(1e-320)!, i_max, t0, .require_fresh)!
	expected_sub := (1e-320 * 1e308) / energy.joules_per_kwh
	assert math.abs(op_sub.gco2e - expected_sub) <= expected_sub * 1e-12

	// Embodied allocation underflow guard: TE=1e308, Ti=1e-100, EL=1e308 -> 1e-100 gCO2e;
	// and TE=1e-16, Ti=1e17, EL=1e308 -> 1e-307 (time_share) and 5e-308 (time_and_resource_share, RS=0.5).
	emb_sub := compute_embodied(EmbodiedSpec{
		total_embodied_gco2e:    1e308
		expected_lifespan_sec:   1e308
		active_duration_sec:     1e-100
		reserved_resource_share: 1.0
		method:                  .time_share
		assumptions_tag:         'sub-ratio'
	})!
	assert math.abs(emb_sub.gco2e - 1e-100) <= 1e-112
	emb_small_te := compute_embodied(EmbodiedSpec{
		total_embodied_gco2e:    1e-16
		expected_lifespan_sec:   1e308
		active_duration_sec:     1e17
		reserved_resource_share: 1.0
		method:                  .time_share
		assumptions_tag:         'small-te'
	})!
	assert math.abs(emb_small_te.gco2e - 1e-307) <= 1e-318
	emb_small_te_rs := compute_embodied(EmbodiedSpec{
		total_embodied_gco2e:    1e-16
		expected_lifespan_sec:   1e308
		active_duration_sec:     1e17
		reserved_resource_share: 0.5
		method:                  .time_and_resource_share
		assumptions_tag:         'small-te-rs'
	})!
	assert math.abs(emb_small_te_rs.gco2e - 5e-308) <= 1e-318

	// Negative zero intensity / embodied values must normalize to +0.0.
	i_neg0 := new_intensity(IntensityConfig{
		gco2e_per_kwh:   -0.0
		uncertainty_rel: -0.0
		region:          Region{
			code:          'DE'
			boundary_kind: .grid_zone
		}
		window:          win
		method:          .location_based
		source_tag:      'grid-feed-v1'
		max_age_sec:     300
		observed_at:     t0
	})!
	assert !math.signbit(i_neg0.gco2e_per_kwh)
	assert !math.signbit(i_neg0.uncertainty_rel)
	op := compute_operational(energy.energy_from_kwh(1.0)!, i_neg0, t0, .require_fresh)!
	assert !math.signbit(op.gco2e)
	assert !math.signbit(op.lower_gco2e)
	assert !math.signbit(op.upper_gco2e)

	// Positive total_embodied_gco2e * (-0.0) produces -0.0 without normalization of m.
	emb_neg0 := compute_embodied(EmbodiedSpec{
		total_embodied_gco2e:    1000.0
		expected_lifespan_sec:   1000.0
		active_duration_sec:     -0.0
		reserved_resource_share: 1.0
		method:                  .time_share
		assumptions_tag:         'zero-neg'
	})!
	assert !math.signbit(emb_neg0.gco2e)
	assert !math.signbit(emb_neg0.time_ratio)
}
