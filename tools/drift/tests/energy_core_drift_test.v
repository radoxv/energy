module main

import base.errors
import drift_v
import energy
import math
import x.json2

struct DriftMeterStub {
mut:
	samples []energy.RawCounterSample
	idx     int
}

fn drift_meter_read(user_data voidptr) !energy.RawCounterSample {
	mut st := unsafe { &DriftMeterStub(user_data) }
	if st.idx >= st.samples.len {
		return errors.new_literal(energy.err_provider_failed, .unavailable, 'no more drift samples')
	}
	s := st.samples[st.idx]
	st.idx++
	return s
}

fn run_core_case(mut ctx drift_v.DriftContext, case_id string) ! {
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
		'core_energy_roundtrip' {
			kwh_val := ctx.when_any(case_id, 'float_input')!.f64()
			e := energy.energy_from_kwh(kwh_val)!
			float_out = e.joules()
			q := e.to_quantity()!
			e_back := energy.energy_from_quantity(q)!
			bool_out = math.abs(e_back.kwh() - kwh_val) < 1e-12
		}
		'core_energy_negative_and_nan' {
			bad_val := ctx.when_any(case_id, 'float_input')!.f64()
			if _ := energy.new_energy_joules(bad_val) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			mut nan_rejected := false
			if _ := energy.new_energy_joules(math.nan()) {
				nan_rejected = false
			} else {
				nan_rejected = true
				errors.destroy_error(err)
			}
			bool_out = nan_rejected
		}
		'core_meter_unset_policy' {
			d := energy.new_domain(1, .package, 0, false)!
			mut stub := DriftMeterStub{}
			cfg := energy.MeterConfig{
				domain:                      d
				counter:                     energy.CounterSpec{
					width_bits:             32
					max_raw:                u64(0xffffffff)
					joules_per_tick:        0.01
					wrap_policy:            .unset
					max_sample_interval_ns: 0
				}
				read_fn:                     drift_meter_read
				user_data:                   voidptr(&stub)
				clock_domain_id:             1
				calibration_uncertainty_rel: 0.01
			}
			if _ := energy.new_meter(cfg) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'core_meter_wrap_64bit_modulo' {
			spec := energy.CounterSpec{
				width_bits:             64
				max_raw:                ~u64(0)
				joules_per_tick:        0.001
				wrap_policy:            .single_wrap_modulo
				max_sample_interval_ns: 60_000_000_000
			}
			delta, wrapped := energy.counter_delta_ticks(~u64(0), u64(0), spec)!
			int_out = i64(delta)
			bool_out = wrapped
		}
		'core_meter_wrap_reject_atomic' {
			prev_t := u64(ctx.when_int(case_id, 'int_input')!)
			next_t := u64(ctx.when_int(case_id, 'int_arg')!)
			d := energy.new_domain(1, .package, 0, false)!
			mut samples := []energy.RawCounterSample{cap: 2}
			unsafe { samples.flags.set(.noslices) }
			defer {
				unsafe { samples.free() }
			}
			samples << energy.RawCounterSample{
				raw_ticks:       prev_t
				mono_ns:         1_000_000_000
				clock_domain_id: 1
				quality:         .direct_calibrated
			}
			samples << energy.RawCounterSample{
				raw_ticks:       next_t
				mono_ns:         2_000_000_000
				clock_domain_id: 1
				quality:         .direct_calibrated
			}
			mut stub := DriftMeterStub{
				samples: samples
			}
			mut m := energy.new_meter(energy.MeterConfig{
				domain:                      d
				counter:                     energy.CounterSpec{
					width_bits:             16
					max_raw:                u64(0xffff)
					joules_per_tick:        0.01
					wrap_policy:            .reject_wrap
					max_sample_interval_ns: 0
				}
				read_fn:                     drift_meter_read
				user_data:                   voidptr(&stub)
				clock_domain_id:             1
				calibration_uncertainty_rel: 0.01
			})!
			_ = m.read()!
			if _ := m.read() {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			bool_out = m.has_reading() && m.wrap_count() == 0
		}
		'core_meter_unavailable_atomic' {
			d := energy.new_domain(1, .package, 0, false)!
			mut samples := []energy.RawCounterSample{cap: 2}
			unsafe { samples.flags.set(.noslices) }
			defer {
				unsafe { samples.free() }
			}
			samples << energy.RawCounterSample{
				raw_ticks:       100
				mono_ns:         1_000_000_000
				clock_domain_id: 1
				quality:         .direct_calibrated
			}
			samples << energy.RawCounterSample{
				raw_ticks:       200
				mono_ns:         2_000_000_000
				clock_domain_id: 1
				quality:         .unavailable
			}
			mut stub := DriftMeterStub{
				samples: samples
			}
			mut m := energy.new_meter(energy.MeterConfig{
				domain:                      d
				counter:                     energy.CounterSpec{
					width_bits:             32
					max_raw:                u64(0xffffffff)
					joules_per_tick:        0.01
					wrap_policy:            .reject_wrap
					max_sample_interval_ns: 0
				}
				read_fn:                     drift_meter_read
				user_data:                   voidptr(&stub)
				clock_domain_id:             1
				calibration_uncertainty_rel: 0.01
			})!
			_ = m.read()!
			if _ := m.read() {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			bool_out = m.has_reading() && m.wrap_count() == 0
		}
		'core_meter_clock_mismatch_atomic' {
			d := energy.new_domain(1, .package, 0, false)!
			mut samples := []energy.RawCounterSample{cap: 2}
			unsafe { samples.flags.set(.noslices) }
			defer {
				unsafe { samples.free() }
			}
			samples << energy.RawCounterSample{
				raw_ticks:       100
				mono_ns:         1_000_000_000
				clock_domain_id: 1
				quality:         .direct_calibrated
			}
			samples << energy.RawCounterSample{
				raw_ticks:       120
				mono_ns:         2_000_000_000
				clock_domain_id: 2
				quality:         .direct_calibrated
			}
			mut stub := DriftMeterStub{
				samples: samples
			}
			mut m := energy.new_meter(energy.MeterConfig{
				domain:                      d
				counter:                     energy.CounterSpec{
					width_bits:             32
					max_raw:                u64(0xffffffff)
					joules_per_tick:        0.01
					wrap_policy:            .reject_wrap
					max_sample_interval_ns: 0
				}
				read_fn:                     drift_meter_read
				user_data:                   voidptr(&stub)
				clock_domain_id:             1
				calibration_uncertainty_rel: 0.01
			})!
			_ = m.read()!
			if _ := m.read() {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			bool_out = m.has_reading() && m.wrap_count() == 0
		}
		'core_measure_delta_idle' {
			gross_j := ctx.when_any(case_id, 'float_input')!.f64()
			idle_w := ctx.when_any(case_id, 'float_secondary')!.f64()
			d := energy.new_domain(1, .package, 0, false)!
			r0 := energy.Reading{
				meter_id:        1
				baseline_gen:    1
				domain:          d
				energy:          energy.new_energy_joules(10.0)!
				mono_ns:         1_000_000_000
				clock_domain_id: 1
				quality:         .direct_calibrated
				uncertainty_rel: 0.01
			}
			r1 := energy.Reading{
				meter_id:        1
				baseline_gen:    1
				domain:          d
				energy:          energy.new_energy_joules(10.0 + gross_j)!
				mono_ns:         3_000_000_000
				clock_domain_id: 1
				quality:         .direct_calibrated
				uncertainty_rel: 0.01
			}
			smp := energy.measure_delta(r0, r1, energy.new_power_watts(idle_w)!, 0.01,
				.net_subtract_idle_strict)!
			float_out = smp.net_energy.joules()
			float_sec = smp.average_power()!.watts()
		}
		'core_measure_delta_zero_duration' {
			d := energy.new_domain(1, .package, 0, false)!
			r0 := energy.Reading{
				meter_id:        1
				baseline_gen:    1
				domain:          d
				energy:          energy.new_energy_joules(10.0)!
				mono_ns:         1_000_000_000
				clock_domain_id: 1
				quality:         .direct_calibrated
				uncertainty_rel: 0.01
			}
			r1 := energy.Reading{
				meter_id:        1
				baseline_gen:    1
				domain:          d
				energy:          energy.new_energy_joules(20.0)!
				mono_ns:         1_000_000_000
				clock_domain_id: 1
				quality:         .direct_calibrated
				uncertainty_rel: 0.01
			}
			if _ := energy.measure_delta(r0, r1, energy.new_power_watts(0.0)!, 0.0, .gross_no_idle_subtraction) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'core_measure_delta_strict_underflow' {
			d := energy.new_domain(1, .package, 0, false)!
			r0 := energy.Reading{
				meter_id:        1
				baseline_gen:    1
				domain:          d
				energy:          energy.new_energy_joules(10.0)!
				mono_ns:         1_000_000_000
				clock_domain_id: 1
				quality:         .direct_calibrated
				uncertainty_rel: 0.01
			}
			r1 := energy.Reading{
				meter_id:        1
				baseline_gen:    1
				domain:          d
				energy:          energy.new_energy_joules(12.0)!
				mono_ns:         3_000_000_000
				clock_domain_id: 1
				quality:         .direct_calibrated
				uncertainty_rel: 0.01
			}
			if _ := energy.measure_delta(r0, r1, energy.new_power_watts(5.0)!, 0.0, .net_subtract_idle_strict) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'core_scope_non_overlapping_mixed_quality' {
			sys := energy.new_domain(1, .system, 0, false)!
			pkg := energy.new_domain(2, .package, 1, true)!
			dram := energy.new_domain(3, .dram, 1, true)!
			mut doms := []energy.Domain{cap: 3}
			unsafe { doms.flags.set(.noslices) }
			defer {
				unsafe { doms.free() }
			}
			doms << sys
			doms << pkg
			doms << dram
			mut scope := energy.new_measure_scope(doms)!
			defer {
				scope.destroy()
			}
			mut smps := []energy.EnergySample{cap: 2}
			unsafe { smps.flags.set(.noslices) }
			defer {
				unsafe { smps.free() }
			}
			smps << energy.EnergySample{
				domain:          pkg
				gross_energy:    energy.new_energy_joules(25.0)!
				net_energy:      energy.new_energy_joules(25.0)!
				idle_energy:     energy.new_energy_joules(0.0)!
				start_mono_ns:   1_000_000_000
				end_mono_ns:     2_000_000_000
				duration_ns:     1_000_000_000
				clock_domain_id: 1
				idle_policy:     .gross_no_idle_subtraction
				quality:         .direct_calibrated
				uncertainty_rel: 0.01
			}
			smps << energy.EnergySample{
				domain:          dram
				gross_energy:    energy.new_energy_joules(20.0)!
				net_energy:      energy.new_energy_joules(20.0)!
				idle_energy:     energy.new_energy_joules(0.0)!
				start_mono_ns:   1_000_000_000
				end_mono_ns:     2_000_000_000
				duration_ns:     1_000_000_000
				clock_domain_id: 1
				idle_policy:     .gross_no_idle_subtraction
				quality:         .model_estimated
				uncertainty_rel: 0.05
			}
			tot := scope.sum_non_overlapping(smps)!
			float_out = tot.net_energy.joules()
			status = tot.worst_quality.str()
		}
		'core_scope_overlapping_and_cycle' {
			sys := energy.new_domain(1, .system, 0, false)!
			pkg := energy.new_domain(2, .package, 1, true)!
			mut doms := []energy.Domain{cap: 2}
			unsafe { doms.flags.set(.noslices) }
			defer {
				unsafe { doms.free() }
			}
			doms << sys
			doms << pkg
			mut scope := energy.new_measure_scope(doms)!
			defer {
				scope.destroy()
			}
			mut smps := []energy.EnergySample{cap: 2}
			unsafe { smps.flags.set(.noslices) }
			defer {
				unsafe { smps.free() }
			}
			smps << energy.EnergySample{
				domain:          sys
				gross_energy:    energy.new_energy_joules(30.0)!
				net_energy:      energy.new_energy_joules(30.0)!
				idle_energy:     energy.new_energy_joules(0.0)!
				start_mono_ns:   1_000_000_000
				end_mono_ns:     2_000_000_000
				duration_ns:     1_000_000_000
				clock_domain_id: 1
				idle_policy:     .gross_no_idle_subtraction
				quality:         .direct_calibrated
				uncertainty_rel: 0.01
			}
			smps << energy.EnergySample{
				domain:          pkg
				gross_energy:    energy.new_energy_joules(20.0)!
				net_energy:      energy.new_energy_joules(20.0)!
				idle_energy:     energy.new_energy_joules(0.0)!
				start_mono_ns:   1_000_000_000
				end_mono_ns:     2_000_000_000
				duration_ns:     1_000_000_000
				clock_domain_id: 1
				idle_policy:     .gross_no_idle_subtraction
				quality:         .direct_calibrated
				uncertainty_rel: 0.01
			}
			if _ := scope.sum_non_overlapping(smps) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}

			c1 := energy.new_domain(11, .package, 12, true)!
			c2 := energy.new_domain(12, .core, 11, true)!
			mut cyc := []energy.Domain{cap: 2}
			unsafe { cyc.flags.set(.noslices) }
			defer {
				unsafe { cyc.free() }
			}
			cyc << c1
			cyc << c2
			mut cycle_rejected := false
			if mut bad := energy.new_measure_scope(cyc) {
				bad.destroy()
				cycle_rejected = false
			} else {
				cycle_rejected = errors.code_of(err) == energy.err_overlapping_domains
				errors.destroy_error(err)
			}
			bool_out = cycle_rejected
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

fn test_energy_core_contract() ! {
	cases := [
		'energy-kwh-and-quantity-roundtrip',
		'energy-negative-or-nan-rejected',
		'meter-unset-wrap-policy-fails-closed',
		'meter-wrap-64bit-modulo-and-interval-bound',
		'meter-wrap-reject-policy-atomic',
		'meter-unavailable-never-zero-atomic',
		'meter-clock-regression-and-domain-mismatch-atomic',
		'measure-delta-idle-subtraction-and-power',
		'measure-delta-zero-duration-rejected',
		'measure-delta-strict-idle-underflow-rejected',
		'measure-scope-non-overlapping-preserves-worst-quality',
		'measure-scope-rejects-overlap-and-cycle',
	]
	outcome := drift_v.run_drift_case(drift_v.RunOptions{
		contract: 'energy-core'
		test:     'tools.drift.tests.energy_core_drift_test#test_energy_core_contract'
		cases:    cases
	}, fn (mut ctx drift_v.DriftContext) ! {
		for cid in ctx.cases {
			run_core_case(mut ctx, cid)!
		}
	})!
	assert outcome == 'passed'
}
