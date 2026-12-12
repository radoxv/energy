module power

import base.clock
import base.errors
import energy
import observe
import security.capabilities
import time

struct LawHw {
mut:
	cap       PowerCap
	freq      FrequencyPolicy
	cap_calls int
	frq_calls int
}

fn law_status_read(user_data voidptr) !DeviceStatus {
	hw := unsafe { &LawHw(user_data) }
	return DeviceStatus{
		state:                 .active
		current_cap:           hw.cap
		has_cap:               true
		current_freq:          hw.freq
		has_freq:              true
		observed_mono_ns:      1_000_000_000
		is_simulated_provider: true
	}
}

fn law_apply_cap(cap PowerCap, user_data voidptr) !PowerCap {
	mut hw := unsafe { &LawHw(user_data) }
	hw.cap_calls++
	hw.cap = cap
	return cap
}

fn law_apply_freq(pol FrequencyPolicy, user_data voidptr) !FrequencyPolicy {
	mut hw := unsafe { &LawHw(user_data) }
	hw.frq_calls++
	hw.freq = pol
	return pol
}

fn test_law_read_only_and_capability_zero_call_invariant() ! {
	dom := energy.new_domain(1, .package, 0, false)!
	mut hw := LawHw{
		cap:  PowerCap{
			domain:      dom
			limit_watts: 65.0
			window_us:   1_000_000
			min_watts:   15.0
			max_watts:   150.0
		}
		freq: FrequencyPolicy{
			governor: .balanced
			min_khz:  800_000
			max_khz:  3_200_000
		}
	}
	mut mc := clock.new_manual_clock(clock.from_v_time(time.unix(1700000000), .manual)!, 0)!
	defer {
		mc.destroy()
	}
	clk := observe.manual_clock_ref(mc)!
	mut reg := capabilities.new_registry(capabilities.RegistryConfig{
		max_capabilities:     8
		max_delegation_depth: 2
		clock:                clk
	})!
	defer {
		reg.destroy()
	}
	read_only_tok := reg.issue_root(capabilities.CapabilitySpec{
		scope:           '/sys/power'
		tenant_id:       'law'
		rights:          capabilities.right_read
		expires_at_unix: 1700001000
	})!

	mut ro_pc := new_controller(ControllerConfig{
		domain:                  dom
		access_mode:             .read_only
		min_cap_watts:           15.0
		max_cap_watts:           120.0
		supported_governor_mask: all_governor_bits
		status_fn:               law_status_read
		apply_cap_fn:            law_apply_cap
		apply_freq_fn:           law_apply_freq
		user_data:               voidptr(&hw)
	})!
	defer {
		ro_pc.destroy()
	}

	mut aw_pc := new_controller(ControllerConfig{
		domain:                  dom
		access_mode:             .authorized_write
		required_scope:          '/sys/power/pkg0'
		authority:               &reg
		min_cap_watts:           15.0
		max_cap_watts:           120.0
		supported_governor_mask: all_governor_bits
		status_fn:               law_status_read
		apply_cap_fn:            law_apply_cap
		apply_freq_fn:           law_apply_freq
		user_data:               voidptr(&hw)
	})!
	defer {
		aw_pc.destroy()
	}

	for i in 0 .. 16 {
		cap := PowerCap{
			domain:      dom
			limit_watts: 30.0 + f64(i) * 4.0
			window_us:   1_000_000
			min_watts:   15.0
			max_watts:   150.0
		}
		if _ := ro_pc.apply_power_cap(mut reg, read_only_tok, cap) {
			assert false
		} else {
			assert errors.code_of(err) == err_read_only
			errors.destroy_error(err)
		}
		if _ := aw_pc.apply_power_cap(mut reg, read_only_tok, cap) {
			assert false
		} else {
			assert errors.code_of(err) == err_unauthorized
			errors.destroy_error(err)
		}
	}
	assert hw.cap_calls == 0
	assert hw.frq_calls == 0
}

fn test_law_apply_restore_inverse_and_second_restore_rejected() ! {
	dom := energy.new_domain(1, .package, 0, false)!
	initial_cap := PowerCap{
		domain:      dom
		limit_watts: 65.0
		window_us:   1_000_000
		min_watts:   15.0
		max_watts:   150.0
		enforced:    true
	}
	initial_freq := FrequencyPolicy{
		governor: .balanced
		min_khz:  800_000
		max_khz:  3_200_000
	}
	mut hw := LawHw{
		cap:  initial_cap
		freq: initial_freq
	}
	mut mc := clock.new_manual_clock(clock.from_v_time(time.unix(1700000000), .manual)!, 0)!
	defer {
		mc.destroy()
	}
	clk := observe.manual_clock_ref(mc)!
	mut reg := capabilities.new_registry(capabilities.RegistryConfig{
		max_capabilities:     8
		max_delegation_depth: 2
		clock:                clk
	})!
	defer {
		reg.destroy()
	}
	tok := reg.issue_root(capabilities.CapabilitySpec{
		scope:           '/sys/power'
		tenant_id:       'law'
		rights:          capabilities.right_write
		expires_at_unix: 1700001000
	})!

	mut pc := new_controller(ControllerConfig{
		domain:                  dom
		access_mode:             .authorized_write
		required_scope:          '/sys/power/pkg0'
		authority:               &reg
		min_cap_watts:           15.0
		max_cap_watts:           120.0
		supported_governor_mask: all_governor_bits
		status_fn:               law_status_read
		apply_cap_fn:            law_apply_cap
		apply_freq_fn:           law_apply_freq
		user_data:               voidptr(&hw)
	})!
	defer {
		pc.destroy()
	}

	for i in 0 .. 10 {
		target_cap := PowerCap{
			domain:      dom
			limit_watts: 25.0 + f64(i) * 5.0
			window_us:   1_000_000
			min_watts:   15.0
			max_watts:   150.0
			enforced:    true
		}
		rcpt := pc.apply_power_cap(mut reg, tok, target_cap)!
		assert rcpt.previous_cap.limit_watts == initial_cap.limit_watts
		assert rcpt.applied_cap.limit_watts == target_cap.limit_watts
		assert pc.has_cap_restore()

		restored_cap := pc.restore_power_cap(mut reg, tok)!
		assert restored_cap.limit_watts == initial_cap.limit_watts
		assert !pc.has_cap_restore()

		if _ := pc.restore_power_cap(mut reg, tok) {
			assert false
		} else {
			assert errors.code_of(err) == err_no_restore_state
			errors.destroy_error(err)
		}

		applied_freq := pc.apply_frequency_policy(mut reg, tok, FrequencyPolicy{
			governor: .performance
			min_khz:  1_200_000
			max_khz:  4_000_000
		})!
		assert applied_freq.governor == .performance
		assert pc.has_freq_restore()

		restored_freq := pc.restore_frequency_policy(mut reg, tok)!
		assert restored_freq.governor == initial_freq.governor
		assert !pc.has_freq_restore()

		if _ := pc.restore_frequency_policy(mut reg, tok) {
			assert false
		} else {
			assert errors.code_of(err) == err_no_restore_state
			errors.destroy_error(err)
		}
	}
}
