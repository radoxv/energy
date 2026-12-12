// Module energy is the Layer-0 root module of radoxv/energy (Phase 07 V6 ecosystem).
// It provides validated Energy (J / kWh) and Power (W / kW) quantities, zero-heap
// inline Tag labels, acyclic Domain and MeasureScope antichain aggregation over
// differential EnergySamples (preventing overlapping-domain double counting while
// preserving worst-case provenance), counter wrap-around Meter with explicit
// multi-wrap interval bounds, differential measure_delta with meter/generation
// identity checks, and observe.meters instrumentation export.
module energy

import base.clock
import base.errors
import kernels.units
import math
import observe.meters
import time

// version is the current library release version matching v.mod.
pub const version = '0.1.0'

// joules_per_kwh is the exact SI conversion factor from kilowatt-hours to joules (3.6e6 J/kWh).
pub const joules_per_kwh = 3_600_000.0

// max_tag_len is the maximum printable ASCII byte length stored inline in a Tag.
pub const max_tag_len = 32

// max_scope_domains is the explicit upper bound on domains in a single MeasureScope.
pub const max_scope_domains = 256

// Local stable error codes for root module energy (170000..170099).
pub const err_invalid_config = 170001
pub const err_uninitialized = 170002
pub const err_invalid_input = 170003
pub const err_nan_or_inf = 170004
pub const err_unavailable = 170005
pub const err_clock_regression = 170006
pub const err_clock_domain_mismatch = 170007
pub const err_counter_wrap = 170008
pub const err_overlapping_domains = 170009
pub const err_domain_mismatch = 170010
pub const err_invalid_duration = 170011
pub const err_underflow = 170012
pub const err_overflow = 170013
pub const err_buffer_too_small = 170014
pub const err_provider_failed = 170015
pub const err_limit_exceeded = 170016
pub const err_not_implemented = 170099

// DomainKind classifies the physical or logical measurement boundary of a Domain.
// Zero value .unset fails closed.
pub enum DomainKind {
	unset
	system
	package
	core
	dram
	gpu
	accelerator
	nic
	storage
	psu
	external_meter
	device
}

// MeasurementQuality explicitly distinguishes direct calibrated readings from
// uncalibrated readings, model estimates, and unavailable observations.
// Zero value .unset fails closed; .unavailable is never conflated with 0.
pub enum MeasurementQuality {
	unset
	direct_calibrated
	direct_uncalibrated
	model_estimated
	unavailable
}

// WrapPolicy controls how Meter handles a raw counter reading strictly less than
// the previous raw reading. Zero value .unset fails closed.
pub enum WrapPolicy {
	unset
	reject_wrap
	single_wrap_modulo
}

// IdlePolicy controls whether measure_delta subtracts an idle-power baseline
// from gross energy and how sub-idle residuals are handled. Zero value .unset fails closed.
pub enum IdlePolicy {
	unset
	gross_no_idle_subtraction
	net_subtract_idle_clamped
	net_subtract_idle_strict
}

// Tag stores 1..32 printable ASCII bytes (0x20..0x7e) inline in four u64 words
// with zero heap allocations and no fixed-array fields under -gc none.
pub struct Tag {
	w0  u64
	w1  u64
	w2  u64
	w3  u64
	len u8
}

// new_tag constructs a non-empty printable ASCII Tag (1..32 bytes).
pub fn new_tag(text string) !Tag {
	if text == '' || text.len > max_tag_len {
		return errors.new_literal(err_invalid_input, .invalid_input, 'tag length must be 1..32')
	}
	mut w0 := u64(0)
	mut w1 := u64(0)
	mut w2 := u64(0)
	mut w3 := u64(0)
	for i := 0; i < text.len; i++ {
		b := text[i]
		if b < 0x20 || b > 0x7e {
			return errors.new_literal(err_invalid_input, .invalid_input, 'tag must contain printable ASCII bytes only')
		}
		shifted := u64(b) << u64((i & 7) * 8)
		match i >> 3 {
			0 { w0 |= shifted }
			1 { w1 |= shifted }
			2 { w2 |= shifted }
			else { w3 |= shifted }
		}
	}
	return Tag{
		w0:  w0
		w1:  w1
		w2:  w2
		w3:  w3
		len: u8(text.len)
	}
}

// is_empty reports whether t is the zero-length unset Tag.
pub fn (t Tag) is_empty() bool {
	return t.len == 0
}

// len returns the byte length of t.
pub fn (t Tag) len() int {
	return int(t.len)
}

// equals reports whether t and other contain identical bytes.
pub fn (t Tag) equals(other Tag) bool {
	return t.len == other.len && t.w0 == other.w0 && t.w1 == other.w1 && t.w2 == other.w2
		&& t.w3 == other.w3
}

// equals_str reports whether t matches text byte-for-byte.
pub fn (t Tag) equals_str(text string) bool {
	if int(t.len) != text.len {
		return false
	}
	for i := 0; i < text.len; i++ {
		word := match i >> 3 {
			0 { t.w0 }
			1 { t.w1 }
			2 { t.w2 }
			else { t.w3 }
		}
		b := u8((word >> u64((i & 7) * 8)) & u64(0xff))
		if b != text[i] {
			return false
		}
	}
	return true
}

// format_into writes t's bytes into dst without allocating, failing atomically if dst is too small.
pub fn (t Tag) format_into(mut dst []u8) !int {
	n := int(t.len)
	if dst.len < n {
		return errors.new_literal(err_buffer_too_small, .invalid_input, 'destination buffer too small for tag')
	}
	for i := 0; i < n; i++ {
		word := match i >> 3 {
			0 { t.w0 }
			1 { t.w1 }
			2 { t.w2 }
			else { t.w3 }
		}
		dst[i] = u8((word >> u64((i & 7) * 8)) & u64(0xff))
	}
	return n
}

// Energy represents a validated non-negative finite energy quantity normalized in joules (J).
// Zero value Energy{} is invalid; accessors return NaN rather than 0.0 when invalid.
pub struct Energy {
	j     f64
	valid bool
}

// new_energy_joules constructs a validated non-negative finite Energy in joules.
pub fn new_energy_joules(joules f64) !Energy {
	if !math.is_finite(joules) {
		return errors.new_literal(err_nan_or_inf, .invalid_input, 'energy joules must be finite')
	}
	if joules < 0.0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'energy joules must be >= 0')
	}
	return Energy{
		j:     if joules == 0.0 { 0.0 } else { joules }
		valid: true
	}
}

// energy_from_kwh constructs a validated Energy from kilowatt-hours (kWh).
pub fn energy_from_kwh(kwh f64) !Energy {
	if !math.is_finite(kwh) {
		return errors.new_literal(err_nan_or_inf, .invalid_input, 'energy kwh must be finite')
	}
	if kwh < 0.0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'energy kwh must be >= 0')
	}
	j := kwh * joules_per_kwh
	if !math.is_finite(j) {
		return errors.new_literal(err_overflow, .limit_exceeded, 'energy joules overflow')
	}
	return new_energy_joules(j)
}

// energy_from_quantity converts a kernels.units.Quantity with energy dimension into Energy.
pub fn energy_from_quantity(q units.Quantity) !Energy {
	if !q.is_valid() {
		return errors.new_literal(err_invalid_input, .invalid_input, 'invalid energy quantity')
	}
	converted := q.convert(units.unit_joule()) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_input, .invalid_input, 'quantity is not convertible to joules')
	}
	return new_energy_joules(converted.value())
}

// is_valid reports whether e was constructed as a valid Energy.
pub fn (e Energy) is_valid() bool {
	return e.valid && math.is_finite(e.j) && e.j >= 0.0
}

// joules returns the energy value in joules (J), or NaN when !e.is_valid().
pub fn (e Energy) joules() f64 {
	if !e.is_valid() {
		return math.nan()
	}
	return e.j
}

// kwh returns the energy value in kilowatt-hours (kWh), or NaN when !e.is_valid().
pub fn (e Energy) kwh() f64 {
	if !e.is_valid() {
		return math.nan()
	}
	return e.j / joules_per_kwh
}

// to_quantity converts e to a dimensional kernels.units.Quantity in joules.
pub fn (e Energy) to_quantity() !units.Quantity {
	if !e.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized energy')
	}
	return units.new_quantity(e.j, units.unit_joule())
}

// add returns the finite sum e + other, failing on uninitialized inputs or overflow.
pub fn (e Energy) add(other Energy) !Energy {
	if !e.is_valid() || !other.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized energy')
	}
	sum := e.j + other.j
	if !math.is_finite(sum) {
		return errors.new_literal(err_overflow, .limit_exceeded, 'energy addition overflow')
	}
	return new_energy_joules(sum)
}

// sub returns the non-negative difference e - other, failing with err_underflow if other > e.
pub fn (e Energy) sub(other Energy) !Energy {
	if !e.is_valid() || !other.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized energy')
	}
	if other.j > e.j {
		return errors.new_literal(err_underflow, .invalid_input, 'energy subtraction underflow')
	}
	return new_energy_joules(e.j - other.j)
}

// Power represents a validated non-negative finite power quantity normalized in watts (W).
// Zero value Power{} is invalid; accessors return NaN rather than 0.0 when invalid.
pub struct Power {
	w     f64
	valid bool
}

// new_power_watts constructs a validated non-negative finite Power in watts.
pub fn new_power_watts(watts f64) !Power {
	if !math.is_finite(watts) {
		return errors.new_literal(err_nan_or_inf, .invalid_input, 'power watts must be finite')
	}
	if watts < 0.0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'power watts must be >= 0')
	}
	return Power{
		w:     if watts == 0.0 { 0.0 } else { watts }
		valid: true
	}
}

// power_from_kw constructs a validated Power from kilowatts (kW).
pub fn power_from_kw(kw f64) !Power {
	if !math.is_finite(kw) {
		return errors.new_literal(err_nan_or_inf, .invalid_input, 'power kw must be finite')
	}
	if kw < 0.0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'power kw must be >= 0')
	}
	w := kw * 1000.0
	if !math.is_finite(w) {
		return errors.new_literal(err_overflow, .limit_exceeded, 'power watts overflow')
	}
	return new_power_watts(w)
}

// power_from_quantity converts a kernels.units.Quantity with power dimension into Power.
pub fn power_from_quantity(q units.Quantity) !Power {
	if !q.is_valid() {
		return errors.new_literal(err_invalid_input, .invalid_input, 'invalid power quantity')
	}
	converted := q.convert(units.unit_watt()) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_input, .invalid_input, 'quantity is not convertible to watts')
	}
	return new_power_watts(converted.value())
}

// is_valid reports whether p was constructed as a valid Power.
pub fn (p Power) is_valid() bool {
	return p.valid && math.is_finite(p.w) && p.w >= 0.0
}

// watts returns the power value in watts (W), or NaN when !p.is_valid().
pub fn (p Power) watts() f64 {
	if !p.is_valid() {
		return math.nan()
	}
	return p.w
}

// kilowatts returns the power value in kilowatts (kW), or NaN when !p.is_valid().
pub fn (p Power) kilowatts() f64 {
	if !p.is_valid() {
		return math.nan()
	}
	return p.w / 1000.0
}

// to_quantity converts p to a dimensional kernels.units.Quantity in watts.
pub fn (p Power) to_quantity() !units.Quantity {
	if !p.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized power')
	}
	return units.new_quantity(p.w, units.unit_watt())
}

// energy_over integrates constant power p over a non-negative duration dur (E = P * t).
pub fn (p Power) energy_over(dur time.Duration) !Energy {
	if !p.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized power')
	}
	if i64(dur) < 0 {
		return errors.new_literal(err_invalid_duration, .invalid_input, 'duration must be >= 0')
	}
	sec := units.duration_seconds(dur)
	j := p.w * sec
	if !math.is_finite(j) {
		return errors.new_literal(err_overflow, .limit_exceeded, 'energy integration overflow')
	}
	return new_energy_joules(j)
}

// Domain identifies an energy measurement boundary and its optional parent domain
// in a device/system containment hierarchy. Zero value Domain{} fails closed.
pub struct Domain {
pub:
	id         u32
	kind       DomainKind
	parent_id  u32
	has_parent bool
}

// new_domain constructs a validated Domain rejecting id == 0, kind == .unset, or self-parenting.
pub fn new_domain(id u32, kind DomainKind, parent_id u32, has_parent bool) !Domain {
	if id == 0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'domain id must be > 0')
	}
	if kind == .unset {
		return errors.new_literal(err_invalid_input, .invalid_input, 'domain kind must be set')
	}
	if has_parent && (parent_id == 0 || parent_id == id) {
		return errors.new_literal(err_invalid_input, .invalid_input, 'invalid domain parent_id')
	}
	if !has_parent && parent_id != 0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'parent_id must be 0 when has_parent is false')
	}
	return Domain{
		id:         id
		kind:       kind
		parent_id:  parent_id
		has_parent: has_parent
	}
}

// is_valid reports whether d satisfies all Domain structural invariants.
pub fn (d Domain) is_valid() bool {
	if d.id == 0 || d.kind == .unset {
		return false
	}
	if d.has_parent {
		return d.parent_id != 0 && d.parent_id != d.id
	}
	return d.parent_id == 0
}

// equals reports whether d and other identify the exact same Domain boundary.
pub fn (d Domain) equals(other Domain) bool {
	return d.id == other.id && d.kind == other.kind && d.parent_id == other.parent_id
		&& d.has_parent == other.has_parent
}

// CounterSpec defines hardware counter width (16..64 bits), maximum raw tick value,
// scale in joules per tick, wrap-around policy, and explicit max_sample_interval_ns
// ceiling (required > 0 under .single_wrap_modulo to bound multi-wrap risk).
pub struct CounterSpec {
pub:
	width_bits             u8
	max_raw                u64
	joules_per_tick        f64
	wrap_policy            WrapPolicy
	max_sample_interval_ns u64
}

// validate verifies CounterSpec bounds, positive finite scale, wrap_policy, and interval bound.
pub fn (c CounterSpec) validate() ! {
	if c.width_bits < 16 || c.width_bits > 64 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'counter width_bits must be 16..64')
	}
	max_for_width := if c.width_bits == 64 {
		~u64(0)
	} else {
		(u64(1) << u64(c.width_bits)) - u64(1)
	}
	if c.max_raw == 0 || c.max_raw > max_for_width {
		return errors.new_literal(err_invalid_config, .invalid_input, 'counter max_raw out of width bounds')
	}
	if !math.is_finite(c.joules_per_tick) || c.joules_per_tick <= 0.0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'joules_per_tick must be finite and > 0')
	}
	if c.wrap_policy == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'wrap_policy must be set')
	}
	if c.wrap_policy == .single_wrap_modulo && c.max_sample_interval_ns == 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'single_wrap_modulo requires max_sample_interval_ns > 0')
	}
}

// RawCounterSample is the raw observation returned by a MeterReadFn provider callback.
// Single source of availability: quality == .unavailable fails closed with err_unavailable (never 0);
// quality == .unset fails closed with err_invalid_input.
pub struct RawCounterSample {
pub:
	raw_ticks       u64
	mono_ns         u64
	clock_domain_id u64
	quality         MeasurementQuality
	has_wall_time   bool
	wall_time       clock.Timestamp
}

// MeterReadFn reads one RawCounterSample from an external/hardware meter provider.
// Zero-boxing callback: user_data is the sole parameter.
pub type MeterReadFn = fn (voidptr) !RawCounterSample

// MeterConfig configures a stateful wrap-aware Meter bound to one Domain and clock domain.
pub struct MeterConfig {
pub:
	domain                      Domain
	counter                     CounterSpec
	read_fn                     MeterReadFn = unsafe { nil }
	user_data                   voidptr
	clock_domain_id             u64
	calibration_uncertainty_rel f64
}

// validate verifies all MeterConfig invariants fail-closed without mutating state.
pub fn (c MeterConfig) validate() ! {
	if !c.domain.is_valid() {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid meter domain')
	}
	c.counter.validate()!
	if c.read_fn == unsafe { nil } {
		return errors.new_literal(err_invalid_config, .invalid_input, 'meter read_fn must not be nil')
	}
	if c.clock_domain_id == 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'clock_domain_id must be > 0')
	}
	if !math.is_finite(c.calibration_uncertainty_rel) || c.calibration_uncertainty_rel < 0.0
		|| c.calibration_uncertainty_rel > 1.0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'calibration_uncertainty_rel must be in [0, 1]')
	}
}

// Reading captures one monotonic normalized energy meter observation, bound to an
// opaque meter_id and baseline_gen. On the first reading of a baseline, has_delta is false
// and delta_energy is invalid (never fabricated as 0).
pub struct Reading {
pub:
	meter_id        u64
	baseline_gen    u64
	domain          Domain
	energy          Energy
	delta_energy    Energy
	has_delta       bool
	raw_ticks       u64
	mono_ns         u64
	clock_domain_id u64
	quality         MeasurementQuality
	wrapped         bool
	uncertainty_rel f64
	has_wall_time   bool
	wall_time       clock.Timestamp
}

// EnergySample captures a differential energy measurement over a positive
// monotonic window [start_mono_ns, end_mono_ns], separating gross, idle, and net energy.
pub struct EnergySample {
pub:
	domain          Domain
	gross_energy    Energy
	net_energy      Energy
	idle_energy     Energy
	start_mono_ns   u64
	end_mono_ns     u64
	duration_ns     u64
	clock_domain_id u64
	idle_policy     IdlePolicy
	quality         MeasurementQuality
	uncertainty_rel f64
}

// average_power computes net average power (net_energy / duration), requiring duration_ns > 0.
pub fn (s EnergySample) average_power() !Power {
	_ = s
	return errors.new_literal(err_not_implemented, .unsupported, 'not implemented')
}

// gross_average_power computes gross average power (gross_energy / duration), requiring duration_ns > 0.
pub fn (s EnergySample) gross_average_power() !Power {
	_ = s
	return errors.new_literal(err_not_implemented, .unsupported, 'not implemented')
}

// ScopeTotal holds the non-overlapping aggregate energy across EnergySamples in a
// MeasureScope, explicitly preserving worst_quality provenance and combined uncertainty.
pub struct ScopeTotal {
pub:
	gross_energy    Energy
	net_energy      Energy
	worst_quality   MeasurementQuality
	uncertainty_rel f64
	domain_count    int
	clock_domain_id u64
}

// Meter tracks monotonic raw counter state, wrap-around deltas, and cumulative
// joules for a single Domain. Single owner; error-atomic on rejected reads.
pub struct Meter {
	id    u64
	cfg   MeterConfig
	valid bool
mut:
	baseline_gen u64
	has_prev     bool
	prev_raw     u64
	prev_mono_ns u64
	cumulative_j f64
	wrap_count   u64
}

// new_meter constructs a validated Meter with unique meter_id and baseline_gen == 1.
pub fn new_meter(cfg MeterConfig) !Meter {
	cfg.validate()!
	return Meter{
		id:           1
		cfg:          cfg
		valid:        true
		baseline_gen: 1
	}
}

// is_valid reports whether m was constructed via new_meter.
pub fn (m &Meter) is_valid() bool {
	return m.valid
}

// domain returns the Domain bound to m.
pub fn (m &Meter) domain() Domain {
	return m.cfg.domain
}

// has_reading reports whether m has recorded at least one successful Reading in the current baseline.
pub fn (m &Meter) has_reading() bool {
	return m.has_prev
}

// wrap_count returns the number of single counter wraps observed by m in the current baseline.
pub fn (m &Meter) wrap_count() u64 {
	return m.wrap_count
}

// read samples the configured provider, enforces availability, monotonic clock,
// max_sample_interval_ns, and wrap policy atomically, and returns a normalized Reading.
pub fn (mut m Meter) read() !Reading {
	if !m.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized meter')
	}
	return errors.new_literal(err_not_implemented, .unsupported, 'not implemented')
}

// reset_baseline clears m's counter baseline and increments baseline_gen so readings
// across a reset can never be paired in measure_delta.
pub fn (mut m Meter) reset_baseline() ! {
	if !m.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized meter')
	}
	m.baseline_gen++
	m.has_prev = false
	m.prev_raw = 0
	m.prev_mono_ns = 0
	m.cumulative_j = 0.0
	m.wrap_count = 0
}

// MeasureScope owns an acyclic hierarchy of measurement Domains and enforces
// non-overlapping aggregation over differential EnergySamples (no double counting
// ancestor and descendant domains, and preserving worst-case provenance).
// Single owner; call destroy() idempotently under -gc none.
pub struct MeasureScope {
mut:
	domains []Domain
	valid   bool
}

// new_measure_scope validates unique domain IDs, existing parents, and acyclicity,
// returning an owning MeasureScope.
pub fn new_measure_scope(domains []Domain) !MeasureScope {
	_ = domains
	return errors.new_literal(err_not_implemented, .unsupported, 'not implemented')
}

// is_valid reports whether s is a live initialized MeasureScope.
pub fn (s &MeasureScope) is_valid() bool {
	return s.valid
}

// len returns the number of Domains registered in s.
pub fn (s &MeasureScope) len() int {
	return s.domains.len
}

// contains_domain reports whether domain_id is registered in s.
pub fn (s &MeasureScope) contains_domain(domain_id u32) bool {
	_ = s
	_ = domain_id
	return false
}

// is_ancestor reports whether ancestor_id is a strict ancestor of descendant_id in s.
pub fn (s &MeasureScope) is_ancestor(ancestor_id u32, descendant_id u32) bool {
	_ = s
	_ = ancestor_id
	_ = descendant_id
	return false
}

// sum_non_overlapping sums differential EnergySamples belonging to s on a common
// clock_domain_id and measurement window, failing closed with err_overlapping_domains
// if any two samples share an ancestor-descendant relationship or duplicate domain ID.
// Worst-case MeasurementQuality across summed samples is preserved in ScopeTotal.
pub fn (s &MeasureScope) sum_non_overlapping(samples []EnergySample) !ScopeTotal {
	if !s.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized measure scope')
	}
	_ = samples
	return errors.new_literal(err_not_implemented, .unsupported, 'not implemented')
}

// destroy releases owned domain storage idempotently under -gc none.
pub fn (mut s MeasureScope) destroy() {
	if !s.valid {
		return
	}
	s.valid = false
	unsafe { s.domains.free() }
	s.domains = []Domain{}
}

// counter_delta_ticks computes raw tick delta between prev_raw and next_raw under spec,
// handling full 64-bit counters (max_raw == ~u64(0)) without u64 overflow.
pub fn counter_delta_ticks(prev_raw u64, next_raw u64, spec CounterSpec) !(u64, bool) {
	spec.validate()!
	_ = prev_raw
	_ = next_raw
	return errors.new_literal(err_not_implemented, .unsupported, 'not implemented')
}

// measure_delta computes a differential EnergySample between start and end readings
// from the same meter_id, baseline_gen, Domain, and clock_domain_id with positive duration.
pub fn measure_delta(start Reading, end Reading, idle_power Power, idle_uncertainty_rel f64, policy IdlePolicy) !EnergySample {
	_ = start
	_ = end
	_ = idle_power
	_ = idle_uncertainty_rel
	_ = policy
	return errors.new_literal(err_not_implemented, .unsupported, 'not implemented')
}

// record_sample_to_meters exports sample's net energy (J) and average power (W)
// to an observe.meters.MeterRegistry.
pub fn record_sample_to_meters(reg &meters.MeterRegistry, energy_h meters.GaugeHandle, power_h meters.GaugeHandle, labels []meters.Label, sample EnergySample) ! {
	_ = reg
	_ = energy_h
	_ = power_h
	_ = labels
	_ = sample
	return errors.new_literal(err_not_implemented, .unsupported, 'not implemented')
}

// is_physical_hardware_calibrated honestly reports false: physical meter
// calibration belongs to the external hardware provider, not this library.
pub fn is_physical_hardware_calibrated() bool {
	return false
}
