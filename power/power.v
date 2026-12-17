// Module power implements V6 surface energy.power: explicit read-only observation,
// trusted-authority capability-gated PowerCap and DVFS FrequencyPolicy actuation
// via security.capabilities, strict controller hardware bounds & governor-mask
// enforcement, explicit restore of prior state, and unavailable-distinct ThermalSensor.
module power

import base.errors
import energy
import kernels.cpu
import kernels.units
import math
import security
import security.capabilities

// Local stable error codes for module energy.power (170400..170499).
pub const err_invalid_config = 170401
pub const err_uninitialized = 170402
pub const err_invalid_input = 170403
pub const err_read_only = 170404
pub const err_unauthorized = 170405
pub const err_out_of_hardware_bounds = 170406
pub const err_unsupported_governor = 170407
pub const err_no_restore_state = 170408
pub const err_sensor_unavailable = 170409
pub const err_provider_failed = 170410
pub const err_domain_mismatch = 170411
pub const err_closed = 170412
pub const err_not_implemented = 170499

// AccessMode controls whether a PowerController permits capability-gated writes.
// Zero value .unset fails closed; .read_only rejects all write operations.
pub enum AccessMode {
	unset
	read_only
	authorized_write
}

// DevicePowerState classifies observed device power status. Zero value .unset
// fails closed; .unknown is strictly distinct from .active.
pub enum DevicePowerState {
	unset
	unknown
	active
	idle
	throttled
	power_capped
	offline
}

// FrequencyGovernor enumerates OS/hardware DVFS profiles. Zero value .unset fails closed.
pub enum FrequencyGovernor {
	unset
	unknown
	powersave
	balanced
	performance
	schedutil
	fixed_cap
}

// all_governor_bits is the exact bitmask of all defined concrete FrequencyGovernors.
pub const all_governor_bits = u32((u32(1) << 5) - 1)

// governor_bit returns the unique bitmask bit for a concrete FrequencyGovernor
// (0 for .unset or .unknown).
pub fn governor_bit(g FrequencyGovernor) u32 {
	return match g {
		.powersave { u32(1) << 0 }
		.balanced { u32(1) << 1 }
		.performance { u32(1) << 2 }
		.schedutil { u32(1) << 3 }
		.fixed_cap { u32(1) << 4 }
		.unset, .unknown { u32(0) }
	}
}

// PowerCap declares a power ceiling (W) over an averaging window (us) bounded
// by hardware [min_watts, max_watts].
pub struct PowerCap {
pub:
	domain      energy.Domain
	limit_watts f64
	window_us   u64
	min_watts   f64
	max_watts   f64
	enforced    bool
}

// validate checks PowerCap domain, finite positive bounds, and min <= limit <= max.
pub fn (c PowerCap) validate() ! {
	if !c.domain.is_valid() {
		return errors.new_literal(err_invalid_input, .invalid_input, 'invalid power cap domain')
	}
	if !math.is_finite(c.limit_watts) || !math.is_finite(c.min_watts) || !math.is_finite(c.max_watts) {
		return errors.new_literal(err_invalid_input, .invalid_input, 'power cap watts must be finite')
	}
	if c.min_watts <= 0.0 || c.max_watts < c.min_watts || c.window_us == 0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'invalid power cap hardware bounds or window')
	}
	if c.limit_watts < c.min_watts || c.limit_watts > c.max_watts {
		return errors.new_literal(err_out_of_hardware_bounds, .invalid_input, 'power cap limit_watts outside hardware bounds')
	}
}

// ThermalSensor captures a calibrated thermal telemetry reading.
// Single source of availability: quality == .unavailable fails closed with
// err_sensor_unavailable (never 0 C); quality == .unset fails with err_invalid_input.
pub struct ThermalSensor {
pub:
	sensor_id            u32
	temp_celsius         f64
	critical_celsius     f64
	calibration_offset_c f64
	observed_mono_ns     u64
	clock_domain_id      u64
	quality              energy.MeasurementQuality
}

// validate verifies ThermalSensor identifiers, quality provenance, and physical temperature bounds.
pub fn (s ThermalSensor) validate() ! {
	if s.sensor_id == 0 || s.clock_domain_id == 0 || s.quality == .unset {
		return errors.new_literal(err_invalid_input, .invalid_input, 'thermal sensor_id, clock_domain_id, and quality must be set')
	}
	if s.quality == .unavailable {
		return errors.new_literal(err_sensor_unavailable, .unavailable, 'thermal sensor unavailable')
	}
	if !math.is_finite(s.temp_celsius) || !math.is_finite(s.critical_celsius)
		|| !math.is_finite(s.calibration_offset_c) {
		return errors.new_literal(err_invalid_input, .invalid_input, 'thermal sensor values must be finite')
	}
	cal := s.temp_celsius + s.calibration_offset_c
	if !math.is_finite(cal) || cal < -273.15 || cal > 300.0 || s.critical_celsius < -273.15
		|| s.critical_celsius > 300.0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'thermal sensor temperature out of physical range')
	}
}

// calibrated_celsius returns temp_celsius + calibration_offset_c, failing closed when unavailable.
pub fn (s ThermalSensor) calibrated_celsius() !f64 {
	s.validate()!
	return s.temp_celsius + s.calibration_offset_c
}

// temperature_quantity returns calibrated temperature as a kernels.units.Quantity in Celsius.
pub fn (s ThermalSensor) temperature_quantity() !units.Quantity {
	cal := s.calibrated_celsius()!
	return units.new_quantity(cal, units.unit_celsius())
}

// is_critical reports whether calibrated temperature meets or exceeds critical_celsius.
pub fn (s ThermalSensor) is_critical() !bool {
	cal := s.calibrated_celsius()!
	return cal >= s.critical_celsius
}

// FrequencyPolicy specifies a concrete DVFS governor and ordered frequency bounds in kHz.
pub struct FrequencyPolicy {
pub:
	governor FrequencyGovernor
	min_khz  u64
	max_khz  u64
}

// validate verifies FrequencyPolicy governor is concrete and kHz bounds are positive and ordered.
pub fn (f FrequencyPolicy) validate() ! {
	if f.governor == .unset || f.governor == .unknown {
		return errors.new_literal(err_invalid_input, .invalid_input, 'frequency governor must be a concrete policy')
	}
	if f.min_khz == 0 || f.max_khz < f.min_khz {
		return errors.new_literal(err_invalid_input, .invalid_input, 'invalid frequency policy kHz bounds')
	}
}

// DeviceStatus reports observed device power state, optional active cap, frequency,
// and thermal sensor state returned by a provider adapter.
pub struct DeviceStatus {
pub:
	state                 DevicePowerState
	current_cap           PowerCap
	has_cap               bool
	current_freq          FrequencyPolicy
	has_freq              bool
	thermal               ThermalSensor
	has_thermal           bool
	observed_mono_ns      u64
	is_simulated_provider bool
}

// PowerCapReceipt records the prior PowerCap snapshot and effective applied PowerCap.
pub struct PowerCapReceipt {
pub:
	previous_cap      PowerCap
	applied_cap       PowerCap
	restore_available bool
}

// StatusReadFn reads observed DeviceStatus from an OS/hardware adapter (zero-boxing; user_data last).
pub type StatusReadFn = fn (voidptr) !DeviceStatus

// ApplyCapFn applies a PowerCap to an OS/hardware adapter and returns the effective cap
// (zero-boxing; user_data is the last parameter).
pub type ApplyCapFn = fn (PowerCap, voidptr) !PowerCap

// ApplyFreqFn applies a FrequencyPolicy to an OS/hardware adapter and returns the effective policy
// (zero-boxing; user_data is the last parameter).
pub type ApplyFreqFn = fn (FrequencyPolicy, voidptr) !FrequencyPolicy

// ControllerConfig configures an explicit read-only or trusted-authority capability-gated
// PowerController. In .authorized_write mode, authority binds the exact CapabilityRegistry
// trusted for write and restore authorization.
pub struct ControllerConfig {
pub:
	domain                  energy.Domain
	access_mode             AccessMode
	required_scope          string
	authority               &capabilities.CapabilityRegistry = unsafe { nil }
	min_cap_watts           f64
	max_cap_watts           f64
	supported_governor_mask u32
	status_fn               StatusReadFn = unsafe { nil }
	apply_cap_fn            ApplyCapFn   = unsafe { nil }
	apply_freq_fn           ApplyFreqFn  = unsafe { nil }
	user_data               voidptr
	is_simulated_provider   bool
}

// validate checks every ControllerConfig invariant fail-closed, including canonical path
// validation via security.is_canonical_path and bound authority in .authorized_write mode.
pub fn (c ControllerConfig) validate() ! {
	if !c.domain.is_valid() {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid controller domain')
	}
	if c.access_mode == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'access_mode must be set')
	}
	if c.status_fn == unsafe { nil } {
		return errors.new_literal(err_invalid_config, .invalid_input, 'status_fn must not be nil')
	}
	if !math.is_finite(c.min_cap_watts) || !math.is_finite(c.max_cap_watts)
		|| c.min_cap_watts <= 0.0 || c.max_cap_watts < c.min_cap_watts {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid controller power cap bounds')
	}
	if (c.supported_governor_mask & ~all_governor_bits) != 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'supported_governor_mask contains undefined bits')
	}
	if c.access_mode == .authorized_write {
		if !security.is_canonical_path(c.required_scope) {
			return errors.new_literal(err_invalid_config, .invalid_input, 'authorized_write requires canonical path required_scope')
		}
		if c.authority == unsafe { nil } || !c.authority.is_valid() {
			return errors.new_literal(err_invalid_config, .invalid_input, 'authorized_write requires a valid trusted authority registry')
		}
		if c.apply_cap_fn == unsafe { nil } && c.apply_freq_fn == unsafe { nil } {
			return errors.new_literal(err_invalid_config, .invalid_input, 'authorized_write requires at least one write callback')
		}
	}
}

// PowerController mediates read-only observation and trusted-authority capability-gated
// power/DVFS writes with explicit prior-state restore snapshots.
// Single owner; call destroy() idempotently under -gc none.
pub struct PowerController {
	domain                  energy.Domain
	mode                    AccessMode
	authority_id            u64
	min_cap_watts           f64
	max_cap_watts           f64
	supported_governor_mask u32
	status_fn               StatusReadFn = unsafe { nil }
	apply_cap_fn            ApplyCapFn   = unsafe { nil }
	apply_freq_fn           ApplyFreqFn  = unsafe { nil }
	user_data               voidptr
	is_simulated_provider   bool
mut:
	required_scope   string
	restore_cap      PowerCap
	has_restore_cap  bool
	restore_freq     FrequencyPolicy
	has_restore_freq bool
	closed           bool
	valid            bool
}

// new_controller constructs a validated PowerController binding authority identity and cloning required_scope.
pub fn new_controller(cfg ControllerConfig) !PowerController {
	cfg.validate()!
	auth_id := if cfg.access_mode == .authorized_write {
		u64(voidptr(cfg.authority))
	} else {
		u64(0)
	}
	scope := if cfg.required_scope == '' { '' } else { cfg.required_scope.clone() }
	return PowerController{
		domain:                  cfg.domain
		mode:                    cfg.access_mode
		authority_id:            auth_id
		min_cap_watts:           cfg.min_cap_watts
		max_cap_watts:           cfg.max_cap_watts
		supported_governor_mask: cfg.supported_governor_mask
		status_fn:               cfg.status_fn
		apply_cap_fn:            cfg.apply_cap_fn
		apply_freq_fn:           cfg.apply_freq_fn
		user_data:               cfg.user_data
		is_simulated_provider:   cfg.is_simulated_provider
		required_scope:          scope
		valid:                   true
	}
}

// is_valid reports whether pc is a live initialized PowerController.
pub fn (pc &PowerController) is_valid() bool {
	return pc.valid && !pc.closed
}

// access_mode returns the configured AccessMode of pc.
pub fn (pc &PowerController) access_mode() AccessMode {
	return pc.mode
}

// has_cap_restore reports whether a prior PowerCap snapshot is stored for restore_power_cap.
pub fn (pc &PowerController) has_cap_restore() bool {
	return pc.valid && pc.has_restore_cap
}

// has_freq_restore reports whether a prior FrequencyPolicy snapshot is stored for restore_frequency_policy.
pub fn (pc &PowerController) has_freq_restore() bool {
	return pc.valid && pc.has_restore_freq
}

// status reads current observed DeviceStatus without mutating hardware state.
pub fn (pc &PowerController) status() !DeviceStatus {
	if !pc.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized power controller')
	}
	if pc.closed {
		return errors.new_literal(err_closed, .closed, 'power controller is closed')
	}
	st := pc.status_fn(pc.user_data) or {
		errors.destroy_error(err)
		return errors.new_literal(err_provider_failed, .unavailable, 'power status provider failed')
	}
	if st.state == .unset {
		return errors.new_literal(err_provider_failed, .unavailable, 'power status state must not be unset')
	}
	if st.has_cap {
		st.current_cap.validate() or {
			errors.destroy_error(err)
			return errors.new_literal(err_provider_failed, .unavailable, 'provider returned invalid current_cap')
		}
	}
	if st.has_freq {
		st.current_freq.validate() or {
			errors.destroy_error(err)
			return errors.new_literal(err_provider_failed, .unavailable, 'provider returned invalid current_freq')
		}
	}
	if st.has_thermal {
		if st.thermal.quality == .unset {
			return errors.new_literal(err_provider_failed, .unavailable, 'provider returned unset thermal quality')
		}
		if st.thermal.quality != .unavailable {
			st.thermal.validate() or {
				errors.destroy_error(err)
				return errors.new_literal(err_provider_failed, .unavailable, 'provider returned invalid thermal sensor')
			}
		}
	}
	if pc.is_simulated_provider && !st.is_simulated_provider {
		return DeviceStatus{
			...st
			is_simulated_provider: true
		}
	}
	return st
}

fn (pc &PowerController) check_write_auth(mut reg capabilities.CapabilityRegistry, tok capabilities.CapabilityToken) ! {
	if pc.mode != .authorized_write {
		return errors.new_literal(err_read_only, .unsupported, 'power controller is read-only')
	}
	if u64(voidptr(reg)) != pc.authority_id || !reg.is_valid() {
		return errors.new_literal(err_unauthorized, .conflict, 'power write authority registry mismatch')
	}
	reg.check(tok, capabilities.right_write, pc.required_scope) or {
		errors.destroy_error(err)
		return errors.new_literal(err_unauthorized, .conflict, 'power write capability denied')
	}
}

// apply_power_cap checks .authorized_write mode, bound authority identity, live
// capabilities.right_write, domain match, controller hardware bounds [min_cap_watts, max_cap_watts],
// and a valid restorable prior cap snapshot before invoking apply_cap_fn.
// Pre-write rejections never invoke apply_cap_fn; post-call provider failures return err_provider_failed.
pub fn (mut pc PowerController) apply_power_cap(mut reg capabilities.CapabilityRegistry, tok capabilities.CapabilityToken, cap PowerCap) !PowerCapReceipt {
	if !pc.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized power controller')
	}
	if pc.closed {
		return errors.new_literal(err_closed, .closed, 'power controller is closed')
	}
	pc.check_write_auth(mut reg, tok)!
	if pc.apply_cap_fn == unsafe { nil } {
		return errors.new_literal(err_read_only, .unsupported, 'apply_cap_fn is not configured')
	}
	cap.validate()!
	if !cap.domain.equals(pc.domain) {
		return errors.new_literal(err_domain_mismatch, .invalid_input, 'power cap domain mismatch')
	}
	if cap.limit_watts < pc.min_cap_watts || cap.limit_watts > pc.max_cap_watts {
		return errors.new_literal(err_out_of_hardware_bounds, .invalid_input, 'power cap limit_watts outside controller hardware bounds')
	}
	cur := pc.status()!
	if !cur.has_cap {
		return errors.new_literal(err_no_restore_state, .conflict, 'current status has no restorable power cap')
	}
	if !cur.current_cap.domain.equals(pc.domain) || cur.current_cap.limit_watts < pc.min_cap_watts
		|| cur.current_cap.limit_watts > pc.max_cap_watts {
		return errors.new_literal(err_provider_failed, .unavailable, 'current status power cap violates controller domain or bounds')
	}
	if !pc.has_restore_cap {
		pc.restore_cap = cur.current_cap
		pc.has_restore_cap = true
	}
	applied := pc.apply_cap_fn(cap, pc.user_data) or {
		errors.destroy_error(err)
		return errors.new_literal(err_provider_failed, .unavailable, 'apply_power_cap provider failed')
	}
	applied.validate() or {
		errors.destroy_error(err)
		return errors.new_literal(err_provider_failed, .unavailable, 'apply_power_cap provider returned invalid cap')
	}
	if !applied.domain.equals(pc.domain) || applied.limit_watts < pc.min_cap_watts
		|| applied.limit_watts > pc.max_cap_watts {
		return errors.new_literal(err_provider_failed, .unavailable, 'apply_power_cap provider returned out-of-bounds or mismatched cap')
	}
	return PowerCapReceipt{
		previous_cap:      cur.current_cap
		applied_cap:       applied
		restore_available: true
	}
}

// restore_power_cap re-verifies bound authority and live right_write before restoring
// the prior PowerCap snapshot and clearing the restore slot on success.
pub fn (mut pc PowerController) restore_power_cap(mut reg capabilities.CapabilityRegistry, tok capabilities.CapabilityToken) !PowerCap {
	if !pc.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized power controller')
	}
	if pc.closed {
		return errors.new_literal(err_closed, .closed, 'power controller is closed')
	}
	pc.check_write_auth(mut reg, tok)!
	if !pc.has_restore_cap {
		return errors.new_literal(err_no_restore_state, .conflict, 'no stored power cap restore snapshot')
	}
	if pc.apply_cap_fn == unsafe { nil } {
		return errors.new_literal(err_read_only, .unsupported, 'apply_cap_fn is not configured')
	}
	restored := pc.apply_cap_fn(pc.restore_cap, pc.user_data) or {
		errors.destroy_error(err)
		return errors.new_literal(err_provider_failed, .unavailable, 'restore_power_cap provider failed')
	}
	restored.validate() or {
		errors.destroy_error(err)
		return errors.new_literal(err_provider_failed, .unavailable, 'restore_power_cap provider returned invalid cap')
	}
	tol := math.min(1e-6, pc.restore_cap.limit_watts * 1e-6)
	if !restored.domain.equals(pc.restore_cap.domain)
		|| restored.enforced != pc.restore_cap.enforced
		|| restored.limit_watts < pc.min_cap_watts || restored.limit_watts > pc.max_cap_watts
		|| math.abs(restored.limit_watts - pc.restore_cap.limit_watts) > tol
		|| restored.window_us != pc.restore_cap.window_us {
		return errors.new_literal(err_provider_failed, .unavailable, 'restore_power_cap provider returned mismatched cap')
	}
	pc.has_restore_cap = false
	pc.restore_cap = PowerCap{}
	return restored
}

// apply_frequency_policy checks .authorized_write mode, bound authority, live right_write,
// supported_governor_mask, and a valid prior frequency snapshot before invoking apply_freq_fn.
pub fn (mut pc PowerController) apply_frequency_policy(mut reg capabilities.CapabilityRegistry, tok capabilities.CapabilityToken, pol FrequencyPolicy) !FrequencyPolicy {
	if !pc.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized power controller')
	}
	if pc.closed {
		return errors.new_literal(err_closed, .closed, 'power controller is closed')
	}
	pc.check_write_auth(mut reg, tok)!
	if pc.apply_freq_fn == unsafe { nil } {
		return errors.new_literal(err_read_only, .unsupported, 'apply_freq_fn is not configured')
	}
	pol.validate()!
	if (pc.supported_governor_mask & governor_bit(pol.governor)) == 0 {
		return errors.new_literal(err_unsupported_governor, .unsupported, 'frequency governor not supported by controller')
	}
	cur := pc.status()!
	if !cur.has_freq {
		return errors.new_literal(err_no_restore_state, .conflict, 'current status has no restorable frequency policy')
	}
	if (pc.supported_governor_mask & governor_bit(cur.current_freq.governor)) == 0 {
		return errors.new_literal(err_provider_failed, .unavailable, 'current status frequency governor not supported by controller')
	}
	if !pc.has_restore_freq {
		pc.restore_freq = cur.current_freq
		pc.has_restore_freq = true
	}
	applied := pc.apply_freq_fn(pol, pc.user_data) or {
		errors.destroy_error(err)
		return errors.new_literal(err_provider_failed, .unavailable, 'apply_frequency_policy provider failed')
	}
	applied.validate() or {
		errors.destroy_error(err)
		return errors.new_literal(err_provider_failed, .unavailable, 'apply_frequency_policy provider returned invalid policy')
	}
	if (pc.supported_governor_mask & governor_bit(applied.governor)) == 0 {
		return errors.new_literal(err_provider_failed, .unavailable, 'apply_frequency_policy provider returned unsupported governor')
	}
	return applied
}

// restore_frequency_policy re-verifies bound authority and live right_write before restoring
// the prior FrequencyPolicy snapshot and clearing the restore slot on success.
pub fn (mut pc PowerController) restore_frequency_policy(mut reg capabilities.CapabilityRegistry, tok capabilities.CapabilityToken) !FrequencyPolicy {
	if !pc.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized power controller')
	}
	if pc.closed {
		return errors.new_literal(err_closed, .closed, 'power controller is closed')
	}
	pc.check_write_auth(mut reg, tok)!
	if !pc.has_restore_freq {
		return errors.new_literal(err_no_restore_state, .conflict, 'no stored frequency policy restore snapshot')
	}
	if pc.apply_freq_fn == unsafe { nil } {
		return errors.new_literal(err_read_only, .unsupported, 'apply_freq_fn is not configured')
	}
	restored := pc.apply_freq_fn(pc.restore_freq, pc.user_data) or {
		errors.destroy_error(err)
		return errors.new_literal(err_provider_failed, .unavailable, 'restore_frequency_policy provider failed')
	}
	restored.validate() or {
		errors.destroy_error(err)
		return errors.new_literal(err_provider_failed, .unavailable, 'restore_frequency_policy provider returned invalid policy')
	}
	if restored.governor != pc.restore_freq.governor || restored.min_khz != pc.restore_freq.min_khz
		|| restored.max_khz != pc.restore_freq.max_khz {
		return errors.new_literal(err_provider_failed, .unavailable, 'restore_frequency_policy provider returned mismatched policy')
	}
	pc.has_restore_freq = false
	pc.restore_freq = FrequencyPolicy{}
	return restored
}

// close disables future operations idempotently.
pub fn (mut pc PowerController) close() {
	if !pc.valid {
		return
	}
	pc.closed = true
}

// destroy releases owned scope string storage idempotently under -gc none.
pub fn (mut pc PowerController) destroy() {
	if !pc.valid {
		return
	}
	pc.valid = false
	pc.closed = true
	if pc.required_scope.len > 0 {
		unsafe { pc.required_scope.free() }
		pc.required_scope = ''
	}
}

// host_cpu_topology exposes kernels.cpu.topology() for honest host inspection.
pub fn host_cpu_topology() cpu.Topology {
	return cpu.topology()
}
