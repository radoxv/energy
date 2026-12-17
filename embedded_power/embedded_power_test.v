module embedded_power

import base.errors
import base.realtime
import embedded
import embedded.board
import math

struct EpStub {
mut:
	sleep_calls   int
	battery_calls int
	next_wake     WakeEvent
	next_battery  BatteryState
	fail_sleep    bool
	fail_battery  bool
}

fn stub_sleep(target SleepMode, mask u32, user_data voidptr) !WakeEvent {
	_ = target
	_ = mask
	mut st := unsafe { &EpStub(user_data) }
	st.sleep_calls++
	if st.fail_sleep {
		return errors.new_literal(err_provider_failed, .unavailable, 'sleep hw fault')
	}
	return st.next_wake
}

fn stub_battery(user_data voidptr) !BatteryState {
	mut st := unsafe { &EpStub(user_data) }
	st.battery_calls++
	if st.fail_battery {
		return errors.new_literal(err_provider_failed, .unavailable, 'fuel gauge fault')
	}
	return st.next_battery
}

fn make_test_board(prof &realtime.ExecutionProfile, caps []board.Capability) !board.Board {
	return board.new_board(board.BoardConfig{
		id:           'ep-test-board'
		revision:     'r1'
		arch:         'armv7e-m'
		profile:      unsafe { prof }
		capabilities: caps
	})
}

fn make_default_caps() []board.Capability {
	mut caps := []board.Capability{cap: 3}
	unsafe { caps.flags.set(.noslices) }
	caps << board.Capability{
		kind:  .low_power_sleep
		state: .supported
	}
	caps << board.Capability{
		kind:  .rtc
		state: .supported
	}
	caps << board.Capability{
		kind:  .gpio
		state: .supported
	}
	return caps
}

fn test_unset_and_invalid_configs_fail_closed() ! {
	caps := make_default_caps()
	defer {
		unsafe { caps.free() }
	}
	mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
	defer {
		prof.destroy()
	}
	mut brd := make_test_board(&prof, caps)!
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
		typical_power_uw:    500
	}

	// Zero-value DevicePower fails closed.
	mut zero_dp := DevicePower{}
	assert !zero_dp.is_valid()
	assert !zero_dp.can_transition(.active, .deep_sleep)
	assert zero_dp.last_wake() == none
	if _ := zero_dp.enter_sleep(.deep_sleep, wake_source_bit(.rtc_alarm)) {
		assert false, 'expected uninitialized error'
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
	zero_dp.close()
	zero_dp.destroy()

	// Unset initial_mode rejected.
	mut stub := EpStub{}
	if mut dp := new_device_power(DevicePowerConfig{
		board_ref:       &brd
		initial_mode:    .unset
		transitions:     rules
		sleep_fn:        stub_sleep
		user_data:       voidptr(&stub)
		clock_domain_id: 1
	}) {
		dp.destroy()
		assert false, 'expected unset initial_mode error'
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	// Duplicate (from, to) rules rejected.
	mut dup_rules := []SleepTransitionRule{cap: 2}
	unsafe { dup_rules.flags.set(.noslices) }
	defer {
		unsafe { dup_rules.free() }
	}
	dup_rules << rules[0]
	dup_rules << SleepTransitionRule{
		from:                .active
		to:                  .deep_sleep
		required_capability: .gpio
		wake_sources_mask:   wake_source_bit(.gpio_irq)
		typical_power_uw:    600
	}
	if mut dp := new_device_power(DevicePowerConfig{
		board_ref:       &brd
		initial_mode:    .active
		transitions:     dup_rules
		sleep_fn:        stub_sleep
		user_data:       voidptr(&stub)
		clock_domain_id: 1
	}) {
		dp.destroy()
		assert false, 'expected duplicate transition rule error'
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
}

fn test_board_capability_enforces_low_power_sleep_first() ! {
	// Board supports .rtc, but NOT .low_power_sleep.
	mut caps := []board.Capability{cap: 1}
	unsafe { caps.flags.set(.noslices) }
	defer {
		unsafe { caps.free() }
	}
	caps << board.Capability{
		kind:  .rtc
		state: .supported
	}
	mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
	defer {
		prof.destroy()
	}
	mut brd := make_test_board(&prof, caps)!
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
		typical_power_uw:    500
	}
	mut stub := EpStub{}
	mut dp := new_device_power(DevicePowerConfig{
		board_ref:       &brd
		initial_mode:    .active
		transitions:     rules
		sleep_fn:        stub_sleep
		user_data:       voidptr(&stub)
		clock_domain_id: 1
	})!
	defer {
		dp.destroy()
	}

	assert !dp.can_transition(.active, .deep_sleep)
	if _ := dp.enter_sleep(.deep_sleep, wake_source_bit(.rtc_alarm)) {
		assert false, 'expected unsupported capability'
	} else {
		assert errors.code_of(err) == err_unsupported_capability
		assert errors.category_of(err) == .unsupported
		errors.destroy_error(err)
	}
	assert stub.sleep_calls == 0
	assert dp.current_mode() == .active
	assert dp.last_wake() == none
}

fn test_sleep_wake_attribution_and_atomicity() ! {
	caps := make_default_caps()
	defer {
		unsafe { caps.free() }
	}
	mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
	defer {
		prof.destroy()
	}
	mut brd := make_test_board(&prof, caps)!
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
		to:                  .deep_sleep
		required_capability: .rtc
		wake_sources_mask:   wake_source_bit(.rtc_alarm) | wake_source_bit(.gpio_irq)
		typical_power_uw:    500
	}
	rules << SleepTransitionRule{
		from:                .active
		to:                  .off
		required_capability: .gpio
		wake_sources_mask:   0
		typical_power_uw:    10
	}

	mut stub := EpStub{
		next_wake: WakeEvent{
			source:              .rtc_alarm
			sleep_mode:          .deep_sleep
			slept_ns:            500_000_000
			observed_mono_ns:    2_000_000_000
			clock_domain_id:     7
			measured_energy_uj:  120
			has_measured_energy: true
		}
	}
	mut dp := new_device_power(DevicePowerConfig{
		board_ref:       &brd
		initial_mode:    .active
		transitions:     rules
		sleep_fn:        stub_sleep
		user_data:       voidptr(&stub)
		clock_domain_id: 7
	})!
	defer {
		dp.destroy()
	}

	assert dp.can_transition(.active, .deep_sleep)
	assert dp.can_transition(.active, .off)
	assert !dp.can_transition(.active, .hibernate)

	// Illegal transition rejected atomically.
	if _ := dp.enter_sleep(.hibernate, wake_source_bit(.rtc_alarm)) {
		assert false, 'expected illegal transition'
	} else {
		assert errors.code_of(err) == err_invalid_transition
		assert errors.category_of(err) == .conflict
		errors.destroy_error(err)
	}
	assert stub.sleep_calls == 0

	// Disallowed wake source rejected atomically.
	if _ := dp.enter_sleep(.deep_sleep, wake_source_bit(.ble_radio)) {
		assert false, 'expected disallowed wake source'
	} else {
		assert errors.code_of(err) == err_unsupported_wake_source
		errors.destroy_error(err)
	}
	assert stub.sleep_calls == 0

	// Undefined wake source bits rejected atomically.
	if _ := dp.enter_sleep(.deep_sleep, u32(1) << 15) {
		assert false, 'expected undefined wake bit rejection'
	} else {
		assert errors.code_of(err) == err_unsupported_wake_source
		errors.destroy_error(err)
	}
	assert stub.sleep_calls == 0

	// .unset target rejected.
	if _ := dp.enter_sleep(.unset, wake_source_bit(.rtc_alarm)) {
		assert false, 'expected invalid input for .unset target'
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}

	// Provider WakeEvent clock-domain mismatch rejected atomically.
	stub.next_wake = WakeEvent{
		source:          .rtc_alarm
		sleep_mode:      .deep_sleep
		clock_domain_id: 99
	}
	if _ := dp.enter_sleep(.deep_sleep, wake_source_bit(.rtc_alarm)) {
		assert false, 'expected clock domain mismatch'
	} else {
		assert errors.code_of(err) == err_clock_domain_mismatch
		errors.destroy_error(err)
	}
	assert dp.last_wake() == none

	// Provider WakeEvent .unset source rejected atomically.
	stub.next_wake = WakeEvent{
		source:          .unset
		sleep_mode:      .deep_sleep
		clock_domain_id: 7
	}
	if _ := dp.enter_sleep(.deep_sleep, wake_source_bit(.rtc_alarm)) {
		assert false, 'expected provider failed for .unset source'
	} else {
		assert errors.code_of(err) == err_provider_failed
		errors.destroy_error(err)
	}
	assert dp.last_wake() == none

	// Provider WakeEvent wrong sleep_mode rejected atomically.
	stub.next_wake = WakeEvent{
		source:          .rtc_alarm
		sleep_mode:      .light_sleep
		clock_domain_id: 7
	}
	if _ := dp.enter_sleep(.deep_sleep, wake_source_bit(.rtc_alarm)) {
		assert false, 'expected provider failed for wrong mode'
	} else {
		assert errors.code_of(err) == err_provider_failed
		errors.destroy_error(err)
	}
	assert dp.last_wake() == none

	// Valid sleep & wake attribution commits last_wake and returns to .active.
	stub.next_wake = WakeEvent{
		source:              .rtc_alarm
		sleep_mode:          .deep_sleep
		slept_ns:            500_000_000
		observed_mono_ns:    2_000_000_000
		clock_domain_id:     7
		measured_energy_uj:  120
		has_measured_energy: true
	}
	ev := dp.enter_sleep(.deep_sleep, wake_source_bit(.rtc_alarm))!
	assert ev.source == .rtc_alarm
	assert dp.current_mode() == .active
	lw := dp.last_wake() or {
		assert false, 'expected last_wake'
		return
	}
	assert lw.measured_energy_uj == 120

	// Closed device returns err_closed and idempotent destroy().
	dp.close()
	dp.close()
	assert !dp.is_valid()
	if _ := dp.enter_sleep(.deep_sleep, wake_source_bit(.rtc_alarm)) {
		assert false, 'expected err_closed'
	} else {
		assert errors.code_of(err) == err_closed
		assert errors.category_of(err) == .closed
		errors.destroy_error(err)
	}
	dp.destroy()
	dp.destroy()
}

fn test_estimate_sleep_energy_and_wake_cost_provenance() ! {
	caps := make_default_caps()
	defer {
		unsafe { caps.free() }
	}
	mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
	defer {
		prof.destroy()
	}
	mut brd := make_test_board(&prof, caps)!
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
		to:                  .deep_sleep
		required_capability: .rtc
		wake_sources_mask:   wake_source_bit(.rtc_alarm)
		typical_power_uw:    500
	}
	rules << SleepTransitionRule{
		from:                .active
		to:                  .hibernate
		required_capability: .rtc
		wake_sources_mask:   wake_source_bit(.rtc_alarm)
		typical_power_uw:    4_000_000_000
	}

	mut stub := EpStub{}
	mut dp := new_device_power(DevicePowerConfig{
		board_ref:       &brd
		initial_mode:    .active
		transitions:     rules
		sleep_fn:        stub_sleep
		user_data:       voidptr(&stub)
		clock_domain_id: 1
	})!
	defer {
		dp.destroy()
	}

	// Exact ceiling: 500 uW * 500_000_000 ns = 250 uJ.
	c1 := dp.estimate_sleep_energy(.active, .deep_sleep, 500_000_000)!
	assert c1.kind() == .estimated
	assert c1.amount()? == 250

	// Ceiling rounds up fractional microjoule: 500 uW * 1 ns -> 1 uJ.
	c2 := dp.estimate_sleep_energy(.active, .deep_sleep, 1)!
	assert c2.kind() == .estimated
	assert c2.amount()? == 1

	// Zero duration -> 0 uJ estimated.
	c0 := dp.estimate_sleep_energy(.active, .deep_sleep, 0)!
	assert c0.kind() == .estimated
	assert c0.amount()? == 0

	// Overflow boundary: max_u64 ns with 4e9 uW overflows u64.
	if _ := dp.estimate_sleep_energy(.active, .hibernate, ~u64(0)) {
		assert false, 'expected overflow error'
	} else {
		assert errors.code_of(err) == err_overflow
		assert errors.category_of(err) == .limit_exceeded
		errors.destroy_error(err)
	}

	// Measured vs unavailable wake_energy_cost.
	m_cost := wake_energy_cost(WakeEvent{
		measured_energy_uj:  120
		has_measured_energy: true
	})
	assert m_cost.kind() == .measured
	assert m_cost.amount()? == 120

	u_cost := wake_energy_cost(WakeEvent{
		measured_energy_uj:  120
		has_measured_energy: false
	})
	assert u_cost.kind() == .unavailable
	assert u_cost.amount() == none
}

fn test_battery_state_and_thermal_bridge() ! {
	caps := make_default_caps()
	defer {
		unsafe { caps.free() }
	}
	mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
	defer {
		prof.destroy()
	}
	mut brd := make_test_board(&prof, caps)!
	defer {
		brd.destroy()
	}

	mut stub := EpStub{
		next_battery: BatteryState{
			has_soc:                 true
			soc_percent:             82.5
			soc_uncertainty_percent: 1.5
			voltage_mv:              3850
			current_ma:              -400
			temp_celsius:            28.0
			has_temp:                true
			remaining_wh:            4.2
			has_remaining_wh:        true
			health:                  .unknown
			quality:                 .direct_calibrated
			observed_mono_ns:        1_000_000_000
			clock_domain_id:         5
		}
	}
	mut dp := new_device_power(DevicePowerConfig{
		board_ref:         &brd
		initial_mode:      .active
		battery_available: true
		battery_fn:        stub_battery
		user_data:         voidptr(&stub)
		clock_domain_id:   5
	})!
	defer {
		dp.destroy()
	}

	// Calibrated battery with health == .unknown and has_soc == true is valid!
	st := dp.battery()!
	assert st.is_known_soc()
	assert math.abs(st.power_watts_signed()! - (-1.54)) < 1e-9
	tq := st.temperature_quantity()!
	assert math.abs(tq.value() - 28.0) < 1e-9

	sensor := battery_thermal_sensor(st, 3, 65.0)!
	assert sensor.sensor_id == 3
	assert math.abs(sensor.temp_celsius - 28.0) < 1e-9
	assert sensor.clock_domain_id == 5

	// has_soc == false is valid when voltage_mv > 0, and is_known_soc() == false.
	stub.next_battery = BatteryState{
		has_soc:          false
		soc_percent:      0.0
		voltage_mv:       3700
		current_ma:       0
		health:           .good
		quality:          .direct_calibrated
		observed_mono_ns: 1_000_000_000
		clock_domain_id:  5
	}
	no_soc := dp.battery()!
	assert !no_soc.is_known_soc()

	// Unavailable battery rejected (never 0%).
	stub.next_battery = BatteryState{
		health:          .absent
		quality:         .unavailable
		clock_domain_id: 5
	}
	if _ := dp.battery() {
		assert false, 'expected battery unavailable'
	} else {
		assert errors.code_of(err) == err_battery_unavailable
		errors.destroy_error(err)
	}

	// Out-of-range SoC rejected.
	stub.next_battery = BatteryState{
		has_soc:          true
		soc_percent:      105.0
		voltage_mv:       3700
		health:           .good
		quality:          .direct_calibrated
		observed_mono_ns: 1_000_000_000
		clock_domain_id:  5
	}
	if _ := dp.battery() {
		assert false, 'expected invalid battery state'
	} else {
		assert errors.code_of(err) == err_invalid_battery_state
		errors.destroy_error(err)
	}

	// Clock domain mismatch rejected.
	stub.next_battery = BatteryState{
		has_soc:          true
		soc_percent:      50.0
		voltage_mv:       3700
		health:           .good
		quality:          .direct_calibrated
		observed_mono_ns: 1_000_000_000
		clock_domain_id:  999
	}
	if _ := dp.battery() {
		assert false, 'expected clock domain mismatch'
	} else {
		assert errors.code_of(err) == err_clock_domain_mismatch
		errors.destroy_error(err)
	}
}

fn test_sleep_mode_to_embedded_power_state() {
	assert SleepMode.unset.to_embedded_power_state() == embedded.PowerState.unset
	assert SleepMode.unknown.to_embedded_power_state() == embedded.PowerState.unknown
	assert SleepMode.active.to_embedded_power_state() == embedded.PowerState.active
	assert SleepMode.light_sleep.to_embedded_power_state() == embedded.PowerState.low_power
	assert SleepMode.deep_sleep.to_embedded_power_state() == embedded.PowerState.sleep
	assert SleepMode.hibernate.to_embedded_power_state() == embedded.PowerState.sleep
	assert SleepMode.off.to_embedded_power_state() == embedded.PowerState.off
}

fn test_off_power_on_wake_vs_off_ack_and_unrequested_power_on() ! {
	caps := make_default_caps()
	defer {
		unsafe { caps.free() }
	}
	mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
	defer {
		prof.destroy()
	}
	mut brd := make_test_board(&prof, caps)!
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
		to:                  .deep_sleep
		required_capability: .rtc
		wake_sources_mask:   wake_source_bit(.rtc_alarm)
		typical_power_uw:    500
	}
	rules << SleepTransitionRule{
		from:                .active
		to:                  .off
		required_capability: .gpio
		wake_sources_mask:   0
		typical_power_uw:    0
	}

	mut stub := EpStub{}
	mut dp := new_device_power(DevicePowerConfig{
		board_ref:       &brd
		initial_mode:    .active
		transitions:     rules
		sleep_fn:        stub_sleep
		user_data:       voidptr(&stub)
		clock_domain_id: 7
	})!
	defer {
		dp.destroy()
	}

	// Unrequested .power_on rejected for non-.off sleep target.
	stub.next_wake = WakeEvent{
		source:          .power_on
		sleep_mode:      .deep_sleep
		slept_ns:        100
		clock_domain_id: 7
	}
	if _ := dp.enter_sleep(.deep_sleep, wake_source_bit(.rtc_alarm)) {
		assert false, 'expected unenabled .power_on rejection for .deep_sleep'
	} else {
		assert errors.code_of(err) == err_provider_failed
		errors.destroy_error(err)
	}
	assert dp.current_mode() == .active

	// Target .off returning .power_on wake transitions to .active and records last_wake.
	stub.next_wake = WakeEvent{
		source:          .power_on
		sleep_mode:      .off
		slept_ns:        1_000_000
		clock_domain_id: 7
	}
	ev_wake := dp.enter_sleep(.off, 0)!
	assert ev_wake.source == .power_on
	assert dp.current_mode() == .active
	lw1 := dp.last_wake() or {
		assert false, 'expected last_wake after .power_on'
		return
	}
	assert lw1.source == .power_on

	// Target .off returning .unknown with slept_ns == 0 acknowledges .off.
	stub.next_wake = WakeEvent{
		source:          .unknown
		sleep_mode:      .off
		slept_ns:        0
		clock_domain_id: 7
	}
	ev_off := dp.enter_sleep(.off, 0)!
	assert ev_off.source == .unknown
	assert dp.current_mode() == .off
	lw2 := dp.last_wake() or {
		assert false, 'expected last_wake after .off ack'
		return
	}
	assert lw2.source == .unknown
}

fn test_simulated_wake_cost_and_zero_power_unavailable() ! {
	caps := make_default_caps()
	defer {
		unsafe { caps.free() }
	}
	mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
	defer {
		prof.destroy()
	}
	mut brd := make_test_board(&prof, caps)!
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
		typical_power_uw:    0
	}

	mut stub := EpStub{}
	mut hw_dp := new_device_power(DevicePowerConfig{
		board_ref:             &brd
		initial_mode:          .active
		transitions:           rules
		sleep_fn:              stub_sleep
		user_data:             voidptr(&stub)
		clock_domain_id:       1
		is_simulated_provider: false
	})!
	defer {
		hw_dp.destroy()
	}

	mut sim_dp := new_device_power(DevicePowerConfig{
		board_ref:             &brd
		initial_mode:          .active
		transitions:           rules
		sleep_fn:              stub_sleep
		user_data:             voidptr(&stub)
		clock_domain_id:       1
		is_simulated_provider: true
	})!
	defer {
		sim_dp.destroy()
	}

	assert !hw_dp.is_simulated()
	assert sim_dp.is_simulated()

	ev := WakeEvent{
		measured_energy_uj:  250
		has_measured_energy: true
	}
	hw_cost := hw_dp.wake_cost(ev)
	assert hw_cost.kind() == .measured
	assert hw_cost.amount()? == 250

	sim_cost := sim_dp.wake_cost(ev)
	assert sim_cost.kind() == .estimated
	assert sim_cost.amount()? == 250

	unavail_cost := sim_dp.wake_cost(WakeEvent{
		measured_energy_uj:  250
		has_measured_energy: false
	})
	assert unavail_cost.kind() == .unavailable

	// Rule with typical_power_uw == 0 and duration_ns > 0 returns unavailable.
	est_unavail := hw_dp.estimate_sleep_energy(.active, .deep_sleep, 1_000_000)!
	assert est_unavail.kind() == .unavailable
	assert est_unavail.amount() == none

	// Zero duration with typical_power_uw == 0 is exact 0 estimated.
	est_zero := hw_dp.estimate_sleep_energy(.active, .deep_sleep, 0)!
	assert est_zero.kind() == .estimated
	assert est_zero.amount()? == 0

	// Uninitialized, closed, or destroyed DevicePower must fail closed to .unavailable in wake_cost().
	zero_dp := DevicePower{}
	assert zero_dp.wake_cost(ev).kind() == .unavailable
	hw_dp.close()
	assert hw_dp.wake_cost(ev).kind() == .unavailable
	hw_dp.destroy()
	assert hw_dp.wake_cost(ev).kind() == .unavailable
}
