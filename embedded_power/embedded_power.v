// Module embedded_power implements V6 surface embedded.power: target-capability-gated
// embedded sleep-mode transitions over embedded.board.Board (always enforcing
// .low_power_sleep for sleep targets plus rule-specific capabilities), observable
// WakeSource attribution with clock-domain verification, calibrated BatteryState
// with explicit has_soc provenance and energy.power.ThermalSensor bridge, and
// strict separation of measured vs estimated vs unavailable energy via base.resources.Cost.
// Named energy.embedded_power to avoid shadowing radoxv/embedded.
module embedded_power

import base.errors
import base.resources
import embedded
import embedded.board
import energy
import energy.power
import kernels.units
import math

// max_transition_rules bounds the transition table cloned by DevicePower.
pub const max_transition_rules = 64

// all_wake_source_bits is the exact bitmask of all defined concrete WakeSources.
pub const all_wake_source_bits = u32((u32(1) << 8) - 1)

// Local stable error codes for module energy.embedded_power (170700..170799).
pub const err_invalid_config = 170701
pub const err_uninitialized = 170702
pub const err_invalid_input = 170703
pub const err_unsupported_capability = 170704
pub const err_invalid_transition = 170705
pub const err_unsupported_wake_source = 170706
pub const err_battery_unavailable = 170707
pub const err_invalid_battery_state = 170708
pub const err_provider_failed = 170709
pub const err_clock_domain_mismatch = 170710
pub const err_closed = 170711
pub const err_overflow = 170712
pub const err_not_implemented = 170799

// SleepMode enumerates embedded low-power sleep states. Zero value .unset fails closed;
// .unknown is strictly distinct from .active.
pub enum SleepMode {
	unset
	unknown
	active
	light_sleep
	deep_sleep
	hibernate
	off
}

// to_embedded_power_state maps SleepMode to canonical radoxv/embedded.PowerState.
pub fn (m SleepMode) to_embedded_power_state() embedded.PowerState {
	return match m {
		.unset { .unset }
		.unknown { .unknown }
		.active { .active }
		.light_sleep { .low_power }
		.deep_sleep, .hibernate { .sleep }
		.off { .off }
	}
}

// WakeSource identifies the observable hardware cause that woke a sleeping device.
// Zero value .unset fails closed; .unknown is explicit when hardware cannot attribute wake cause.
pub enum WakeSource {
	unset
	unknown
	rtc_alarm
	gpio_irq
	timer
	uart_rx
	ble_radio
	watchdog
	brownout_reset
	power_on
}

// wake_source_bit returns the unique bitmask bit for a concrete WakeSource (0 for .unset/.unknown).
pub fn wake_source_bit(w WakeSource) u32 {
	return match w {
		.rtc_alarm { u32(1) << 0 }
		.gpio_irq { u32(1) << 1 }
		.timer { u32(1) << 2 }
		.uart_rx { u32(1) << 3 }
		.ble_radio { u32(1) << 4 }
		.watchdog { u32(1) << 5 }
		.brownout_reset { u32(1) << 6 }
		.power_on { u32(1) << 7 }
		.unset, .unknown { u32(0) }
	}
}

// BatteryHealth classifies observed battery health. Zero value .unset fails closed.
pub enum BatteryHealth {
	unset
	unknown
	good
	degraded
	critical
	fault
	absent
}

// BatteryState captures calibrated battery telemetry with explicit has_soc (so
// unknown health never contradicts known SoC, and missing SoC is never conflated with 0%).
// Signed current_ma: negative = discharging, positive = charging.
pub struct BatteryState {
pub:
	has_soc                 bool
	soc_percent             f64
	soc_uncertainty_percent f64
	voltage_mv              u32
	current_ma              i32
	temp_celsius            f64
	has_temp                bool
	remaining_wh            f64
	has_remaining_wh        bool
	health                  BatteryHealth
	quality                 energy.MeasurementQuality
	observed_mono_ns        u64
	clock_domain_id         u64
}

// validate checks BatteryState invariants fail-closed, rejecting unavailable/absent or out-of-range fields.
pub fn (b BatteryState) validate() ! {
	if b.health == .unset || b.quality == .unset || b.clock_domain_id == 0 {
		return errors.new_literal(err_invalid_battery_state, .invalid_input, 'battery health, quality, and clock_domain_id must be set')
	}
	if b.health == .absent || b.quality == .unavailable {
		return errors.new_literal(err_battery_unavailable, .unavailable, 'battery telemetry unavailable or absent')
	}
	if b.has_soc {
		if !math.is_finite(b.soc_percent) || !math.is_finite(b.soc_uncertainty_percent) {
			return errors.new_literal(err_invalid_battery_state, .invalid_input, 'battery SoC values must be finite')
		}
		if b.soc_percent < 0.0 || b.soc_percent > 100.0 || b.soc_uncertainty_percent < 0.0
			|| b.soc_uncertainty_percent > 100.0 {
			return errors.new_literal(err_invalid_battery_state, .invalid_input, 'battery SoC or uncertainty out of [0, 100]')
		}
	}
	if b.voltage_mv == 0 {
		return errors.new_literal(err_invalid_battery_state, .invalid_input, 'calibrated battery voltage_mv must be > 0')
	}
	if b.has_temp && (!math.is_finite(b.temp_celsius) || b.temp_celsius < -60.0
		|| b.temp_celsius > 150.0) {
		return errors.new_literal(err_invalid_battery_state, .invalid_input, 'battery temperature out of bounds')
	}
	if b.has_remaining_wh && (!math.is_finite(b.remaining_wh) || b.remaining_wh < 0.0) {
		return errors.new_literal(err_invalid_battery_state, .invalid_input, 'battery remaining_wh must be finite and >= 0')
	}
}

// is_known_soc reports whether b passes validation and carries an explicit known SoC reading.
pub fn (b BatteryState) is_known_soc() bool {
	if !b.has_soc {
		return false
	}
	b.validate() or {
		errors.destroy_error(err)
		return false
	}
	return true
}

// power_watts_signed returns instantaneous signed battery power in watts (V * I; negative = discharging).
pub fn (b BatteryState) power_watts_signed() !f64 {
	b.validate()!
	return (f64(b.voltage_mv) * 1e-3) * (f64(b.current_ma) * 1e-3)
}

// temperature_quantity returns battery temperature as a kernels.units.Quantity in Celsius.
pub fn (b BatteryState) temperature_quantity() !units.Quantity {
	b.validate()!
	if !b.has_temp {
		return errors.new_literal(err_battery_unavailable, .unavailable, 'battery temperature sensor unavailable')
	}
	return units.new_quantity(b.temp_celsius, units.unit_celsius())
}

// battery_thermal_sensor bridges a calibrated BatteryState with temperature into
// energy.power.ThermalSensor for unified thermal inspection across host and embedded targets.
pub fn battery_thermal_sensor(b BatteryState, sensor_id u32, critical_celsius f64) !power.ThermalSensor {
	b.validate()!
	if !b.has_temp {
		return errors.new_literal(err_battery_unavailable, .unavailable, 'battery temperature sensor unavailable')
	}
	sensor := power.ThermalSensor{
		sensor_id:            sensor_id
		temp_celsius:         b.temp_celsius
		critical_celsius:     critical_celsius
		calibration_offset_c: 0.0
		observed_mono_ns:     b.observed_mono_ns
		clock_domain_id:      b.clock_domain_id
		quality:              b.quality
	}
	sensor.validate()!
	return sensor
}

// SleepTransitionRule declares one unique legal (from -> to) SleepMode transition,
// an additional required embedded.board.CapabilityKind (sleep targets always also
// require board.CapabilityKind.low_power_sleep), allowed WakeSource bitmask, latencies,
// and typical sleep power draw in microwatts.
pub struct SleepTransitionRule {
pub:
	from                SleepMode
	to                  SleepMode
	required_capability board.CapabilityKind
	wake_sources_mask   u32
	entry_latency_us    u32
	exit_latency_us     u32
	typical_power_uw    u32
}

// validate checks SleepTransitionRule fields and defined wake_sources_mask bits fail-closed.
pub fn (r SleepTransitionRule) validate() ! {
	if r.from == .unset || r.from == .unknown || r.to == .unset || r.to == .unknown || r.from == r.to {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid sleep transition from/to modes')
	}
	if r.required_capability == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'sleep transition required_capability must be set')
	}
	if (r.wake_sources_mask & ~all_wake_source_bits) != 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'wake_sources_mask contains undefined bits')
	}
	if r.to in [.light_sleep, .deep_sleep, .hibernate] && r.wake_sources_mask == 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'sleep state transition requires non-zero wake_sources_mask')
	}
}

// WakeEvent records the observed wake outcome returned by a board sleep provider,
// including clock_domain_id for clock-domain verification.
pub struct WakeEvent {
pub:
	source              WakeSource
	sleep_mode          SleepMode
	slept_ns            u64
	observed_mono_ns    u64
	clock_domain_id     u64
	measured_energy_uj  u64
	has_measured_energy bool
}

// SleepEnterFn enters target SleepMode with enabled_wake_mask and returns the observed WakeEvent
// (zero-boxing; user_data is the last parameter).
pub type SleepEnterFn = fn (SleepMode, u32, voidptr) !WakeEvent

// BatteryReadFn reads calibrated BatteryState from a board fuel-gauge provider (zero-boxing).
pub type BatteryReadFn = fn (voidptr) !BatteryState

// DevicePowerConfig configures a board-capability-gated DevicePower adapter.
// board_ref is borrowed and cloned; caller retains ownership.
pub struct DevicePowerConfig {
pub:
	board_ref             &board.Board = unsafe { nil }
	initial_mode          SleepMode
	transitions           []SleepTransitionRule
	battery_available     bool
	sleep_fn              SleepEnterFn  = unsafe { nil }
	battery_fn            BatteryReadFn = unsafe { nil }
	user_data             voidptr
	clock_domain_id       u64
	is_simulated_provider bool
}

// validate checks DevicePowerConfig board reference, initial_mode, unique (from, to)
// transition rules, defined wake masks, and provider hooks fail-closed.
pub fn (c DevicePowerConfig) validate() ! {
	if c.board_ref == unsafe { nil } || !c.board_ref.is_valid() {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid board_ref')
	}
	if c.initial_mode == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'initial_mode must be set')
	}
	if c.clock_domain_id == 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'clock_domain_id must be > 0')
	}
	if c.transitions.len > max_transition_rules {
		return errors.new_literal(err_invalid_config, .invalid_input, 'too many transition rules')
	}
	for i := 0; i < c.transitions.len; i++ {
		c.transitions[i].validate()!
		for j := 0; j < i; j++ {
			if c.transitions[i].from == c.transitions[j].from
				&& c.transitions[i].to == c.transitions[j].to {
				return errors.new_literal(err_invalid_config, .invalid_input, 'duplicate sleep transition rule for (from, to)')
			}
		}
	}
	if c.transitions.len > 0 && c.sleep_fn == unsafe { nil } {
		return errors.new_literal(err_invalid_config, .invalid_input, 'sleep_fn required when transitions are configured')
	}
	if c.battery_available && c.battery_fn == unsafe { nil } {
		return errors.new_literal(err_invalid_config, .invalid_input, 'battery_fn required when battery_available is true')
	}
}

// DevicePower coordinates target-capability-gated sleep/wake transitions and
// calibrated battery telemetry. Single owner; call destroy() idempotently under -gc none.
pub struct DevicePower {
	sleep_fn              SleepEnterFn  = unsafe { nil }
	battery_fn            BatteryReadFn = unsafe { nil }
	user_data             voidptr
	battery_available     bool
	clock_domain_id       u64
	is_simulated_provider bool
mut:
	brd         board.Board
	transitions []SleepTransitionRule
	mode        SleepMode
	last_ev     WakeEvent
	has_last_ev bool
	closed      bool
	valid       bool
}

fn (dp &DevicePower) find_rule(from SleepMode, to SleepMode) ?SleepTransitionRule {
	for i := 0; i < dp.transitions.len; i++ {
		if dp.transitions[i].from == from && dp.transitions[i].to == to {
			return dp.transitions[i]
		}
	}
	return none
}

fn (dp &DevicePower) check_rule_capabilities(rule SleepTransitionRule) ! {
	if rule.to in [.light_sleep, .deep_sleep, .hibernate] {
		dp.brd.require_capability(.low_power_sleep) or {
			errors.destroy_error(err)
			return errors.new_literal(err_unsupported_capability, .unsupported, 'board missing low_power_sleep capability')
		}
	}
	dp.brd.require_capability(rule.required_capability) or {
		errors.destroy_error(err)
		return errors.new_literal(err_unsupported_capability, .unsupported, 'board missing required rule capability')
	}
}

// new_device_power validates cfg, clones the target Board and transitions, and returns DevicePower.
pub fn new_device_power(cfg DevicePowerConfig) !DevicePower {
	cfg.validate()!
	mut brd := cfg.board_ref.clone()!
	mut ok := false
	defer {
		if !ok {
			brd.destroy()
		}
	}
	mut rules := []SleepTransitionRule{len: cfg.transitions.len, cap: cfg.transitions.len}
	unsafe { rules.flags.set(.noslices) }
	for i := 0; i < cfg.transitions.len; i++ {
		rules[i] = cfg.transitions[i]
	}
	ok = true
	return DevicePower{
		sleep_fn:              cfg.sleep_fn
		battery_fn:            cfg.battery_fn
		user_data:             cfg.user_data
		battery_available:     cfg.battery_available
		clock_domain_id:       cfg.clock_domain_id
		is_simulated_provider: cfg.is_simulated_provider
		brd:                   brd
		transitions:           rules
		mode:                  cfg.initial_mode
		valid:                 true
	}
}

// is_valid reports whether dp is a live initialized DevicePower.
pub fn (dp &DevicePower) is_valid() bool {
	return dp.valid && !dp.closed
}

// is_simulated reports whether dp is backed by a simulated power provider.
pub fn (dp &DevicePower) is_simulated() bool {
	return dp.is_simulated_provider
}

// current_mode returns the current observed SleepMode.
pub fn (dp &DevicePower) current_mode() SleepMode {
	return dp.mode
}

// last_wake returns the most recent validated WakeEvent if at least one wake has occurred.
pub fn (dp &DevicePower) last_wake() ?WakeEvent {
	if !dp.valid || !dp.has_last_ev {
		return none
	}
	return dp.last_ev
}

// can_transition reports whether (from -> to) is declared and its required Board capabilities
// (.low_power_sleep for sleep targets plus rule.required_capability) are supported.
pub fn (dp &DevicePower) can_transition(from SleepMode, to SleepMode) bool {
	if !dp.is_valid() {
		return false
	}
	rule := dp.find_rule(from, to) or { return false }
	dp.check_rule_capabilities(rule) or {
		errors.destroy_error(err)
		return false
	}
	return true
}

// enter_sleep verifies transition legality, Board capability support (.low_power_sleep plus
// rule.required_capability), and wake-source mask before invoking sleep_fn, then validates
// the returned WakeEvent's source, sleep_mode, and clock_domain_id before committing last_wake.
pub fn (mut dp DevicePower) enter_sleep(target SleepMode, enabled_wake_mask u32) !WakeEvent {
	if !dp.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized device power')
	}
	if dp.closed {
		return errors.new_literal(err_closed, .closed, 'device power is closed')
	}
	if target == .unset || target == .unknown {
		return errors.new_literal(err_invalid_input, .invalid_input, 'target sleep mode must be concrete')
	}
	rule := dp.find_rule(dp.mode, target) or {
		return errors.new_literal(err_invalid_transition, .conflict, 'illegal sleep transition')
	}
	dp.check_rule_capabilities(rule)!
	if (enabled_wake_mask & ~all_wake_source_bits) != 0 {
		return errors.new_literal(err_unsupported_wake_source, .invalid_input, 'enabled_wake_mask contains undefined bits')
	}
	if target in [.light_sleep, .deep_sleep, .hibernate] {
		if enabled_wake_mask == 0 || (enabled_wake_mask & ~rule.wake_sources_mask) != 0 {
			return errors.new_literal(err_unsupported_wake_source, .invalid_input, 'disallowed or empty wake source mask for sleep target')
		}
	} else if (enabled_wake_mask & ~rule.wake_sources_mask) != 0 {
		return errors.new_literal(err_unsupported_wake_source, .invalid_input, 'disallowed wake source mask')
	}
	if dp.sleep_fn == unsafe { nil } {
		return errors.new_literal(err_provider_failed, .unavailable, 'sleep provider callback is nil')
	}
	ev := dp.sleep_fn(target, enabled_wake_mask, dp.user_data) or {
		errors.destroy_error(err)
		return errors.new_literal(err_provider_failed, .unavailable, 'sleep provider failed')
	}
	if ev.source == .unset {
		return errors.new_literal(err_provider_failed, .unavailable, 'sleep provider returned unset wake source')
	}
	if ev.sleep_mode != target {
		return errors.new_literal(err_provider_failed, .unavailable, 'sleep provider returned mismatched sleep mode')
	}
	if ev.clock_domain_id != dp.clock_domain_id {
		return errors.new_literal(err_clock_domain_mismatch, .invalid_input, 'wake event clock_domain_id mismatch')
	}
	if target in [.light_sleep, .deep_sleep, .hibernate] {
		if ev.source != .unknown && (wake_source_bit(ev.source) & enabled_wake_mask) == 0
			&& ev.source !in [.brownout_reset, .watchdog] {
			return errors.new_literal(err_provider_failed, .unavailable, 'sleep provider returned unenabled wake source')
		}
	} else if ev.source != .unknown && (wake_source_bit(ev.source) & enabled_wake_mask) == 0
		&& ev.source !in [.brownout_reset, .power_on, .watchdog] {
		return errors.new_literal(err_provider_failed, .unavailable, 'sleep provider returned unenabled wake source')
	}
	dp.last_ev = ev
	dp.has_last_ev = true
	dp.mode = if target in [.light_sleep, .deep_sleep, .hibernate] {
		SleepMode.active
	} else if target == .off {
		if ev.source == .power_on {
			SleepMode.active
		} else if ev.source == .unknown && ev.slept_ns == 0 {
			SleepMode.off
		} else {
			SleepMode.active
		}
	} else {
		target
	}
	return ev
}

// battery queries the board fuel-gauge provider and validates calibrated BatteryState
// and clock_domain_id fail-closed.
pub fn (dp &DevicePower) battery() !BatteryState {
	if !dp.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized device power')
	}
	if dp.closed {
		return errors.new_literal(err_closed, .closed, 'device power is closed')
	}
	if !dp.battery_available || dp.battery_fn == unsafe { nil } {
		return errors.new_literal(err_battery_unavailable, .unavailable, 'battery telemetry unavailable')
	}
	st := dp.battery_fn(dp.user_data) or {
		errors.destroy_error(err)
		return errors.new_literal(err_provider_failed, .unavailable, 'battery provider failed')
	}
	st.validate()!
	if st.clock_domain_id != dp.clock_domain_id {
		return errors.new_literal(err_clock_domain_mismatch, .invalid_input, 'battery state clock_domain_id mismatch')
	}
	return st
}

// estimate_sleep_energy estimates microjoules for transition (from -> to) over duration_ns
// using exact overflow-checked quotient/remainder ceiling arithmetic: ceil(typical_power_uw * duration_ns / 1e9).
// Returns resources.CostKind.unavailable when typical_power_uw == 0 && duration_ns > 0,
// and resources.CostKind.estimated otherwise.
pub fn (dp &DevicePower) estimate_sleep_energy(from SleepMode, to SleepMode, duration_ns u64) !resources.Cost {
	if !dp.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized device power')
	}
	if dp.closed {
		return errors.new_literal(err_closed, .closed, 'device power is closed')
	}
	rule := dp.find_rule(from, to) or {
		return errors.new_literal(err_invalid_transition, .conflict, 'illegal sleep transition')
	}
	dp.check_rule_capabilities(rule)!
	if rule.typical_power_uw == 0 && duration_ns > 0 {
		return resources.unavailable_cost()
	}
	p := u64(rule.typical_power_uw)
	sec := duration_ns / u64(1_000_000_000)
	rem_ns := duration_ns % u64(1_000_000_000)
	if p > 0 && sec > (~u64(0)) / p {
		return errors.new_literal(err_overflow, .limit_exceeded, 'sleep energy estimate overflows u64')
	}
	whole_uj := p * sec
	frac_num := p * rem_ns
	frac_uj := if frac_num == 0 {
		u64(0)
	} else {
		(frac_num - u64(1)) / u64(1_000_000_000) + u64(1)
	}
	if frac_uj > (~u64(0)) - whole_uj {
		return errors.new_literal(err_overflow, .limit_exceeded, 'sleep energy estimate overflows u64')
	}
	return resources.estimated_cost(whole_uj + frac_uj)
}

// close disables future operations idempotently.
pub fn (mut dp DevicePower) close() {
	if !dp.valid {
		return
	}
	dp.closed = true
}

// destroy releases cloned Board and transition rule storage idempotently under -gc none.
pub fn (mut dp DevicePower) destroy() {
	if !dp.valid {
		return
	}
	dp.valid = false
	dp.closed = true
	dp.brd.destroy()
	unsafe { dp.transitions.free() }
	dp.transitions = []SleepTransitionRule{}
}

// wake_cost maps WakeEvent's energy to resources.CostKind.unavailable when
// !dp.is_valid() (uninitialized, closed, or destroyed) or !ev.has_measured_energy,
// resources.CostKind.estimated when dp is simulated, and resources.CostKind.measured
// when dp is hardware-backed.
pub fn (dp &DevicePower) wake_cost(ev WakeEvent) resources.Cost {
	if !dp.is_valid() || !ev.has_measured_energy {
		return resources.unavailable_cost()
	}
	if dp.is_simulated_provider {
		return resources.estimated_cost(ev.measured_energy_uj)
	}
	return resources.measured_cost(ev.measured_energy_uj)
}

// wake_energy_cost maps WakeEvent's measured energy to resources.CostKind.measured
// when has_measured_energy is true, or resources.CostKind.unavailable otherwise.
pub fn wake_energy_cost(ev WakeEvent) resources.Cost {
	if ev.has_measured_energy {
		return resources.measured_cost(ev.measured_energy_uj)
	}
	return resources.unavailable_cost()
}
