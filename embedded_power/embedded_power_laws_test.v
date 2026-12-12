module embedded_power

import base.errors
import base.realtime
import base.resources
import embedded.board

struct LawEpStub {
mut:
	calls     int
	next_wake WakeEvent
}

fn law_sleep_fn(target SleepMode, mask u32, user_data voidptr) !WakeEvent {
	_ = target
	_ = mask
	mut st := unsafe { &LawEpStub(user_data) }
	st.calls++
	return st.next_wake
}

fn test_law_transition_graph_and_capability_closure() ! {
	mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
	defer {
		prof.destroy()
	}

	// Board supports .low_power_sleep and .rtc, but NOT .ble.
	mut caps := []board.Capability{cap: 3}
	unsafe { caps.flags.set(.noslices) }
	defer {
		unsafe { caps.free() }
	}
	caps << board.Capability{
		kind:  .low_power_sleep
		state: .supported
	}
	caps << board.Capability{
		kind:  .rtc
		state: .supported
	}
	caps << board.Capability{
		kind:  .ble
		state: .unsupported
	}

	mut brd := board.new_board(board.BoardConfig{
		id:           'law-board'
		revision:     'r1'
		arch:         'armv7e-m'
		profile:      &prof
		capabilities: caps
	})!
	defer {
		brd.destroy()
	}

	mut rules := []SleepTransitionRule{cap: 2}
	unsafe { rules.flags.set(.noslices) }
	defer {
		unsafe { rules.free() }
	}
	rules << SleepTransitionRule{
		from:                .active
		to:                  .light_sleep
		required_capability: .rtc
		wake_sources_mask:   wake_source_bit(.rtc_alarm)
		typical_power_uw:    1000
	}
	rules << SleepTransitionRule{
		from:                .active
		to:                  .deep_sleep
		required_capability: .ble
		wake_sources_mask:   wake_source_bit(.ble_radio)
		typical_power_uw:    200
	}

	mut stub := LawEpStub{
		next_wake: WakeEvent{
			source:          .rtc_alarm
			sleep_mode:      .light_sleep
			clock_domain_id: 1
		}
	}
	mut dp := new_device_power(DevicePowerConfig{
		board_ref:       &brd
		initial_mode:    .active
		transitions:     rules
		sleep_fn:        law_sleep_fn
		user_data:       voidptr(&stub)
		clock_domain_id: 1
	})!
	defer {
		dp.destroy()
	}

	modes := [SleepMode.unset, .unknown, .active, .light_sleep, .deep_sleep, .hibernate, .off]!
	for from in modes {
		for to in modes {
			allowed := dp.can_transition(from, to)
			if from == .active && to == .light_sleep {
				assert allowed
			} else {
				// Undeclared or unsupported-capability transitions must be closed.
				assert !allowed
			}
		}
	}

	// Unsupported capability never invokes sleep_fn and preserves mode.
	if _ := dp.enter_sleep(.deep_sleep, wake_source_bit(.ble_radio)) {
		assert false, 'expected unsupported capability'
	} else {
		assert errors.code_of(err) == err_unsupported_capability
		errors.destroy_error(err)
	}
	assert stub.calls == 0
	assert dp.current_mode() == .active

	// Supported transition invokes sleep_fn once and returns to .active on wake.
	ev := dp.enter_sleep(.light_sleep, wake_source_bit(.rtc_alarm))!
	assert ev.source == .rtc_alarm
	assert stub.calls == 1
	assert dp.current_mode() == .active
}

fn test_law_cost_provenance_and_exact_ceiling_oracle() ! {
	mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
	defer {
		prof.destroy()
	}
	mut caps := []board.Capability{cap: 2}
	unsafe { caps.flags.set(.noslices) }
	defer {
		unsafe { caps.free() }
	}
	caps << board.Capability{
		kind:  .low_power_sleep
		state: .supported
	}
	caps << board.Capability{
		kind:  .rtc
		state: .supported
	}
	mut brd := board.new_board(board.BoardConfig{
		id:           'law-cost-board'
		revision:     'r1'
		arch:         'armv7e-m'
		profile:      &prof
		capabilities: caps
	})!
	defer {
		brd.destroy()
	}

	mut rules := []SleepTransitionRule{cap: 1}
	unsafe { rules.flags.set(.noslices) }
	defer {
		unsafe { rules.free() }
	}
	rules << SleepTransitionRule{
		from:                .active
		to:                  .deep_sleep
		required_capability: .rtc
		wake_sources_mask:   wake_source_bit(.rtc_alarm)
		typical_power_uw:    333
	}

	mut stub := LawEpStub{}
	mut dp := new_device_power(DevicePowerConfig{
		board_ref:       &brd
		initial_mode:    .active
		transitions:     rules
		sleep_fn:        law_sleep_fn
		user_data:       voidptr(&stub)
		clock_domain_id: 1
	})!
	defer {
		dp.destroy()
	}

	// Exact ceiling oracle for small durations where p * ns fits in u64 directly.
	durations := [u64(0), 1, 1_000_000, 3_003_003, 1_000_000_000, 2_500_000_001]!
	for ns in durations {
		c := dp.estimate_sleep_energy(.active, .deep_sleep, ns)!
		assert c.kind() == resources.CostKind.estimated
		prod := u64(333) * ns
		expected := if prod == 0 {
			u64(0)
		} else {
			(prod - u64(1)) / u64(1_000_000_000) + u64(1)
		}
		assert c.amount()? == expected
	}

	// Cost provenance separation law.
	measured := wake_energy_cost(WakeEvent{
		measured_energy_uj:  42
		has_measured_energy: true
	})
	unavailable := wake_energy_cost(WakeEvent{
		measured_energy_uj:  42
		has_measured_energy: false
	})
	assert measured.kind() == resources.CostKind.measured
	assert unavailable.kind() == resources.CostKind.unavailable
	assert unavailable.amount() == none
}
