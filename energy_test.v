module energy

import base.errors
import math
import observe
import observe.meters
import sync.stdatomic
import time

struct MeasurementStart {
mut:
	ready u64
}

fn exercise_meter(step u64) !u64 {
	mut samples := []RawCounterSample{len: 129}
	defer {
		unsafe { samples.free() }
	}
	for i in 0 .. samples.len {
		samples[i] = RawCounterSample{
			raw_ticks:       step * u64(i)
			mono_ns:         1 + u64(i) * 1_000_000_000
			clock_domain_id: 1
			quality:         .direct_calibrated
		}
	}
	provider := &StubMeterProvider{
		samples: samples
	}
	defer {
		unsafe { free(provider) }
	}
	domain := new_domain(10, .package, 0, false)!
	spec := CounterSpec{
		width_bits:             16
		max_raw:                0xffff
		joules_per_tick:        1.0
		wrap_policy:            .single_wrap_modulo
		max_sample_interval_ns: 2_000_000_000
	}
	mut meter := new_meter(make_test_meter_cfg(domain, spec, provider))!
	initial := meter.read()!
	for i in 1 .. samples.len {
		end := meter.read()!
		sample := measure_delta(initial, end, Power{}, 0.0, .gross_no_idle_subtraction)!
		avg := sample.gross_average_power()!
		if sample.gross_energy.joules() != f64(step * u64(i))
			|| math.abs(avg.watts() - f64(step)) > 1e-12 {
			return 0
		}
	}
	return initial.meter_id
}

fn concurrent_measurements(start &MeasurementStart, step u64) u64 {
	stdatomic.add_u64(&start.ready, 1)
	for stdatomic.load_u64(&start.ready) != 2 {
		time.sleep(time.microsecond)
	}
	return exercise_meter(step) or {
		errors.destroy_error(err)
		0
	}
}

fn test_concurrent_measurements_use_independent_meters() {
	start := &MeasurementStart{}
	a := spawn concurrent_measurements(start, 2)
	b := spawn concurrent_measurements(start, 7)
	id_a := a.wait()
	id_b := b.wait()
	unsafe { free(start) }
	assert id_a > 0 && id_b > 0 && id_a != id_b
}

struct StubMeterProvider {
mut:
	samples []RawCounterSample
	idx     int
	fail_at int = -1
}

fn stub_meter_read(user_data voidptr) !RawCounterSample {
	mut st := unsafe { &StubMeterProvider(user_data) }
	if st.fail_at >= 0 && st.idx == st.fail_at {
		st.idx++
		return errors.new_literal(err_provider_failed, .unavailable, 'stub provider failure')
	}
	if st.idx >= st.samples.len {
		return errors.new_literal(err_provider_failed, .unavailable, 'no more stub samples')
	}
	s := st.samples[st.idx]
	st.idx++
	return s
}

fn make_test_meter_cfg(d Domain, spec CounterSpec, prov &StubMeterProvider) MeterConfig {
	return MeterConfig{
		domain:                      d
		counter:                     spec
		read_fn:                     stub_meter_read
		user_data:                   voidptr(prov)
		clock_domain_id:             1
		calibration_uncertainty_rel: 0.02
	}
}

fn test_tag_and_energy_power_basics() ! {
	t := new_tag('pkg-0')!
	assert !t.is_empty()
	assert t.len() == 5
	assert t.equals_str('pkg-0')
	t2 := new_tag('pkg-0')!
	assert t.equals(t2)

	mut small_buf := []u8{len: 4, init: u8(0xaa)}
	defer {
		unsafe { small_buf.free() }
	}
	if _ := t.format_into(mut small_buf) {
		assert false
	} else {
		assert errors.code_of(err) == err_buffer_too_small
		errors.destroy_error(err)
	}
	for b in small_buf {
		assert b == u8(0xaa)
	}

	mut ok_buf := []u8{len: 5, init: u8(0)}
	defer {
		unsafe { ok_buf.free() }
	}
	n := t.format_into(mut ok_buf)!
	assert n == 5
	assert ok_buf[0] == `p` && ok_buf[4] == `0`

	if _ := new_tag('') {
		assert false
	} else {
		errors.destroy_error(err)
	}
	if _ := new_tag('bad\nchar') {
		assert false
	} else {
		errors.destroy_error(err)
	}

	e_zero := Energy{}
	assert !e_zero.is_valid()
	assert math.is_nan(e_zero.joules())
	assert math.is_nan(e_zero.kwh())

	e_neg_zero := new_energy_joules(-0.0)!
	assert e_neg_zero.is_valid()
	assert e_neg_zero.joules() == 0.0
	assert !math.signbit(e_neg_zero.joules())

	e_kwh := energy_from_kwh(1.5)!
	assert math.abs(e_kwh.joules() - 5_400_000.0) < 1e-9
	q_e := e_kwh.to_quantity()!
	e_back := energy_from_quantity(q_e)!
	assert math.abs(e_back.kwh() - 1.5) < 1e-12

	bad_vals := [-1.0, math.nan(), math.inf(1), math.inf(-1)]
	defer {
		unsafe { bad_vals.free() }
	}
	for bad in bad_vals {
		if _ := new_energy_joules(bad) {
			assert false
		} else {
			errors.destroy_error(err)
		}
		if _ := new_power_watts(bad) {
			assert false
		} else {
			errors.destroy_error(err)
		}
	}

	p := power_from_kw(2.5)!
	assert math.abs(p.watts() - 2500.0) < 1e-9
	assert math.abs(p.kilowatts() - 2.5) < 1e-12
	e_int := p.energy_over(2 * time.second)!
	assert math.abs(e_int.joules() - 5000.0) < 1e-9
}

fn test_counter_delta_ticks_and_64bit_wrap() ! {
	spec64 := CounterSpec{
		width_bits:             64
		max_raw:                ~u64(0)
		joules_per_tick:        0.001
		wrap_policy:            .single_wrap_modulo
		max_sample_interval_ns: 60_000_000_000
	}
	d1, w1 := counter_delta_ticks(~u64(0), u64(0), spec64)!
	assert d1 == u64(1) && w1

	d2, w2 := counter_delta_ticks(u64(0), ~u64(0), spec64)!
	assert d2 == ~u64(0) && !w2

	d3, w3 := counter_delta_ticks(~u64(0), ~u64(0), spec64)!
	assert d3 == u64(0) && !w3

	d4, w4 := counter_delta_ticks(u64(1), u64(0), spec64)!
	assert d4 == ~u64(0) && w4

	spec_reject := CounterSpec{
		width_bits:             16
		max_raw:                u64(0xffff)
		joules_per_tick:        0.01
		wrap_policy:            .reject_wrap
		max_sample_interval_ns: 0
	}
	if _, _ := counter_delta_ticks(u64(65500), u64(100), spec_reject) {
		assert false
	} else {
		assert errors.code_of(err) == err_counter_wrap
		errors.destroy_error(err)
	}

	spec_unset := CounterSpec{
		width_bits:      32
		max_raw:         u64(0xffffffff)
		joules_per_tick: 0.01
		wrap_policy:     .unset
	}
	if _, _ := counter_delta_ticks(0, 1, spec_unset) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
}

fn test_meter_read_error_atomicity_and_reset() ! {
	d := new_domain(1, .package, 0, false)!
	spec := CounterSpec{
		width_bits:             16
		max_raw:                u64(0xffff)
		joules_per_tick:        0.1
		wrap_policy:            .single_wrap_modulo
		max_sample_interval_ns: 5_000_000_000
	}
	mut samples := []RawCounterSample{cap: 7}
	unsafe { samples.flags.set(.noslices) }
	defer {
		unsafe { samples.free() }
	}
	samples << RawCounterSample{
		raw_ticks:       100
		mono_ns:         1_000_000_000
		clock_domain_id: 1
		quality:         .direct_calibrated
	}
	// Unavailable -> err_unavailable
	samples << RawCounterSample{
		raw_ticks:       150
		mono_ns:         2_000_000_000
		clock_domain_id: 1
		quality:         .unavailable
	}
	// Clock regression -> err_clock_regression
	samples << RawCounterSample{
		raw_ticks:       150
		mono_ns:         900_000_000
		clock_domain_id: 1
		quality:         .direct_calibrated
	}
	// Clock domain mismatch -> err_clock_domain_mismatch
	samples << RawCounterSample{
		raw_ticks:       150
		mono_ns:         2_000_000_000
		clock_domain_id: 2
		quality:         .direct_calibrated
	}
	// Interval exceeded -> err_counter_wrap
	samples << RawCounterSample{
		raw_ticks:       150
		mono_ns:         7_000_000_000
		clock_domain_id: 1
		quality:         .direct_calibrated
	}
	// Raw out of bounds -> err_invalid_input
	samples << RawCounterSample{
		raw_ticks:       70000
		mono_ns:         2_000_000_000
		clock_domain_id: 1
		quality:         .direct_calibrated
	}
	// Valid wrap -> succeeds with delta = (65535 - 100) + 10 + 1 = 65446
	samples << RawCounterSample{
		raw_ticks:       10
		mono_ns:         2_000_000_000
		clock_domain_id: 1
		quality:         .direct_uncalibrated
	}

	mut prov := StubMeterProvider{
		samples: samples
	}
	mut m := new_meter(make_test_meter_cfg(d, spec, &prov))!
	assert m.is_valid()
	assert !m.has_reading()

	r0 := m.read()!
	assert r0.meter_id != 0
	assert r0.baseline_gen == 1
	assert !r0.has_delta
	assert !r0.delta_energy.is_valid()
	assert r0.energy.joules() == 0.0
	assert m.has_reading()

	expected_errs := [err_unavailable, err_clock_regression, err_clock_domain_mismatch,
		err_counter_wrap, err_invalid_input]
	defer {
		unsafe { expected_errs.free() }
	}
	for code in expected_errs {
		if _ := m.read() {
			assert false
		} else {
			assert errors.code_of(err) == code
			errors.destroy_error(err)
		}
		assert m.wrap_count() == 0
	}

	r1 := m.read()!
	assert r1.has_delta
	assert r1.wrapped
	assert m.wrap_count() == 1
	assert math.abs(r1.delta_energy.joules() - 6544.6) < 1e-6

	// measure_delta across reset_baseline must fail
	m.reset_baseline()!
	assert !m.has_reading()
	assert m.wrap_count() == 0

	mut s2 := []RawCounterSample{cap: 1}
	unsafe { s2.flags.set(.noslices) }
	defer {
		unsafe { s2.free() }
	}
	s2 << RawCounterSample{
		raw_ticks:       20
		mono_ns:         3_000_000_000
		clock_domain_id: 1
		quality:         .direct_calibrated
	}
	prov.samples = s2
	prov.idx = 0
	r2 := m.read()!
	assert r2.baseline_gen == 2

	idle := new_power_watts(0.0)!
	if _ := measure_delta(r1, r2, idle, 0.0, .gross_no_idle_subtraction) {
		assert false
	} else {
		assert errors.code_of(err) == err_domain_mismatch
		errors.destroy_error(err)
	}
}

fn test_measure_delta_and_average_power() ! {
	d := new_domain(10, .package, 0, false)!
	e0 := new_energy_joules(10.0)!
	e1 := new_energy_joules(46.0)!
	r0 := Reading{
		meter_id:        100
		baseline_gen:    1
		domain:          d
		energy:          e0
		mono_ns:         1_000_000_000
		clock_domain_id: 1
		quality:         .direct_calibrated
		uncertainty_rel: 0.03
	}
	r1 := Reading{
		meter_id:        100
		baseline_gen:    1
		domain:          d
		energy:          e1
		mono_ns:         3_000_000_000
		clock_domain_id: 1
		quality:         .model_estimated
		uncertainty_rel: 0.04
	}
	idle := new_power_watts(2.0)!
	smp := measure_delta(r0, r1, idle, 0.03, .net_subtract_idle_strict)!
	assert math.abs(smp.gross_energy.joules() - 36.0) < 1e-12
	assert math.abs(smp.idle_energy.joules() - 4.0) < 1e-12
	assert math.abs(smp.net_energy.joules() - 32.0) < 1e-12
	assert smp.quality == .model_estimated
	expected_unc := math.sqrt((36.0 * 0.04) * (36.0 * 0.04) + (4.0 * 0.03) * (4.0 * 0.03)) / 32.0
	assert math.abs(smp.uncertainty_rel - expected_unc) < 1e-12

	avg_net := smp.average_power()!
	avg_gross := smp.gross_average_power()!
	assert math.abs(avg_net.watts() - 16.0) < 1e-12
	assert math.abs(avg_gross.watts() - 18.0) < 1e-12

	// 100 J gross - 99 J idle at 1% each -> abs_net ≈ 1.4071247 J / 1.0 J (~1.407 > 1.0)
	r100_0 := Reading{
		meter_id:        101
		baseline_gen:    1
		domain:          d
		energy:          new_energy_joules(0.0)!
		mono_ns:         1_000_000_000
		clock_domain_id: 1
		quality:         .direct_calibrated
		uncertainty_rel: 0.01
	}
	r100_1 := Reading{
		meter_id:        101
		baseline_gen:    1
		domain:          d
		energy:          new_energy_joules(100.0)!
		mono_ns:         2_000_000_000
		clock_domain_id: 1
		quality:         .direct_calibrated
		uncertainty_rel: 0.01
	}
	idle99 := new_power_watts(99.0)!
	smp100 := measure_delta(r100_0, r100_1, idle99, 0.01, .net_subtract_idle_strict)!
	assert math.abs(smp100.net_energy.joules() - 1.0) < 1e-12
	expected_100 := math.sqrt(1.0 * 1.0 + 0.99 * 0.99)
	assert math.abs(smp100.uncertainty_rel - expected_100) < 1e-12
	assert smp100.uncertainty_rel > 1.4

	// Strict underflow
	big_idle := new_power_watts(50.0)!
	if _ := measure_delta(r0, r1, big_idle, 0.0, .net_subtract_idle_strict) {
		assert false
	} else {
		assert errors.code_of(err) == err_underflow
		errors.destroy_error(err)
	}
	// Clamped underflow yields 0.0 net and NaN relative uncertainty when abs_net > 0
	clamped := measure_delta(r0, r1, big_idle, 0.0, .net_subtract_idle_clamped)!
	assert clamped.net_energy.joules() == 0.0
	assert math.is_nan(clamped.uncertainty_rel)
}

fn test_exact_128bit_ticks_above_2_pow_53_and_distinct_meter_ids() ! {
	d := new_domain(20, .package, 0, false)!
	spec := CounterSpec{
		width_bits:             64
		max_raw:                ~u64(0)
		joules_per_tick:        1.0
		wrap_policy:            .single_wrap_modulo
		max_sample_interval_ns: 60_000_000_000
	}
	t53 := u64(1) << 53
	mut samples := []RawCounterSample{cap: 3}
	unsafe { samples.flags.set(.noslices) }
	defer {
		unsafe { samples.free() }
	}
	samples << RawCounterSample{
		raw_ticks:       0
		mono_ns:         1_000_000_000
		clock_domain_id: 1
		quality:         .direct_calibrated
	}
	samples << RawCounterSample{
		raw_ticks:       t53
		mono_ns:         2_000_000_000
		clock_domain_id: 1
		quality:         .direct_calibrated
	}
	samples << RawCounterSample{
		raw_ticks:       t53 + u64(1)
		mono_ns:         3_000_000_000
		clock_domain_id: 1
		quality:         .direct_calibrated
	}

	mut prov := StubMeterProvider{
		samples: samples
	}
	cfg := make_test_meter_cfg(d, spec, &prov)
	mut m1 := new_meter(cfg)!
	m2 := new_meter(cfg)!
	assert m1.id != 0 && m2.id != 0
	assert m1.id != m2.id

	r0 := m1.read()!
	r1 := m1.read()!
	r2 := m1.read()!
	zero_p := new_power_watts(0.0)!
	smp12 := measure_delta(r1, r2, zero_p, 0.0, .gross_no_idle_subtraction)!
	assert smp12.gross_energy.joules() == 1.0
	smp02 := measure_delta(r0, r2, zero_p, 0.0, .gross_no_idle_subtraction)!
	assert smp02.gross_energy.joules() == f64(t53 + u64(1))
}

fn test_measure_scope_antichain_cycle_and_meters_export() ! {
	sys := new_domain(1, .system, 0, false)!
	pkg := new_domain(2, .package, 1, true)!
	core0 := new_domain(3, .core, 2, true)!
	dram := new_domain(4, .dram, 1, true)!

	mut doms := []Domain{cap: 4}
	unsafe { doms.flags.set(.noslices) }
	defer {
		unsafe { doms.free() }
	}
	doms << sys
	doms << pkg
	doms << core0
	doms << dram

	mut scope := new_measure_scope(doms)!
	defer {
		scope.destroy()
	}
	assert scope.is_valid()
	assert scope.len() == 4
	assert scope.contains_domain(3)
	assert !scope.contains_domain(99)
	assert scope.is_ancestor(1, 3)
	assert scope.is_ancestor(2, 3)
	assert !scope.is_ancestor(3, 2)
	assert !scope.is_ancestor(3, 4)

	s_core := EnergySample{
		domain:          core0
		gross_energy:    new_energy_joules(30.0)!
		net_energy:      new_energy_joules(25.0)!
		idle_energy:     new_energy_joules(5.0)!
		start_mono_ns:   1_000_000_000
		end_mono_ns:     3_000_000_000
		duration_ns:     2_000_000_000
		clock_domain_id: 1
		idle_policy:     .net_subtract_idle_strict
		quality:         .direct_calibrated
		uncertainty_rel: 0.01
	}
	s_dram := EnergySample{
		domain:          dram
		gross_energy:    new_energy_joules(20.0)!
		net_energy:      new_energy_joules(20.0)!
		idle_energy:     new_energy_joules(0.0)!
		start_mono_ns:   1_000_000_000
		end_mono_ns:     3_000_000_000
		duration_ns:     2_000_000_000
		clock_domain_id: 1
		idle_policy:     .gross_no_idle_subtraction
		quality:         .model_estimated
		uncertainty_rel: 0.05
	}
	mut ok_samples := []EnergySample{cap: 2}
	unsafe { ok_samples.flags.set(.noslices) }
	defer {
		unsafe { ok_samples.free() }
	}
	ok_samples << s_core
	ok_samples << s_dram

	total := scope.sum_non_overlapping(ok_samples)!
	assert math.abs(total.gross_energy.joules() - 50.0) < 1e-12
	assert math.abs(total.net_energy.joules() - 45.0) < 1e-12
	assert total.worst_quality == .model_estimated
	assert total.domain_count == 2

	// High (> 1.0) and NaN uncertainty_rel propagation in sum_non_overlapping
	s_dram_hi := EnergySample{
		domain:          dram
		gross_energy:    new_energy_joules(100.0)!
		net_energy:      new_energy_joules(1.0)!
		idle_energy:     new_energy_joules(99.0)!
		start_mono_ns:   1_000_000_000
		end_mono_ns:     3_000_000_000
		duration_ns:     2_000_000_000
		clock_domain_id: 1
		idle_policy:     .net_subtract_idle_strict
		quality:         .direct_calibrated
		uncertainty_rel: 1.407
	}
	mut hi_samples := []EnergySample{cap: 2}
	unsafe { hi_samples.flags.set(.noslices) }
	defer {
		unsafe { hi_samples.free() }
	}
	hi_samples << s_core
	hi_samples << s_dram_hi
	tot_hi := scope.sum_non_overlapping(hi_samples)!
	assert math.abs(tot_hi.uncertainty_rel - 1.407) < 1e-12

	s_dram_nan := EnergySample{
		domain:          dram
		gross_energy:    new_energy_joules(20.0)!
		net_energy:      new_energy_joules(0.0)!
		idle_energy:     new_energy_joules(20.0)!
		start_mono_ns:   1_000_000_000
		end_mono_ns:     3_000_000_000
		duration_ns:     2_000_000_000
		clock_domain_id: 1
		idle_policy:     .net_subtract_idle_clamped
		quality:         .direct_calibrated
		uncertainty_rel: math.nan()
	}
	mut nan_samples := []EnergySample{cap: 2}
	unsafe { nan_samples.flags.set(.noslices) }
	defer {
		unsafe { nan_samples.free() }
	}
	nan_samples << s_core
	nan_samples << s_dram_nan
	tot_nan := scope.sum_non_overlapping(nan_samples)!
	assert math.is_nan(tot_nan.uncertainty_rel)

	// Overlap: pkg (ancestor) + core0 (descendant)
	s_pkg := EnergySample{
		domain:          pkg
		gross_energy:    new_energy_joules(35.0)!
		net_energy:      new_energy_joules(30.0)!
		idle_energy:     new_energy_joules(5.0)!
		start_mono_ns:   1_000_000_000
		end_mono_ns:     3_000_000_000
		duration_ns:     2_000_000_000
		clock_domain_id: 1
		idle_policy:     .net_subtract_idle_strict
		quality:         .direct_calibrated
		uncertainty_rel: 0.01
	}
	mut overlap_samples := []EnergySample{cap: 2}
	unsafe { overlap_samples.flags.set(.noslices) }
	defer {
		unsafe { overlap_samples.free() }
	}
	overlap_samples << s_pkg
	overlap_samples << s_core
	if _ := scope.sum_non_overlapping(overlap_samples) {
		assert false
	} else {
		assert errors.code_of(err) == err_overlapping_domains
		errors.destroy_error(err)
	}

	// Idempotent destroy
	scope.destroy()
	scope.destroy()
	assert !scope.is_valid()

	// Cycle rejection
	c1 := new_domain(11, .package, 12, true)!
	c2 := new_domain(12, .core, 11, true)!
	mut cyc := []Domain{cap: 2}
	unsafe { cyc.flags.set(.noslices) }
	defer {
		unsafe { cyc.free() }
	}
	cyc << c1
	cyc << c2
	if mut bad_scope := new_measure_scope(cyc) {
		bad_scope.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_overlapping_domains
		errors.destroy_error(err)
	}

	// observe.meters export
	sk := ['secret']
	sv := ['secret=']
	defer {
		unsafe {
			(&array(&sk)).free()
			(&array(&sv)).free()
		}
	}
	mut red := observe.new_redactor(observe.RedactionConfig{
		policy:                     errors.RedactionPolicy{
			sensitive_keys: sk
			replacement:    '[REDACTED]'
		}
		sensitive_value_substrings: sv
		max_key_bytes:              64
		max_value_bytes:            256
		max_input_bytes:            1024
		value_overflow:             .reject
	})!
	defer {
		red.destroy()
	}
	red_ref := red.ref()!
	mut reg := meters.new_registry(meters.RegistryConfig{
		max_metrics:           8
		max_series_per_metric: 8
		max_total_series:      16
		max_labels_per_series: 4
		max_label_key_bytes:   32
		max_label_value_bytes: 64
		max_histogram_buckets: 8
		overflow_policy:       .reject
		redactor:              red_ref
	})!
	defer {
		reg.destroy()
	}
	eh := reg.register_gauge('energy_net_joules', 'J', 'net energy')!
	ph := reg.register_gauge('energy_avg_power_watts', 'W', 'avg power')!
	labels := [meters.Label{
		key:   'domain'
		value: 'core0'
	}]
	defer {
		unsafe { labels.free() }
	}
	record_sample_to_meters(&reg, eh, ph, labels, s_core)!
	// Reject .unset and .unavailable quality before gauge_set
	s_unset := EnergySample{
		domain:          core0
		gross_energy:    new_energy_joules(10.0)!
		net_energy:      new_energy_joules(10.0)!
		idle_energy:     new_energy_joules(0.0)!
		start_mono_ns:   1_000_000_000
		end_mono_ns:     2_000_000_000
		duration_ns:     1_000_000_000
		clock_domain_id: 1
		idle_policy:     .gross_no_idle_subtraction
		quality:         .unset
		uncertainty_rel: 0.01
	}
	if _ := record_sample_to_meters(&reg, eh, ph, labels, s_unset) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}
	s_unavail := EnergySample{
		domain:          core0
		gross_energy:    new_energy_joules(10.0)!
		net_energy:      new_energy_joules(10.0)!
		idle_energy:     new_energy_joules(0.0)!
		start_mono_ns:   1_000_000_000
		end_mono_ns:     2_000_000_000
		duration_ns:     1_000_000_000
		clock_domain_id: 1
		idle_policy:     .gross_no_idle_subtraction
		quality:         .unavailable
		uncertainty_rel: 0.01
	}
	if _ := record_sample_to_meters(&reg, eh, ph, labels, s_unavail) {
		assert false
	} else {
		assert errors.code_of(err) == err_unavailable
		errors.destroy_error(err)
	}
	mut snap := reg.snapshot()!
	defer {
		snap.destroy()
	}
	assert snap.metrics.len == 2
	mut got_energy := false
	mut got_power := false
	for met in snap.metrics {
		if met.name == 'energy_net_joules' {
			assert math.abs(met.series[0].gauge_val - 25.0) < 1e-12
			got_energy = true
		} else if met.name == 'energy_avg_power_watts' {
			assert math.abs(met.series[0].gauge_val - 12.5) < 1e-12
			got_power = true
		}
	}
	assert got_energy && got_power
}

fn test_measure_delta_extreme_scale_uncertainty_and_sample_quality_guard() ! {
	d := new_domain(30, .package, 0, false)!
	mut doms := []Domain{cap: 1}
	unsafe { doms.flags.set(.noslices) }
	defer {
		unsafe { doms.free() }
	}
	doms << d
	mut scope := new_measure_scope(doms)!
	defer {
		scope.destroy()
	}

	// Large energy (1e200 J): direct squaring overflows to +Inf, breaking sum_non_overlapping.
	r0 := Reading{
		meter_id:        301
		baseline_gen:    1
		domain:          d
		energy:          new_energy_joules(0.0)!
		mono_ns:         1_000_000_000
		clock_domain_id: 1
		quality:         .direct_calibrated
		uncertainty_rel: 0.01
	}
	r_hi := Reading{
		meter_id:        301
		baseline_gen:    1
		domain:          d
		energy:          new_energy_joules(1e200)!
		mono_ns:         2_000_000_000
		clock_domain_id: 1
		quality:         .direct_calibrated
		uncertainty_rel: 0.01
	}
	zero_p := new_power_watts(0.0)!
	smp_hi := measure_delta(r0, r_hi, zero_p, 0.0, .net_subtract_idle_strict)!
	assert math.is_finite(smp_hi.uncertainty_rel)
	assert math.abs(smp_hi.uncertainty_rel - 0.01) < 1e-12
	mut hi_arr := []EnergySample{cap: 1}
	unsafe { hi_arr.flags.set(.noslices) }
	defer {
		unsafe { hi_arr.free() }
	}
	hi_arr << smp_hi
	tot_hi := scope.sum_non_overlapping(hi_arr)!
	assert math.abs(tot_hi.uncertainty_rel - 0.01) < 1e-12

	// Tiny energy (1e-200 J): direct squaring underflows to 0.0, fabricating zero uncertainty.
	r_lo := Reading{
		meter_id:        301
		baseline_gen:    1
		domain:          d
		energy:          new_energy_joules(1e-200)!
		mono_ns:         2_000_000_000
		clock_domain_id: 1
		quality:         .direct_calibrated
		uncertainty_rel: 0.01
	}
	smp_lo := measure_delta(r0, r_lo, zero_p, 0.0, .net_subtract_idle_strict)!
	assert math.abs(smp_lo.uncertainty_rel - 0.01) < 1e-12

	// Both terms non-zero near f64 max: gross=1.7e308, idle=1e308, cal_u=1, idle_u=1 -> 2.8175832747594316.
	r_max := Reading{
		meter_id:        301
		baseline_gen:    1
		domain:          d
		energy:          new_energy_joules(1.7e308)!
		mono_ns:         2_000_000_000
		clock_domain_id: 1
		quality:         .direct_calibrated
		uncertainty_rel: 1.0
	}
	smp_max := measure_delta(r0, r_max, new_power_watts(1e308)!, 1.0, .net_subtract_idle_strict)!
	expected_max_u := math.hypot(1.7 / 0.7, 1.0 / 0.7)
	assert math.is_finite(smp_max.uncertainty_rel)
	assert math.abs(smp_max.uncertainty_rel - expected_max_u) < 1e-12

	// Subnormal energy (5e-324 J) with cal_u=0.5: must preserve exact 0.5 (not underflow to 0.0).
	r_sub := Reading{
		meter_id:        301
		baseline_gen:    1
		domain:          d
		energy:          new_energy_joules(5e-324)!
		mono_ns:         2_000_000_000
		clock_domain_id: 1
		quality:         .direct_calibrated
		uncertainty_rel: 0.5
	}
	smp_sub := measure_delta(r0, r_sub, zero_p, 0.0, .net_subtract_idle_strict)!
	assert math.abs(smp_sub.uncertainty_rel - 0.5) < 1e-12

	// Subnormal clamped to net == 0 with non-zero uncertainty factor: must report NaN (not 0.0).
	smp_sub_zero := measure_delta(r0, r_sub, new_power_watts(5e-324)!, 0.0, .net_subtract_idle_clamped)!
	assert smp_sub_zero.net_energy.joules() == 0.0
	assert math.is_nan(smp_sub_zero.uncertainty_rel)

	// EnergySample.average_power / gross_average_power must reject .unavailable and .unset quality.
	s_unavail := EnergySample{
		domain:          d
		gross_energy:    new_energy_joules(0.0)!
		net_energy:      new_energy_joules(0.0)!
		idle_energy:     new_energy_joules(0.0)!
		start_mono_ns:   1_000_000_000
		end_mono_ns:     2_000_000_000
		duration_ns:     1_000_000_000
		clock_domain_id: 1
		idle_policy:     .gross_no_idle_subtraction
		quality:         .unavailable
		uncertainty_rel: 0.0
	}
	if _ := s_unavail.average_power() {
		assert false
	} else {
		assert errors.code_of(err) == err_unavailable
		errors.destroy_error(err)
	}
	if _ := s_unavail.gross_average_power() {
		assert false
	} else {
		assert errors.code_of(err) == err_unavailable
		errors.destroy_error(err)
	}
	s_unset := EnergySample{
		...s_unavail
		quality: .unset
	}
	if _ := s_unset.average_power() {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}
	if _ := s_unset.gross_average_power() {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}
}
