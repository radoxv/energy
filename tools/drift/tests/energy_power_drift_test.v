module main

import base.clock
import base.errors
import drift_v
import energy
import energy.power
import observe
import security.capabilities
import time
import x.json2

struct DriftPowerHw {
mut:
	state      power.DevicePowerState = .active
	cap        power.PowerCap
	has_cap    bool = true
	freq       power.FrequencyPolicy
	has_freq   bool = true
	cap_calls  int
	freq_calls int
}

fn drift_power_status(user_data voidptr) !power.DeviceStatus {
	hw := unsafe { &DriftPowerHw(user_data) }
	return power.DeviceStatus{
		state:                 hw.state
		current_cap:           hw.cap
		has_cap:               hw.has_cap
		current_freq:          hw.freq
		has_freq:              hw.has_freq
		observed_mono_ns:      1_000_000_000
		is_simulated_provider: true
	}
}

fn drift_apply_cap(cap power.PowerCap, user_data voidptr) !power.PowerCap {
	mut hw := unsafe { &DriftPowerHw(user_data) }
	hw.cap_calls++
	hw.cap = cap
	return cap
}

fn drift_apply_freq(pol power.FrequencyPolicy, user_data voidptr) !power.FrequencyPolicy {
	mut hw := unsafe { &DriftPowerHw(user_data) }
	hw.freq_calls++
	hw.freq = pol
	return pol
}

fn make_drift_power_hw(dom energy.Domain) DriftPowerHw {
	return DriftPowerHw{
		state:    .active
		cap:      power.PowerCap{
			domain:      dom
			limit_watts: 65.0
			window_us:   1_000_000
			min_watts:   15.0
			max_watts:   150.0
			enforced:    true
		}
		has_cap:  true
		freq:     power.FrequencyPolicy{
			governor: .balanced
			min_khz:  800_000
			max_khz:  3_200_000
		}
		has_freq: true
	}
}

fn make_drift_registry() !(clock.ManualClock, capabilities.CapabilityRegistry, capabilities.CapabilityToken) {
	mut mc := clock.new_manual_clock(clock.from_v_time(time.unix(1700000000), .manual)!, 0)!
	clk := observe.manual_clock_ref(mc)!
	mut reg := capabilities.new_registry(capabilities.RegistryConfig{
		max_capabilities:     16
		max_delegation_depth: 3
		clock:                clk
	})!
	tok := reg.issue_root(capabilities.CapabilitySpec{
		scope:           '/sys/power'
		tenant_id:       'drift'
		rights:          capabilities.right_read | capabilities.right_write
		expires_at_unix: 1700001000
	})!
	return mc, reg, tok
}

fn run_power_case(mut ctx drift_v.DriftContext, case_id string) ! {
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
		'power_unset_access_mode' {
			dom := energy.new_domain(1, .package, 0, false)!
			mut hw := make_drift_power_hw(dom)
			if mut pc := power.new_controller(power.ControllerConfig{
				domain:                  dom
				access_mode:             .unset
				min_cap_watts:           15.0
				max_cap_watts:           120.0
				supported_governor_mask: power.all_governor_bits
				status_fn:               drift_power_status
				user_data:               voidptr(&hw)
			}) {
				pc.destroy()
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'power_read_only_status' {
			dom := energy.new_domain(1, .package, 0, false)!
			mut hw := make_drift_power_hw(dom)
			mut pc := power.new_controller(power.ControllerConfig{
				domain:                  dom
				access_mode:             .read_only
				min_cap_watts:           15.0
				max_cap_watts:           120.0
				supported_governor_mask: power.all_governor_bits
				status_fn:               drift_power_status
				user_data:               voidptr(&hw)
				is_simulated_provider:   true
			})!
			defer {
				pc.destroy()
			}
			st := pc.status()!
			status = st.state.str()
			bool_out = st.has_cap && st.current_cap.limit_watts == 65.0
		}
		'power_read_only_rejects_write' {
			dom := energy.new_domain(1, .package, 0, false)!
			mut hw := make_drift_power_hw(dom)
			mut mc, mut reg, tok := make_drift_registry()!
			defer {
				reg.destroy()
				mc.destroy()
			}
			mut pc := power.new_controller(power.ControllerConfig{
				domain:                  dom
				access_mode:             .read_only
				min_cap_watts:           15.0
				max_cap_watts:           120.0
				supported_governor_mask: power.all_governor_bits
				status_fn:               drift_power_status
				apply_cap_fn:            drift_apply_cap
				user_data:               voidptr(&hw)
			})!
			defer {
				pc.destroy()
			}
			if _ := pc.apply_power_cap(mut reg, tok, power.PowerCap{
				domain:      dom
				limit_watts: 45.0
				window_us:   1_000_000
				min_watts:   15.0
				max_watts:   150.0
			})
			{
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			int_out = i64(hw.cap_calls)
			bool_out = !pc.has_cap_restore()
		}
		'power_apply_and_restore_cap' {
			target_w := ctx.when_any(case_id, 'float_input')!.f64()
			dom := energy.new_domain(1, .package, 0, false)!
			mut hw := make_drift_power_hw(dom)
			mut mc, mut reg, tok := make_drift_registry()!
			defer {
				reg.destroy()
				mc.destroy()
			}
			mut pc := power.new_controller(power.ControllerConfig{
				domain:                  dom
				access_mode:             .authorized_write
				required_scope:          '/sys/power/pkg0'
				authority:               &reg
				min_cap_watts:           15.0
				max_cap_watts:           120.0
				supported_governor_mask: power.all_governor_bits
				status_fn:               drift_power_status
				apply_cap_fn:            drift_apply_cap
				user_data:               voidptr(&hw)
			})!
			defer {
				pc.destroy()
			}
			rcpt := pc.apply_power_cap(mut reg, tok, power.PowerCap{
				domain:      dom
				limit_watts: target_w
				window_us:   1_000_000
				min_watts:   15.0
				max_watts:   150.0
				enforced:    true
			})!
			restored := pc.restore_power_cap(mut reg, tok)!
			float_out = rcpt.applied_cap.limit_watts
			float_sec = restored.limit_watts
			bool_out = pc.has_cap_restore()
		}
		'power_restore_no_snapshot' {
			dom := energy.new_domain(1, .package, 0, false)!
			mut hw := make_drift_power_hw(dom)
			mut mc, mut reg, tok := make_drift_registry()!
			defer {
				reg.destroy()
				mc.destroy()
			}
			mut pc := power.new_controller(power.ControllerConfig{
				domain:                  dom
				access_mode:             .authorized_write
				required_scope:          '/sys/power/pkg0'
				authority:               &reg
				min_cap_watts:           15.0
				max_cap_watts:           120.0
				supported_governor_mask: power.all_governor_bits
				status_fn:               drift_power_status
				apply_cap_fn:            drift_apply_cap
				user_data:               voidptr(&hw)
			})!
			defer {
				pc.destroy()
			}
			if _ := pc.restore_power_cap(mut reg, tok) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			int_out = i64(hw.cap_calls)
		}
		'power_wrong_authority_atomic' {
			dom := energy.new_domain(1, .package, 0, false)!
			mut hw := make_drift_power_hw(dom)
			mut mc, mut reg, _ := make_drift_registry()!
			defer {
				reg.destroy()
				mc.destroy()
			}
			mut mc2, mut other_reg, other_tok := make_drift_registry()!
			defer {
				other_reg.destroy()
				mc2.destroy()
			}
			mut pc := power.new_controller(power.ControllerConfig{
				domain:                  dom
				access_mode:             .authorized_write
				required_scope:          '/sys/power/pkg0'
				authority:               &reg
				min_cap_watts:           15.0
				max_cap_watts:           120.0
				supported_governor_mask: power.all_governor_bits
				status_fn:               drift_power_status
				apply_cap_fn:            drift_apply_cap
				user_data:               voidptr(&hw)
			})!
			defer {
				pc.destroy()
			}
			if _ := pc.apply_power_cap(mut other_reg, other_tok, power.PowerCap{
				domain:      dom
				limit_watts: 45.0
				window_us:   1_000_000
				min_watts:   15.0
				max_watts:   150.0
			})
			{
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			int_out = i64(hw.cap_calls)
			bool_out = !pc.has_cap_restore() && hw.cap.limit_watts == 65.0
		}
		'power_revoked_capability_atomic' {
			dom := energy.new_domain(1, .package, 0, false)!
			mut hw := make_drift_power_hw(dom)
			mut mc, mut reg, tok1 := make_drift_registry()!
			defer {
				reg.destroy()
				mc.destroy()
			}
			tok2 := reg.issue_root(capabilities.CapabilitySpec{
				scope:           '/sys/power'
				tenant_id:       'drift'
				rights:          capabilities.right_write
				expires_at_unix: 1700001000
			})!
			mut pc := power.new_controller(power.ControllerConfig{
				domain:                  dom
				access_mode:             .authorized_write
				required_scope:          '/sys/power/pkg0'
				authority:               &reg
				min_cap_watts:           15.0
				max_cap_watts:           120.0
				supported_governor_mask: power.all_governor_bits
				status_fn:               drift_power_status
				apply_cap_fn:            drift_apply_cap
				user_data:               voidptr(&hw)
			})!
			defer {
				pc.destroy()
			}
			_ = reg.revoke(tok1)!
			mut apply_denied := false
			if _ := pc.apply_power_cap(mut reg, tok1, power.PowerCap{
				domain:      dom
				limit_watts: 45.0
				window_us:   1_000_000
				min_watts:   15.0
				max_watts:   150.0
			})
			{
				apply_denied = false
			} else {
				apply_denied = errors.code_of(err) == power.err_unauthorized
				errors.destroy_error(err)
			}
			calls_after_denied_apply := hw.cap_calls
			_ = pc.apply_power_cap(mut reg, tok2, power.PowerCap{
				domain:      dom
				limit_watts: 45.0
				window_us:   1_000_000
				min_watts:   15.0
				max_watts:   150.0
			})!
			calls_before_restore := hw.cap_calls
			_ = reg.revoke(tok2)!
			if _ := pc.restore_power_cap(mut reg, tok2) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			int_out = i64(calls_after_denied_apply + (hw.cap_calls - calls_before_restore))
			bool_out = apply_denied && pc.has_cap_restore()
		}
		'power_cap_out_of_bounds_atomic' {
			bad_w := ctx.when_any(case_id, 'float_input')!.f64()
			dom := energy.new_domain(1, .package, 0, false)!
			mut hw := make_drift_power_hw(dom)
			mut mc, mut reg, tok := make_drift_registry()!
			defer {
				reg.destroy()
				mc.destroy()
			}
			mut pc := power.new_controller(power.ControllerConfig{
				domain:                  dom
				access_mode:             .authorized_write
				required_scope:          '/sys/power/pkg0'
				authority:               &reg
				min_cap_watts:           15.0
				max_cap_watts:           120.0
				supported_governor_mask: power.all_governor_bits
				status_fn:               drift_power_status
				apply_cap_fn:            drift_apply_cap
				user_data:               voidptr(&hw)
			})!
			defer {
				pc.destroy()
			}
			if _ := pc.apply_power_cap(mut reg, tok, power.PowerCap{
				domain:      dom
				limit_watts: bad_w
				window_us:   1_000_000
				min_watts:   15.0
				max_watts:   300.0
			})
			{
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			int_out = i64(hw.cap_calls)
			bool_out = !pc.has_cap_restore() && hw.cap.limit_watts == 65.0
		}
		'power_unsupported_governor_atomic' {
			dom := energy.new_domain(1, .package, 0, false)!
			mut hw := make_drift_power_hw(dom)
			mut mc, mut reg, tok := make_drift_registry()!
			defer {
				reg.destroy()
				mc.destroy()
			}
			mut pc := power.new_controller(power.ControllerConfig{
				domain:                  dom
				access_mode:             .authorized_write
				required_scope:          '/sys/power/pkg0'
				authority:               &reg
				min_cap_watts:           15.0
				max_cap_watts:           120.0
				supported_governor_mask: power.governor_bit(.balanced) | power.governor_bit(.performance)
				status_fn:               drift_power_status
				apply_freq_fn:           drift_apply_freq
				user_data:               voidptr(&hw)
			})!
			defer {
				pc.destroy()
			}
			if _ := pc.apply_frequency_policy(mut reg, tok, power.FrequencyPolicy{
				governor: .powersave
				min_khz:  800_000
				max_khz:  2_000_000
			})
			{
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			int_out = i64(hw.freq_calls)
			bool_out = !pc.has_freq_restore()
		}
		'power_apply_and_restore_freq' {
			dom := energy.new_domain(1, .package, 0, false)!
			mut hw := make_drift_power_hw(dom)
			mut mc, mut reg, tok := make_drift_registry()!
			defer {
				reg.destroy()
				mc.destroy()
			}
			mut pc := power.new_controller(power.ControllerConfig{
				domain:                  dom
				access_mode:             .authorized_write
				required_scope:          '/sys/power/pkg0'
				authority:               &reg
				min_cap_watts:           15.0
				max_cap_watts:           120.0
				supported_governor_mask: power.governor_bit(.balanced) | power.governor_bit(.performance)
				status_fn:               drift_power_status
				apply_freq_fn:           drift_apply_freq
				user_data:               voidptr(&hw)
			})!
			defer {
				pc.destroy()
			}
			applied := pc.apply_frequency_policy(mut reg, tok, power.FrequencyPolicy{
				governor: .performance
				min_khz:  1_200_000
				max_khz:  4_000_000
			})!
			restored := pc.restore_frequency_policy(mut reg, tok)!
			status = restored.governor.str()
			bool_out = applied.governor == .performance && !pc.has_freq_restore()
		}
		'power_thermal_unavailable' {
			s := power.ThermalSensor{
				sensor_id:            1
				temp_celsius:         0.0
				critical_celsius:     95.0
				calibration_offset_c: 0.0
				observed_mono_ns:     1_000_000_000
				clock_domain_id:      1
				quality:              .unavailable
			}
			if _ := s.calibrated_celsius() {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'power_status_unknown' {
			dom := energy.new_domain(1, .package, 0, false)!
			mut hw := make_drift_power_hw(dom)
			hw.state = .unknown
			mut pc := power.new_controller(power.ControllerConfig{
				domain:                  dom
				access_mode:             .read_only
				min_cap_watts:           15.0
				max_cap_watts:           120.0
				supported_governor_mask: power.all_governor_bits
				status_fn:               drift_power_status
				user_data:               voidptr(&hw)
			})!
			defer {
				pc.destroy()
			}
			st := pc.status()!
			status = st.state.str()
			bool_out = st.state == .active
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

fn test_energy_power_contract() ! {
	cases := [
		'controller-unset-access-mode-fails-closed',
		'controller-read-only-status-succeeds',
		'controller-read-only-rejects-power-cap-write',
		'controller-authorized-write-applies-and-restores-cap',
		'controller-restore-without-snapshot-rejected',
		'controller-wrong-authority-registry-denied-atomic',
		'controller-revoked-capability-denied-on-apply-and-restore',
		'controller-cap-out-of-controller-bounds-rejected-atomic',
		'controller-unsupported-governor-rejected-atomic',
		'controller-authorized-frequency-apply-and-restore',
		'thermal-sensor-unavailable-never-zero',
		'device-status-unknown-distinct-from-active',
	]
	outcome := drift_v.run_drift_case(drift_v.RunOptions{
		contract: 'energy-power'
		test:     'tools.drift.tests.energy_power_drift_test#test_energy_power_contract'
		cases:    cases
	}, fn (mut ctx drift_v.DriftContext) ! {
		for cid in ctx.cases {
			run_power_case(mut ctx, cid)!
		}
	})!
	assert outcome == 'passed'
}
