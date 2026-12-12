module main

import base.errors
import base.realtime
import base.resources
import drift_v
import embedded
import embedded.board
import energy.embedded_power
import x.json2

struct DriftEpStub {
mut:
	sleep_calls  int
	next_wake    embedded_power.WakeEvent
	next_battery embedded_power.BatteryState
}

fn drift_ep_sleep(target embedded_power.SleepMode, mask u32, user_data voidptr) !embedded_power.WakeEvent {
	_ = target
	_ = mask
	mut st := unsafe { &DriftEpStub(user_data) }
	st.sleep_calls++
	return st.next_wake
}

fn drift_ep_battery(user_data voidptr) !embedded_power.BatteryState {
	st := unsafe { &DriftEpStub(user_data) }
	return st.next_battery
}

fn make_drift_board(has_low_power_sleep bool) !board.Board {
	mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
	defer {
		prof.destroy()
	}
	mut caps := []board.Capability{cap: 3}
	unsafe { caps.flags.set(.noslices) }
	defer {
		unsafe { caps.free() }
	}
	if has_low_power_sleep {
		caps << board.Capability{
			kind:  .low_power_sleep
			state: .supported
		}
	}
	caps << board.Capability{
		kind:  .rtc
		state: .supported
	}
	caps << board.Capability{
		kind:  .gpio
		state: .supported
	}
	return board.new_board(board.BoardConfig{
		id:           'drift-ep-board'
		revision:     'r1'
		arch:         'armv7e-m'
		profile:      &prof
		capabilities: caps
	})
}

fn run_embedded_power_case(mut ctx drift_v.DriftContext, case_id string) ! {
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
		'ep_unset_initial_mode' {
			mut brd := make_drift_board(true)!
			defer {
				brd.destroy()
			}
			mut stub := DriftEpStub{}
			if mut dp := embedded_power.new_device_power(embedded_power.DevicePowerConfig{
				board_ref:       &brd
				initial_mode:    .unset
				sleep_fn:        drift_ep_sleep
				user_data:       voidptr(&stub)
				clock_domain_id: 1
			}) {
				dp.destroy()
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'ep_sleep_wake_supported' {
			mut brd := make_drift_board(true)!
			defer {
				brd.destroy()
			}
			mut rules := []embedded_power.SleepTransitionRule{cap: 1}
			unsafe { rules.flags.set(.noslices) }
			defer {
				unsafe { rules.free() }
			}
			rules << embedded_power.SleepTransitionRule{
				from:                .active
				to:                  .deep_sleep
				required_capability: .rtc
				wake_sources_mask:   embedded_power.wake_source_bit(.rtc_alarm)
				typical_power_uw:    500
			}
			mut stub := DriftEpStub{
				next_wake: embedded_power.WakeEvent{
					source:              .rtc_alarm
					sleep_mode:          .deep_sleep
					slept_ns:            500_000_000
					observed_mono_ns:    2_000_000_000
					clock_domain_id:     1
					measured_energy_uj:  120
					has_measured_energy: true
				}
			}
			mut dp := embedded_power.new_device_power(embedded_power.DevicePowerConfig{
				board_ref:       &brd
				initial_mode:    .active
				transitions:     rules
				sleep_fn:        drift_ep_sleep
				user_data:       voidptr(&stub)
				clock_domain_id: 1
			})!
			defer {
				dp.destroy()
			}
			ev := dp.enter_sleep(.deep_sleep, embedded_power.wake_source_bit(.rtc_alarm))!
			status = ev.source.str()
			int_out = i64(ev.measured_energy_uj)
			bool_out = dp.last_wake() != none && dp.current_mode() == .active
		}
		'ep_missing_board_capability_atomic' {
			mut brd := make_drift_board(false)!
			defer {
				brd.destroy()
			}
			mut rules := []embedded_power.SleepTransitionRule{cap: 1}
			unsafe { rules.flags.set(.noslices) }
			defer {
				unsafe { rules.free() }
			}
			rules << embedded_power.SleepTransitionRule{
				from:                .active
				to:                  .deep_sleep
				required_capability: .rtc
				wake_sources_mask:   embedded_power.wake_source_bit(.rtc_alarm)
				typical_power_uw:    500
			}
			mut stub := DriftEpStub{}
			mut dp := embedded_power.new_device_power(embedded_power.DevicePowerConfig{
				board_ref:       &brd
				initial_mode:    .active
				transitions:     rules
				sleep_fn:        drift_ep_sleep
				user_data:       voidptr(&stub)
				clock_domain_id: 1
			})!
			defer {
				dp.destroy()
			}
			if _ := dp.enter_sleep(.deep_sleep, embedded_power.wake_source_bit(.rtc_alarm)) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			bool_out = stub.sleep_calls == 0 && dp.last_wake() == none
				&& dp.current_mode() == .active
		}
		'ep_illegal_transition_atomic' {
			mut brd := make_drift_board(true)!
			defer {
				brd.destroy()
			}
			mut rules := []embedded_power.SleepTransitionRule{cap: 1}
			unsafe { rules.flags.set(.noslices) }
			defer {
				unsafe { rules.free() }
			}
			rules << embedded_power.SleepTransitionRule{
				from:                .active
				to:                  .deep_sleep
				required_capability: .rtc
				wake_sources_mask:   embedded_power.wake_source_bit(.rtc_alarm)
				typical_power_uw:    500
			}
			mut stub := DriftEpStub{}
			mut dp := embedded_power.new_device_power(embedded_power.DevicePowerConfig{
				board_ref:       &brd
				initial_mode:    .active
				transitions:     rules
				sleep_fn:        drift_ep_sleep
				user_data:       voidptr(&stub)
				clock_domain_id: 1
			})!
			defer {
				dp.destroy()
			}
			if _ := dp.enter_sleep(.hibernate, embedded_power.wake_source_bit(.rtc_alarm)) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			bool_out = stub.sleep_calls == 0 && dp.last_wake() == none
				&& dp.current_mode() == .active
		}
		'ep_disallowed_wake_atomic' {
			mut brd := make_drift_board(true)!
			defer {
				brd.destroy()
			}
			mut rules := []embedded_power.SleepTransitionRule{cap: 1}
			unsafe { rules.flags.set(.noslices) }
			defer {
				unsafe { rules.free() }
			}
			rules << embedded_power.SleepTransitionRule{
				from:                .active
				to:                  .deep_sleep
				required_capability: .rtc
				wake_sources_mask:   embedded_power.wake_source_bit(.rtc_alarm)
				typical_power_uw:    500
			}
			mut stub := DriftEpStub{}
			mut dp := embedded_power.new_device_power(embedded_power.DevicePowerConfig{
				board_ref:       &brd
				initial_mode:    .active
				transitions:     rules
				sleep_fn:        drift_ep_sleep
				user_data:       voidptr(&stub)
				clock_domain_id: 1
			})!
			defer {
				dp.destroy()
			}
			if _ := dp.enter_sleep(.deep_sleep, embedded_power.wake_source_bit(.ble_radio)) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			bool_out = stub.sleep_calls == 0 && dp.last_wake() == none
				&& dp.current_mode() == .active
		}
		'ep_wake_clock_mismatch' {
			mut brd := make_drift_board(true)!
			defer {
				brd.destroy()
			}
			mut rules := []embedded_power.SleepTransitionRule{cap: 1}
			unsafe { rules.flags.set(.noslices) }
			defer {
				unsafe { rules.free() }
			}
			rules << embedded_power.SleepTransitionRule{
				from:                .active
				to:                  .deep_sleep
				required_capability: .rtc
				wake_sources_mask:   embedded_power.wake_source_bit(.rtc_alarm)
				typical_power_uw:    500
			}
			mut stub := DriftEpStub{
				next_wake: embedded_power.WakeEvent{
					source:          .rtc_alarm
					sleep_mode:      .deep_sleep
					clock_domain_id: 99
				}
			}
			mut dp := embedded_power.new_device_power(embedded_power.DevicePowerConfig{
				board_ref:       &brd
				initial_mode:    .active
				transitions:     rules
				sleep_fn:        drift_ep_sleep
				user_data:       voidptr(&stub)
				clock_domain_id: 1
			})!
			defer {
				dp.destroy()
			}
			if _ := dp.enter_sleep(.deep_sleep, embedded_power.wake_source_bit(.rtc_alarm)) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			bool_out = dp.last_wake() == none && dp.current_mode() == .active
		}
		'ep_cost_provenance_separation' {
			mut brd := make_drift_board(true)!
			defer {
				brd.destroy()
			}
			mut rules := []embedded_power.SleepTransitionRule{cap: 1}
			unsafe { rules.flags.set(.noslices) }
			defer {
				unsafe { rules.free() }
			}
			rules << embedded_power.SleepTransitionRule{
				from:                .active
				to:                  .deep_sleep
				required_capability: .rtc
				wake_sources_mask:   embedded_power.wake_source_bit(.rtc_alarm)
				typical_power_uw:    500
			}
			mut stub := DriftEpStub{}
			mut dp := embedded_power.new_device_power(embedded_power.DevicePowerConfig{
				board_ref:       &brd
				initial_mode:    .active
				transitions:     rules
				sleep_fn:        drift_ep_sleep
				user_data:       voidptr(&stub)
				clock_domain_id: 1
			})!
			defer {
				dp.destroy()
			}
			est := dp.estimate_sleep_energy(.active, .deep_sleep, 500_000_000)!
			measured := embedded_power.wake_energy_cost(embedded_power.WakeEvent{
				measured_energy_uj:  120
				has_measured_energy: true
			})
			unavail := embedded_power.wake_energy_cost(embedded_power.WakeEvent{
				measured_energy_uj:  120
				has_measured_energy: false
			})
			est_amt := est.amount() or { return error('missing estimated amount') }
			int_out = i64(est_amt)
			bool_out = est.kind() == resources.CostKind.estimated
				&& measured.kind() == resources.CostKind.measured
			bool_sec = unavail.kind() == resources.CostKind.unavailable
				&& unavail.amount() == none
		}
		'ep_battery_calibrated' {
			mut brd := make_drift_board(true)!
			defer {
				brd.destroy()
			}
			mut stub := DriftEpStub{
				next_battery: embedded_power.BatteryState{
					has_soc:                 true
					soc_percent:             82.5
					soc_uncertainty_percent: 1.0
					voltage_mv:              3850
					current_ma:              -250
					temp_celsius:            28.0
					has_temp:                true
					health:                  .unknown
					quality:                 .direct_calibrated
					observed_mono_ns:        1_000_000_000
					clock_domain_id:         4
				}
			}
			mut dp := embedded_power.new_device_power(embedded_power.DevicePowerConfig{
				board_ref:         &brd
				initial_mode:      .active
				battery_available: true
				battery_fn:        drift_ep_battery
				user_data:         voidptr(&stub)
				clock_domain_id:   4
			})!
			defer {
				dp.destroy()
			}
			st := dp.battery()!
			sensor := embedded_power.battery_thermal_sensor(st, 1, 65.0)!
			float_out = st.soc_percent
			float_sec = sensor.temp_celsius
			bool_out = st.is_known_soc() && sensor.clock_domain_id == st.clock_domain_id
		}
		'ep_battery_unavailable' {
			mut brd := make_drift_board(true)!
			defer {
				brd.destroy()
			}
			mut stub := DriftEpStub{}
			mut dp := embedded_power.new_device_power(embedded_power.DevicePowerConfig{
				board_ref:         &brd
				initial_mode:      .active
				battery_available: false
				user_data:         voidptr(&stub)
				clock_domain_id:   1
			})!
			defer {
				dp.destroy()
			}
			if _ := dp.battery() {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'ep_battery_invalid_soc' {
			bad_soc := ctx.when_any(case_id, 'float_input')!.f64()
			mut brd := make_drift_board(true)!
			defer {
				brd.destroy()
			}
			mut stub := DriftEpStub{
				next_battery: embedded_power.BatteryState{
					has_soc:          true
					soc_percent:      bad_soc
					voltage_mv:       3700
					health:           .good
					quality:          .direct_calibrated
					observed_mono_ns: 1_000_000_000
					clock_domain_id:  1
				}
			}
			mut dp := embedded_power.new_device_power(embedded_power.DevicePowerConfig{
				board_ref:         &brd
				initial_mode:      .active
				battery_available: true
				battery_fn:        drift_ep_battery
				user_data:         voidptr(&stub)
				clock_domain_id:   1
			})!
			defer {
				dp.destroy()
			}
			if _ := dp.battery() {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'ep_closed_device' {
			mut brd := make_drift_board(true)!
			defer {
				brd.destroy()
			}
			mut stub := DriftEpStub{}
			mut dp := embedded_power.new_device_power(embedded_power.DevicePowerConfig{
				board_ref:       &brd
				initial_mode:    .active
				sleep_fn:        drift_ep_sleep
				user_data:       voidptr(&stub)
				clock_domain_id: 1
			})!
			defer {
				dp.destroy()
			}
			dp.close()
			if _ := dp.enter_sleep(.deep_sleep, embedded_power.wake_source_bit(.rtc_alarm)) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'ep_power_state_mapping' {
			bool_out = embedded_power.SleepMode.light_sleep.to_embedded_power_state() == embedded.PowerState.low_power
				&& embedded_power.SleepMode.deep_sleep.to_embedded_power_state() == embedded.PowerState.sleep
				&& embedded_power.SleepMode.hibernate.to_embedded_power_state() == embedded.PowerState.sleep
				&& embedded_power.SleepMode.off.to_embedded_power_state() == embedded.PowerState.off
			bool_sec = embedded_power.SleepMode.unset.to_embedded_power_state() == embedded.PowerState.unset
				&& embedded_power.SleepMode.unknown.to_embedded_power_state() == embedded.PowerState.unknown
				&& embedded_power.SleepMode.active.to_embedded_power_state() == embedded.PowerState.active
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

fn test_energy_embedded_power_contract() ! {
	cases := [
		'embedded-power-unset-initial-mode-fails-closed',
		'embedded-power-supported-sleep-and-wake-attribution',
		'embedded-power-missing-low-power-sleep-capability-rejected',
		'embedded-power-illegal-transition-rejected-atomic',
		'embedded-power-disallowed-wake-source-rejected-atomic',
		'embedded-power-wake-event-clock-domain-mismatch-rejected',
		'embedded-power-measured-vs-estimated-vs-unavailable-cost',
		'embedded-power-battery-calibrated-and-thermal-bridge',
		'embedded-power-battery-unavailable-never-zero',
		'embedded-power-battery-out-of-range-soc-rejected',
		'embedded-power-closed-device-returns-err-closed',
		'embedded-power-sleep-mode-maps-to-embedded-power-state',
	]
	outcome := drift_v.run_drift_case(drift_v.RunOptions{
		contract: 'energy-embedded-power'
		test:     'tools.drift.tests.energy_embedded_power_drift_test#test_energy_embedded_power_contract'
		cases:    cases
	}, fn (mut ctx drift_v.DriftContext) ! {
		for cid in ctx.cases {
			run_embedded_power_case(mut ctx, cid)!
		}
	})!
	assert outcome == 'passed'
}
