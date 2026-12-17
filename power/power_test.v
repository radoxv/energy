module power

import base.clock
import base.errors
import energy
import math
import observe
import security.capabilities
import time

struct StubPowerHw {
mut:
	state                 DevicePowerState = .active
	cap                   PowerCap
	has_cap               bool = true
	freq                  FrequencyPolicy
	has_freq              bool = true
	thermal               ThermalSensor
	has_thermal           bool
	cap_calls             int
	freq_calls            int
	status_fail           bool
	cap_fail              bool
	freq_fail             bool
	bad_status            bool
	bad_cap_ret           bool
	override_cap          bool
	override_watts        f64
	override_enforced     bool
	override_enforced_val bool
}

fn stub_status_read(user_data voidptr) !DeviceStatus {
	hw := unsafe { &StubPowerHw(user_data) }
	if hw.status_fail {
		return errors.new_literal(err_provider_failed, .unavailable, 'stub status failed')
	}
	if hw.bad_status {
		return DeviceStatus{
			state: .unset
		}
	}
	return DeviceStatus{
		state:                 hw.state
		current_cap:           hw.cap
		has_cap:               hw.has_cap
		current_freq:          hw.freq
		has_freq:              hw.has_freq
		thermal:               hw.thermal
		has_thermal:           hw.has_thermal
		observed_mono_ns:      1_000_000_000
		is_simulated_provider: true
	}
}

fn stub_apply_cap(cap PowerCap, user_data voidptr) !PowerCap {
	mut hw := unsafe { &StubPowerHw(user_data) }
	hw.cap_calls++
	if hw.cap_fail {
		return errors.new_literal(err_provider_failed, .unavailable, 'stub apply_cap failed')
	}
	if hw.bad_cap_ret {
		return PowerCap{}
	}
	if hw.override_cap || hw.override_enforced {
		ret := PowerCap{
			...cap
			limit_watts: if hw.override_cap { hw.override_watts } else { cap.limit_watts }
			enforced:    if hw.override_enforced { hw.override_enforced_val } else { cap.enforced }
		}
		hw.cap = ret
		return ret
	}
	hw.cap = cap
	return cap
}

fn stub_apply_freq(pol FrequencyPolicy, user_data voidptr) !FrequencyPolicy {
	mut hw := unsafe { &StubPowerHw(user_data) }
	hw.freq_calls++
	if hw.freq_fail {
		return errors.new_literal(err_provider_failed, .unavailable, 'stub apply_freq failed')
	}
	hw.freq = pol
	return pol
}

fn make_test_hw(dom energy.Domain) &StubPowerHw {
	return &StubPowerHw{
		state:       .active
		cap:         PowerCap{
			domain:      dom
			limit_watts: 65.0
			window_us:   1_000_000
			min_watts:   15.0
			max_watts:   150.0
			enforced:    true
		}
		has_cap:     true
		freq:        FrequencyPolicy{
			governor: .balanced
			min_khz:  800_000
			max_khz:  3_200_000
		}
		has_freq:    true
		thermal:     ThermalSensor{
			sensor_id:            1
			temp_celsius:         42.0
			critical_celsius:     95.0
			calibration_offset_c: 1.5
			observed_mono_ns:     1_000_000_000
			clock_domain_id:      1
			quality:              .direct_calibrated
		}
		has_thermal: true
	}
}

fn test_unset_and_invalid_config_fail_closed() ! {
	dom := energy.new_domain(1, .package, 0, false)!
	mut hw := make_test_hw(dom)
	defer {
		unsafe { free(hw) }
	}
	if mut pc := new_controller(ControllerConfig{
		domain:                  dom
		access_mode:             .unset
		min_cap_watts:           15.0
		max_cap_watts:           120.0
		supported_governor_mask: all_governor_bits
		status_fn:               stub_status_read
		user_data:               voidptr(hw)
	}) {
		pc.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	// Uninitialized controller fails closed
	mut uninit := PowerController{}
	assert !uninit.is_valid()
	if _ := uninit.status() {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
	uninit.close()
	uninit.destroy()
}

fn test_read_only_status_and_write_rejection() ! {
	dom := energy.new_domain(1, .package, 0, false)!
	mut hw := make_test_hw(dom)
	defer {
		unsafe { free(hw) }
	}
	mut mc := clock.new_manual_clock(clock.from_v_time(time.unix(1700000000), .manual)!, 0)!
	defer {
		mc.destroy()
	}
	clk := observe.manual_clock_ref(mc)!
	mut reg := capabilities.new_registry(capabilities.RegistryConfig{
		max_capabilities:     16
		max_delegation_depth: 3
		clock:                clk
	})!
	defer {
		reg.destroy()
	}
	tok := reg.issue_root(capabilities.CapabilitySpec{
		scope:           '/sys/power'
		tenant_id:       'test-tenant'
		rights:          capabilities.right_read | capabilities.right_write
		expires_at_unix: 1700001000
	})!

	mut pc := new_controller(ControllerConfig{
		domain:                  dom
		access_mode:             .read_only
		min_cap_watts:           15.0
		max_cap_watts:           120.0
		supported_governor_mask: governor_bit(.balanced) | governor_bit(.performance)
		status_fn:               stub_status_read
		apply_cap_fn:            stub_apply_cap
		apply_freq_fn:           stub_apply_freq
		user_data:               voidptr(hw)
		is_simulated_provider:   true
	})!
	defer {
		pc.destroy()
	}
	assert pc.is_valid()
	assert pc.access_mode() == .read_only

	st := pc.status()!
	assert st.state == .active
	assert st.has_cap && st.current_cap.limit_watts == 65.0

	new_cap := PowerCap{
		domain:      dom
		limit_watts: 45.0
		window_us:   1_000_000
		min_watts:   15.0
		max_watts:   150.0
		enforced:    true
	}
	if _ := pc.apply_power_cap(mut reg, tok, new_cap) {
		assert false
	} else {
		assert errors.code_of(err) == err_read_only
		errors.destroy_error(err)
	}
	if _ := pc.apply_frequency_policy(mut reg, tok, FrequencyPolicy{
		governor: .performance
		min_khz:  1_200_000
		max_khz:  4_000_000
	})
	{
		assert false
	} else {
		assert errors.code_of(err) == err_read_only
		errors.destroy_error(err)
	}
	assert hw.cap_calls == 0
	assert hw.freq_calls == 0
}

fn test_authorized_write_wrong_authority_and_revoked_token() ! {
	dom := energy.new_domain(1, .package, 0, false)!
	mut hw := make_test_hw(dom)
	defer {
		unsafe { free(hw) }
	}
	mut mc := clock.new_manual_clock(clock.from_v_time(time.unix(1700000000), .manual)!, 0)!
	defer {
		mc.destroy()
	}
	clk := observe.manual_clock_ref(mc)!
	mut reg := capabilities.new_registry(capabilities.RegistryConfig{
		max_capabilities:     16
		max_delegation_depth: 3
		clock:                clk
	})!
	defer {
		reg.destroy()
	}
	tok := reg.issue_root(capabilities.CapabilitySpec{
		scope:           '/sys/power'
		tenant_id:       'test-tenant'
		rights:          capabilities.right_read | capabilities.right_write
		expires_at_unix: 1700001000
	})!
	mut mc2 := clock.new_manual_clock(clock.from_v_time(time.unix(1700000000), .manual)!, 0)!
	defer {
		mc2.destroy()
	}
	clk2 := observe.manual_clock_ref(mc2)!
	mut other_reg := capabilities.new_registry(capabilities.RegistryConfig{
		max_capabilities:     16
		max_delegation_depth: 3
		clock:                clk2
	})!
	defer {
		other_reg.destroy()
	}
	other_tok := other_reg.issue_root(capabilities.CapabilitySpec{
		scope:           '/sys/power'
		tenant_id:       'test-tenant'
		rights:          capabilities.right_read | capabilities.right_write
		expires_at_unix: 1700001000
	})!

	mut pc := new_controller(ControllerConfig{
		domain:                  dom
		access_mode:             .authorized_write
		required_scope:          '/sys/power/pkg0'
		authority:               &reg
		min_cap_watts:           15.0
		max_cap_watts:           120.0
		supported_governor_mask: governor_bit(.balanced) | governor_bit(.performance)
		status_fn:               stub_status_read
		apply_cap_fn:            stub_apply_cap
		apply_freq_fn:           stub_apply_freq
		user_data:               voidptr(hw)
		is_simulated_provider:   true
	})!
	defer {
		pc.destroy()
	}

	cap := PowerCap{
		domain:      dom
		limit_watts: 45.0
		window_us:   1_000_000
		min_watts:   15.0
		max_watts:   150.0
		enforced:    true
	}
	// Wrong authority registry rejected with 0 callback calls
	if _ := pc.apply_power_cap(mut other_reg, other_tok, cap) {
		assert false
	} else {
		assert errors.code_of(err) == err_unauthorized
		errors.destroy_error(err)
	}
	assert hw.cap_calls == 0

	// Valid apply succeeds
	rcpt := pc.apply_power_cap(mut reg, tok, cap)!
	assert rcpt.previous_cap.limit_watts == 65.0
	assert rcpt.applied_cap.limit_watts == 45.0
	assert rcpt.restore_available
	assert pc.has_cap_restore()
	assert hw.cap_calls == 1

	// Revoke token -> restore rejected with 0 extra callback calls
	_ = reg.revoke(tok)!
	if _ := pc.restore_power_cap(mut reg, tok) {
		assert false
	} else {
		assert errors.code_of(err) == err_unauthorized
		errors.destroy_error(err)
	}
	assert hw.cap_calls == 1
	assert pc.has_cap_restore()

	// Fresh token restores successfully and clears restore slot
	tok2 := reg.issue_root(capabilities.CapabilitySpec{
		scope:           '/sys/power'
		tenant_id:       'test-tenant'
		rights:          capabilities.right_write
		expires_at_unix: 1700001000
	})!
	restored := pc.restore_power_cap(mut reg, tok2)!
	assert restored.limit_watts == 65.0
	assert !pc.has_cap_restore()
	assert hw.cap_calls == 2
}

fn test_bounds_governor_restore_and_provider_failure() ! {
	dom := energy.new_domain(1, .package, 0, false)!
	other_dom := energy.new_domain(2, .dram, 1, true)!
	mut hw := make_test_hw(dom)
	defer {
		unsafe { free(hw) }
	}
	mut mc := clock.new_manual_clock(clock.from_v_time(time.unix(1700000000), .manual)!, 0)!
	defer {
		mc.destroy()
	}
	clk := observe.manual_clock_ref(mc)!
	mut reg := capabilities.new_registry(capabilities.RegistryConfig{
		max_capabilities:     16
		max_delegation_depth: 3
		clock:                clk
	})!
	defer {
		reg.destroy()
	}
	tok := reg.issue_root(capabilities.CapabilitySpec{
		scope:           '/sys/power'
		tenant_id:       'test-tenant'
		rights:          capabilities.right_read | capabilities.right_write
		expires_at_unix: 1700001000
	})!

	mut pc := new_controller(ControllerConfig{
		domain:                  dom
		access_mode:             .authorized_write
		required_scope:          '/sys/power/pkg0'
		authority:               &reg
		min_cap_watts:           20.0
		max_cap_watts:           100.0
		supported_governor_mask: governor_bit(.balanced) | governor_bit(.performance)
		status_fn:               stub_status_read
		apply_cap_fn:            stub_apply_cap
		apply_freq_fn:           stub_apply_freq
		user_data:               voidptr(hw)
		is_simulated_provider:   true
	})!
	defer {
		pc.destroy()
	}

	// Restore without snapshot rejected
	if _ := pc.restore_power_cap(mut reg, tok) {
		assert false
	} else {
		assert errors.code_of(err) == err_no_restore_state
		errors.destroy_error(err)
	}
	if _ := pc.restore_frequency_policy(mut reg, tok) {
		assert false
	} else {
		assert errors.code_of(err) == err_no_restore_state
		errors.destroy_error(err)
	}

	// Out-of-controller-bounds (even if within cap's own min/max) rejected
	if _ := pc.apply_power_cap(mut reg, tok, PowerCap{
		domain:      dom
		limit_watts: 120.0
		window_us:   1_000_000
		min_watts:   15.0
		max_watts:   150.0
	})
	{
		assert false
	} else {
		assert errors.code_of(err) == err_out_of_hardware_bounds
		errors.destroy_error(err)
	}
	assert hw.cap_calls == 0

	// Domain mismatch rejected
	if _ := pc.apply_power_cap(mut reg, tok, PowerCap{
		domain:      other_dom
		limit_watts: 50.0
		window_us:   1_000_000
		min_watts:   15.0
		max_watts:   150.0
	})
	{
		assert false
	} else {
		assert errors.code_of(err) == err_domain_mismatch
		errors.destroy_error(err)
	}
	assert hw.cap_calls == 0

	// Unsupported governor rejected with 0 callback calls
	if _ := pc.apply_frequency_policy(mut reg, tok, FrequencyPolicy{
		governor: .powersave
		min_khz:  800_000
		max_khz:  2_000_000
	})
	{
		assert false
	} else {
		assert errors.code_of(err) == err_unsupported_governor
		errors.destroy_error(err)
	}
	assert hw.freq_calls == 0

	// Apply cap then simulate provider failure on restore -> restore slot preserved
	_ = pc.apply_power_cap(mut reg, tok, PowerCap{
		domain:      dom
		limit_watts: 50.0
		window_us:   1_000_000
		min_watts:   15.0
		max_watts:   150.0
	})!
	hw.cap_fail = true
	if _ := pc.restore_power_cap(mut reg, tok) {
		assert false
	} else {
		assert errors.code_of(err) == err_provider_failed
		errors.destroy_error(err)
	}
	assert pc.has_cap_restore()
	hw.cap_fail = false
	restored_cap := pc.restore_power_cap(mut reg, tok)!
	assert restored_cap.limit_watts == 65.0
	assert !pc.has_cap_restore()

	// Closed controller returns err_closed and destroy() is idempotent
	pc.close()
	pc.close()
	if _ := pc.status() {
		assert false
	} else {
		assert errors.code_of(err) == err_closed
		errors.destroy_error(err)
	}
	pc.destroy()
	pc.destroy()
	assert !pc.is_valid()
}

fn test_thermal_sensor_unknown_status_and_topology() ! {
	s := ThermalSensor{
		sensor_id:            1
		temp_celsius:         80.0
		critical_celsius:     81.0
		calibration_offset_c: 1.5
		observed_mono_ns:     100
		clock_domain_id:      1
		quality:              .direct_calibrated
	}
	assert s.calibrated_celsius()! == 81.5
	q := s.temperature_quantity()!
	assert q.value() == 81.5
	assert s.is_critical()!

	unavail := ThermalSensor{
		sensor_id:            2
		temp_celsius:         0.0
		critical_celsius:     90.0
		calibration_offset_c: 0.0
		observed_mono_ns:     100
		clock_domain_id:      1
		quality:              .unavailable
	}
	if _ := unavail.calibrated_celsius() {
		assert false
	} else {
		assert errors.code_of(err) == err_sensor_unavailable
		errors.destroy_error(err)
	}
}

fn test_unknown_status_and_topology() ! {
	dom := energy.new_domain(1, .package, 0, false)!
	mut hw := make_test_hw(dom)
	defer {
		unsafe { free(hw) }
	}
	hw.state = .unknown
	mut pc := new_controller(ControllerConfig{
		domain:                  dom
		access_mode:             .read_only
		min_cap_watts:           15.0
		max_cap_watts:           120.0
		supported_governor_mask: governor_bit(.balanced)
		status_fn:               stub_status_read
		user_data:               voidptr(hw)
	})!
	defer {
		pc.destroy()
	}
	st := pc.status()!
	assert st.state == .unknown
	assert st.state != .active

	topo := host_cpu_topology()
	assert topo.logical_cores >= 1
}

fn test_restore_snapshot_arming_consecutive_apply_and_bounds_precheck() ! {
	dom := energy.new_domain(1, .package, 0, false)!
	mut hw := make_test_hw(dom)
	defer {
		unsafe { free(hw) }
	}
	mut mc := clock.new_manual_clock(clock.from_v_time(time.unix(1700000000), .manual)!, 0)!
	defer {
		mc.destroy()
	}
	clk := observe.manual_clock_ref(mc)!
	mut reg := capabilities.new_registry(capabilities.RegistryConfig{
		max_capabilities:     16
		max_delegation_depth: 3
		clock:                clk
	})!
	defer {
		reg.destroy()
	}
	tok := reg.issue_root(capabilities.CapabilitySpec{
		scope:           '/sys/power'
		tenant_id:       'test-tenant'
		rights:          capabilities.right_read | capabilities.right_write
		expires_at_unix: 1700001000
	})!

	mut pc := new_controller(ControllerConfig{
		domain:                  dom
		access_mode:             .authorized_write
		required_scope:          '/sys/power/pkg0'
		authority:               &reg
		min_cap_watts:           20.0
		max_cap_watts:           100.0
		supported_governor_mask: governor_bit(.balanced) | governor_bit(.performance)
		status_fn:               stub_status_read
		apply_cap_fn:            stub_apply_cap
		apply_freq_fn:           stub_apply_freq
		user_data:               voidptr(hw)
		is_simulated_provider:   true
	})!
	defer {
		pc.destroy()
	}

	cap50 := PowerCap{
		domain:      dom
		limit_watts: 50.0
		window_us:   1_000_000
		min_watts:   15.0
		max_watts:   150.0
	}
	cap40 := PowerCap{
		...cap50
		limit_watts: 40.0
	}

	// 1. Apply fails (provider error) -> has_cap_restore() stays true and restore succeeds
	hw.cap_fail = true
	if _ := pc.apply_power_cap(mut reg, tok, cap50) {
		assert false
	} else {
		assert errors.code_of(err) == err_provider_failed
		errors.destroy_error(err)
	}
	assert pc.has_cap_restore()
	hw.cap_fail = false
	restored1 := pc.restore_power_cap(mut reg, tok)!
	assert restored1.limit_watts == 65.0
	assert !pc.has_cap_restore()

	// 2. Apply fails (out-of-bounds response) -> has_cap_restore() stays true and restore succeeds
	hw.override_cap = true
	hw.override_watts = 120.0
	if _ := pc.apply_power_cap(mut reg, tok, cap50) {
		assert false
	} else {
		assert errors.code_of(err) == err_provider_failed
		errors.destroy_error(err)
	}
	assert pc.has_cap_restore()
	hw.override_cap = false
	restored2 := pc.restore_power_cap(mut reg, tok)!
	assert restored2.limit_watts == 65.0
	assert !pc.has_cap_restore()

	// 3. Consecutive applies: apply(50W) -> apply(40W) -> restore_power_cap() restores original 65W
	_ = pc.apply_power_cap(mut reg, tok, cap50)!
	_ = pc.apply_power_cap(mut reg, tok, cap40)!
	assert pc.has_cap_restore()
	restored3 := pc.restore_power_cap(mut reg, tok)!
	assert restored3.limit_watts == 65.0
	assert !pc.has_cap_restore()

	// 4. Provider returns wrong cap (55W instead of 65W) during restore_power_cap -> fails and keeps restore slot
	_ = pc.apply_power_cap(mut reg, tok, cap50)!
	hw.override_cap = true
	hw.override_watts = 55.0
	if _ := pc.restore_power_cap(mut reg, tok) {
		assert false
	} else {
		assert errors.code_of(err) == err_provider_failed
		errors.destroy_error(err)
	}
	assert pc.has_cap_restore()
	hw.override_cap = false
	restored4 := pc.restore_power_cap(mut reg, tok)!
	assert restored4.limit_watts == 65.0
	assert !pc.has_cap_restore()

	// 5. Out-of-controller-bounds prior cap in status() -> apply_power_cap rejects BEFORE invoking apply_cap_fn
	calls_before := hw.cap_calls
	hw.cap = PowerCap{
		...hw.cap
		limit_watts: 120.0
	}
	if _ := pc.apply_power_cap(mut reg, tok, cap50) {
		assert false
	} else {
		assert errors.code_of(err) == err_provider_failed
		errors.destroy_error(err)
	}
	assert hw.cap_calls == calls_before
}

fn test_status_rejects_invalid_available_thermal_and_restore_checks_controller_bounds() ! {
	dom := energy.new_domain(1, .package, 0, false)!
	mut hw := make_test_hw(dom)
	defer {
		unsafe { free(hw) }
	}
	mut mc := clock.new_manual_clock(clock.from_v_time(time.unix(1700000000), .manual)!, 0)!
	defer {
		mc.destroy()
	}
	clk := observe.manual_clock_ref(mc)!
	mut reg := capabilities.new_registry(capabilities.RegistryConfig{
		max_capabilities:     16
		max_delegation_depth: 3
		clock:                clk
	})!
	defer {
		reg.destroy()
	}
	tok := reg.issue_root(capabilities.CapabilitySpec{
		scope:           '/sys/power'
		tenant_id:       'test-tenant'
		rights:          capabilities.right_read | capabilities.right_write
		expires_at_unix: 1700001000
	})!

	// Set initial cap right at controller min_cap_watts boundary (20.0 W).
	hw.cap = PowerCap{
		domain:      dom
		limit_watts: 20.0
		window_us:   1_000_000
		min_watts:   15.0
		max_watts:   150.0
		enforced:    true
	}
	mut pc := new_controller(ControllerConfig{
		domain:                  dom
		access_mode:             .authorized_write
		required_scope:          '/sys/power/pkg0'
		authority:               &reg
		min_cap_watts:           20.0
		max_cap_watts:           100.0
		supported_governor_mask: governor_bit(.balanced)
		status_fn:               stub_status_read
		apply_cap_fn:            stub_apply_cap
		user_data:               voidptr(hw)
		is_simulated_provider:   true
	})!
	defer {
		pc.destroy()
	}

	// Available thermal sensor with NaN temperature or sensor_id == 0 must be rejected by status().
	hw.thermal = ThermalSensor{
		sensor_id:            1
		temp_celsius:         math.nan()
		critical_celsius:     95.0
		calibration_offset_c: 0.0
		observed_mono_ns:     1_000_000_000
		clock_domain_id:      1
		quality:              .direct_calibrated
	}
	if _ := pc.status() {
		assert false
	} else {
		assert errors.code_of(err) == err_provider_failed
		errors.destroy_error(err)
	}

	hw.thermal = ThermalSensor{
		sensor_id:            0
		temp_celsius:         42.0
		critical_celsius:     95.0
		calibration_offset_c: 0.0
		observed_mono_ns:     1_000_000_000
		clock_domain_id:      1
		quality:              .direct_calibrated
	}
	if _ := pc.status() {
		assert false
	} else {
		assert errors.code_of(err) == err_provider_failed
		errors.destroy_error(err)
	}

	// Unavailable thermal sensor is still allowed through status() without failing device status.
	hw.thermal = ThermalSensor{
		sensor_id:            1
		temp_celsius:         0.0
		critical_celsius:     95.0
		calibration_offset_c: 0.0
		observed_mono_ns:     1_000_000_000
		clock_domain_id:      1
		quality:              .unavailable
	}
	st_unavail := pc.status()!
	assert st_unavail.has_thermal && st_unavail.thermal.quality == .unavailable

	// Apply a 50 W cap, then simulate restore returning 19.9999995 W (< pc.min_cap_watts = 20.0 W,
	// yet within 1e-6 of restore_cap = 20.0 W): restore_power_cap must reject out-of-controller-bounds.
	_ = pc.apply_power_cap(mut reg, tok, PowerCap{
		domain:      dom
		limit_watts: 50.0
		window_us:   1_000_000
		min_watts:   15.0
		max_watts:   150.0
		enforced:    true
	})!
	hw.override_cap = true
	hw.override_watts = 19.9999995
	if _ := pc.restore_power_cap(mut reg, tok) {
		assert false
	} else {
		assert errors.code_of(err) == err_provider_failed
		errors.destroy_error(err)
	}
	assert pc.has_cap_restore()
	hw.override_cap = false

	// Restore returning enforced == false when prior snapshot had enforced == true must fail.
	hw.override_enforced = true
	hw.override_enforced_val = false
	if _ := pc.restore_power_cap(mut reg, tok) {
		assert false
	} else {
		assert errors.code_of(err) == err_provider_failed
		errors.destroy_error(err)
	}
	assert pc.has_cap_restore()
	hw.override_enforced = false
	restored := pc.restore_power_cap(mut reg, tok)!
	assert restored.limit_watts == 20.0
	assert restored.enforced

	// Upper controller bound: prior snapshot at max_cap_watts (100.0 W), restore returns 100.0000005 W.
	hw.cap = PowerCap{
		domain:      dom
		limit_watts: 100.0
		window_us:   1_000_000
		min_watts:   15.0
		max_watts:   150.0
		enforced:    true
	}
	_ = pc.apply_power_cap(mut reg, tok, PowerCap{
		domain:      dom
		limit_watts: 50.0
		window_us:   1_000_000
		min_watts:   15.0
		max_watts:   150.0
		enforced:    true
	})!
	hw.override_cap = true
	hw.override_watts = 100.0000005
	if _ := pc.restore_power_cap(mut reg, tok) {
		assert false
	} else {
		assert errors.code_of(err) == err_provider_failed
		errors.destroy_error(err)
	}
	assert pc.has_cap_restore()
	hw.override_cap = false
	restored_hi := pc.restore_power_cap(mut reg, tok)!
	assert restored_hi.limit_watts == 100.0

	// Tiny cap scale [1e-12, 1.0]: restore returning 5e-7 W for 1e-12 W snapshot must fail.
	hw.cap = PowerCap{
		domain:      dom
		limit_watts: 1e-12
		window_us:   1_000_000
		min_watts:   1e-12
		max_watts:   1.0
		enforced:    true
	}
	mut pc_tiny := new_controller(ControllerConfig{
		domain:                  dom
		access_mode:             .authorized_write
		required_scope:          '/sys/power/pkg0'
		authority:               &reg
		min_cap_watts:           1e-12
		max_cap_watts:           1.0
		supported_governor_mask: governor_bit(.balanced)
		status_fn:               stub_status_read
		apply_cap_fn:            stub_apply_cap
		user_data:               voidptr(hw)
		is_simulated_provider:   true
	})!
	defer {
		pc_tiny.destroy()
	}
	_ = pc_tiny.apply_power_cap(mut reg, tok, PowerCap{
		domain:      dom
		limit_watts: 0.5
		window_us:   1_000_000
		min_watts:   1e-12
		max_watts:   1.0
		enforced:    true
	})!
	hw.override_cap = true
	hw.override_watts = 5e-7
	if _ := pc_tiny.restore_power_cap(mut reg, tok) {
		assert false
	} else {
		assert errors.code_of(err) == err_provider_failed
		errors.destroy_error(err)
	}
	assert pc_tiny.has_cap_restore()
	hw.override_cap = false
	restored_tiny := pc_tiny.restore_power_cap(mut reg, tok)!
	assert restored_tiny.limit_watts == 1e-12
}
