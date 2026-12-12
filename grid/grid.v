// Module grid implements V6 surface energy.grid: industrial flexible-load
// telemetry over flow.telemetry.Sample with explicit sign conventions, multi-interval
// LP dispatch simulation via linalg.optimize carrying carbon.AccountingMethod and
// per-load allocations, and strict separation of authorize_dispatch (produces a
// DispatchPermit with zero side effects) from run_dispatch (executes actuation
// against a construction-bound DispatchAuthority).
module grid

import base.clock
import base.context as bctx
import base.errors
import energy
import energy.carbon
import flow.telemetry
import math
import security
import security.capabilities

// Explicit upper bounds preventing unbounded LP tableau allocations.
pub const max_grid_intervals = 96
pub const max_grid_loads = 32
pub const max_grid_lp_variables = 2048

// Local stable error codes for module energy.grid (170600..170699).
pub const err_invalid_config = 170601
pub const err_uninitialized = 170602
pub const err_invalid_input = 170603
pub const err_canceled = 170604
pub const err_deadline_exceeded = 170605
pub const err_bad_telemetry_quality = 170606
pub const err_dimension_mismatch = 170607
pub const err_stale_forecast = 170608
pub const err_infeasible = 170609
pub const err_solver_failed = 170610
pub const err_unauthorized = 170611
pub const err_actuation_failed = 170612
pub const err_limit_exceeded = 170613
pub const err_future_timestamp = 170614
pub const err_stale_plan = 170615
pub const err_not_implemented = 170699

// SignConvention declares the sign meaning of net grid power/energy flows.
// Zero value .unset fails closed.
pub enum SignConvention {
	unset
	positive_import_from_grid
	positive_export_to_grid
}

// LoadKind classifies whether an industrial load is fixed, shiftable, or curtailable.
// - .inflexible_base: min_kw[t] == max_kw[t] and required_kwh == sum(min_kw * dt_h).
// - .flexible_shiftable: sum(load[t] * dt_h) == required_kwh within [min_sum, max_sum].
// - .curtailable: sum(load[t] * dt_h) >= required_kwh (minimum delivery floor in [min_sum, max_sum]).
// Zero value .unset fails closed.
pub enum LoadKind {
	unset
	inflexible_base
	flexible_shiftable
	curtailable
}

// DispatchActuateFn executes an authorized DispatchPlan (zero-boxing; user_data is last).
// Never called by plan_dispatch or authorize_dispatch; invoked solely by run_dispatch.
pub type DispatchActuateFn = fn (&DispatchPlan, voidptr) !u64

// MeterReading wraps a validated flow.telemetry.Sample with explicit SignConvention
// and calibration uncertainty. Bad or unset sample quality is rejected (never 0).
pub struct MeterReading {
pub:
	sample                      telemetry.Sample
	sign_convention             SignConvention
	calibration_uncertainty_rel f64
mut:
	is_power bool
	valid    bool
}

// new_meter_reading validates sample quality under policy and confirms Watt or Joule dimension.
pub fn new_meter_reading(sample telemetry.Sample, sign SignConvention, uncertainty_rel f64, policy telemetry.QualityPolicy) !MeterReading {
	_ = sample
	_ = sign
	_ = uncertainty_rel
	_ = policy
	return errors.new_literal(err_not_implemented, .unsupported, 'not implemented')
}

// is_valid reports whether r is a validated MeterReading.
pub fn (r MeterReading) is_valid() bool {
	return r.valid && r.sign_convention != .unset
}

// signed_power_kw returns the signed power in kilowatts under r.sign_convention,
// failing if r carries an energy sample instead of power.
pub fn (r MeterReading) signed_power_kw() !f64 {
	if !r.is_valid() || !r.is_power {
		return errors.new_literal(err_dimension_mismatch, .invalid_input, 'meter reading is not a valid power measurement')
	}
	return errors.new_literal(err_not_implemented, .unsupported, 'not implemented')
}

// signed_energy_kwh returns the signed energy in kilowatt-hours under r.sign_convention,
// failing if r carries a power sample instead of energy.
pub fn (r MeterReading) signed_energy_kwh() !f64 {
	if !r.is_valid() || r.is_power {
		return errors.new_literal(err_dimension_mismatch, .invalid_input, 'meter reading is not a valid energy measurement')
	}
	return errors.new_literal(err_not_implemented, .unsupported, 'not implemented')
}

// LoadConfig configures an industrial electrical Load profile over discrete intervals.
pub struct LoadConfig {
pub:
	id           u32
	kind         LoadKind
	min_kw       []f64
	max_kw       []f64
	required_kwh f64
	interval_sec i64
}

// validate verifies LoadConfig bounds, finite integrated sums, and kind-specific required_kwh.
pub fn (c LoadConfig) validate() ! {
	if c.id == 0 || c.kind == .unset || c.interval_sec <= 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid load id, kind, or interval_sec')
	}
	if c.min_kw.len == 0 || c.min_kw.len > max_grid_intervals || c.min_kw.len != c.max_kw.len {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid load min_kw/max_kw length')
	}
	if !math.is_finite(c.required_kwh) || c.required_kwh < 0.0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'required_kwh must be finite and >= 0')
	}
	dt_h := f64(c.interval_sec) / 3600.0
	mut min_sum_kwh := 0.0
	mut max_sum_kwh := 0.0
	for i := 0; i < c.min_kw.len; i++ {
		lo := c.min_kw[i]
		hi := c.max_kw[i]
		if !math.is_finite(lo) || !math.is_finite(hi) || lo < 0.0 || hi < lo {
			return errors.new_literal(err_invalid_config, .invalid_input, 'invalid load interval kW bounds')
		}
		if c.kind == .inflexible_base && lo != hi {
			return errors.new_literal(err_invalid_config, .invalid_input, 'inflexible_base load requires min_kw == max_kw')
		}
		min_sum_kwh += lo * dt_h
		max_sum_kwh += hi * dt_h
		if !math.is_finite(min_sum_kwh) || !math.is_finite(max_sum_kwh) {
			return errors.new_literal(err_invalid_config, .invalid_input, 'load integrated kWh overflow')
		}
	}
	match c.kind {
		.inflexible_base {
			if math.abs(c.required_kwh - min_sum_kwh) > 1e-6 {
				return errors.new_literal(err_invalid_config, .invalid_input, 'inflexible_base required_kwh must match sum(min_kw * dt_h)')
			}
		}
		.flexible_shiftable, .curtailable {
			if c.required_kwh < min_sum_kwh - 1e-9 || c.required_kwh > max_sum_kwh + 1e-9 {
				return errors.new_literal(err_invalid_config, .invalid_input, 'load required_kwh outside interval capacity bounds')
			}
		}
		.unset {}
	}
}

// Load owns a validated multi-interval electrical Load profile. Single owner; call destroy().
pub struct Load {
pub:
	id           u32
	kind         LoadKind
	required_kwh f64
	interval_sec i64
mut:
	min_kw []f64
	max_kw []f64
	valid  bool
}

// new_load validates cfg and clones its kW bound slices into an owning Load.
pub fn new_load(cfg LoadConfig) !Load {
	cfg.validate()!
	return errors.new_literal(err_not_implemented, .unsupported, 'not implemented')
}

// is_valid reports whether l is a live initialized Load.
pub fn (l &Load) is_valid() bool {
	return l.valid && l.min_kw.len > 0 && l.min_kw.len == l.max_kw.len
}

// len returns the number of intervals in l.
pub fn (l &Load) len() int {
	return l.min_kw.len
}

// destroy releases owned kW slices idempotently under -gc none.
pub fn (mut l Load) destroy() {
	if !l.valid {
		return
	}
	l.valid = false
	unsafe {
		l.min_kw.free()
		l.max_kw.free()
	}
	l.min_kw = []f64{}
	l.max_kw = []f64{}
}

// TariffConfig configures versioned time-of-use import and export energy prices.
// Export prices must never exceed import prices so simultaneous import/export arbitrage cannot arise.
pub struct TariffConfig {
pub:
	version              u32
	interval_sec         i64
	import_price_per_kwh []f64
	export_price_per_kwh []f64
}

// validate verifies TariffConfig version, interval, finite non-negative prices, and export <= import.
pub fn (c TariffConfig) validate() ! {
	if c.version == 0 || c.interval_sec <= 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'tariff version and interval_sec must be > 0')
	}
	if c.import_price_per_kwh.len == 0 || c.import_price_per_kwh.len > max_grid_intervals
		|| c.import_price_per_kwh.len != c.export_price_per_kwh.len {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid tariff price lengths')
	}
	for i := 0; i < c.import_price_per_kwh.len; i++ {
		imp := c.import_price_per_kwh[i]
		exp := c.export_price_per_kwh[i]
		if !math.is_finite(imp) || !math.is_finite(exp) || imp < 0.0 || exp < 0.0 {
			return errors.new_literal(err_invalid_config, .invalid_input, 'tariff prices must be finite and >= 0')
		}
		if exp > imp {
			return errors.new_literal(err_invalid_config, .invalid_input, 'export price must not exceed import price')
		}
	}
}

// Tariff owns versioned import/export price curves. Single owner; call destroy().
pub struct Tariff {
pub:
	version      u32
	interval_sec i64
mut:
	import_prices []f64
	export_prices []f64
	valid         bool
}

// new_tariff validates cfg and clones price curves into an owning Tariff.
pub fn new_tariff(cfg TariffConfig) !Tariff {
	cfg.validate()!
	return errors.new_literal(err_not_implemented, .unsupported, 'not implemented')
}

// is_valid reports whether t is a live initialized Tariff.
pub fn (t &Tariff) is_valid() bool {
	return t.valid && t.import_prices.len > 0 && t.import_prices.len == t.export_prices.len
}

// len returns the number of intervals in t.
pub fn (t &Tariff) len() int {
	return t.import_prices.len
}

// destroy releases owned price slices idempotently under -gc none.
pub fn (mut t Tariff) destroy() {
	if !t.valid {
		return
	}
	t.valid = false
	unsafe {
		t.import_prices.free()
		t.export_prices.free()
	}
	t.import_prices = []f64{}
	t.export_prices = []f64{}
}

// StorageState declares physical battery/storage limits, initial state-of-charge,
// round-trip efficiencies, and SOC estimation uncertainty.
pub struct StorageState {
pub:
	capacity_kwh         f64
	soc_kwh              f64
	min_soc_kwh          f64
	max_soc_kwh          f64
	max_charge_kw        f64
	max_discharge_kw     f64
	charge_efficiency    f64
	discharge_efficiency f64
	soc_uncertainty_kwh  f64
}

// validate enforces physical storage bounds (0 <= min_soc <= soc <= max_soc <= capacity),
// zero rates when capacity_kwh == 0, and efficiencies in (0, 1].
pub fn (s StorageState) validate() ! {
	if !math.is_finite(s.capacity_kwh) || !math.is_finite(s.soc_kwh)
		|| !math.is_finite(s.min_soc_kwh) || !math.is_finite(s.max_soc_kwh)
		|| !math.is_finite(s.max_charge_kw) || !math.is_finite(s.max_discharge_kw)
		|| !math.is_finite(s.charge_efficiency) || !math.is_finite(s.discharge_efficiency)
		|| !math.is_finite(s.soc_uncertainty_kwh) {
		return errors.new_literal(err_invalid_input, .invalid_input, 'storage state values must be finite')
	}
	if s.capacity_kwh < 0.0 || s.min_soc_kwh < 0.0 || s.max_soc_kwh < s.min_soc_kwh
		|| s.max_soc_kwh > s.capacity_kwh || s.soc_kwh < s.min_soc_kwh
		|| s.soc_kwh > s.max_soc_kwh {
		return errors.new_literal(err_invalid_input, .invalid_input, 'storage SOC bounds invalid')
	}
	if s.max_charge_kw < 0.0 || s.max_discharge_kw < 0.0 || s.soc_uncertainty_kwh < 0.0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'storage power limits and uncertainty must be >= 0')
	}
	if s.capacity_kwh == 0.0 && (s.max_charge_kw > 0.0 || s.max_discharge_kw > 0.0) {
		return errors.new_literal(err_invalid_input, .invalid_input, 'zero-capacity storage must have zero charge/discharge rates')
	}
	if s.charge_efficiency <= 0.0 || s.charge_efficiency > 1.0 || s.discharge_efficiency <= 0.0
		|| s.discharge_efficiency > 1.0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'storage efficiencies must be in (0, 1]')
	}
}

// GridForecastConfig configures a local renewable generation and grid carbon forecast
// carrying carbon.Region, carbon.AccountingMethod, and explicit horizon_start.
pub struct GridForecastConfig {
pub:
	region                     carbon.Region
	accounting_method          carbon.AccountingMethod
	source_tag                 string
	horizon_start              clock.Timestamp
	interval_sec               i64
	generation_kw              []f64
	generation_uncertainty_rel []f64
	carbon_gco2e_per_kwh       []f64
	issued_at                  clock.Timestamp
	max_age_sec                i64
}

// validate checks GridForecastConfig region, accounting method, provenance, freshness, lengths, and bounds.
pub fn (c GridForecastConfig) validate() ! {
	c.region.validate() or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid grid forecast carbon region')
	}
	if c.accounting_method == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'grid forecast accounting_method must be set')
	}
	_ = energy.new_tag(c.source_tag) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid grid forecast source_tag')
	}
	if c.interval_sec <= 0 || !c.horizon_start.is_valid() || !c.issued_at.is_valid()
		|| c.max_age_sec <= 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid grid forecast timing metadata')
	}
	n := c.generation_kw.len
	if n == 0 || n > max_grid_intervals || c.generation_uncertainty_rel.len != n
		|| c.carbon_gco2e_per_kwh.len != n {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid grid forecast series lengths')
	}
	for i := 0; i < n; i++ {
		if !math.is_finite(c.generation_kw[i]) || c.generation_kw[i] < 0.0
			|| !math.is_finite(c.generation_uncertainty_rel[i])
			|| c.generation_uncertainty_rel[i] < 0.0 || c.generation_uncertainty_rel[i] > 1.0
			|| !math.is_finite(c.carbon_gco2e_per_kwh[i]) || c.carbon_gco2e_per_kwh[i] < 0.0 {
			return errors.new_literal(err_invalid_config, .invalid_input, 'grid forecast series contains out-of-range value')
		}
	}
}

// GridForecast owns local generation, uncertainty, and grid carbon series with carbon provenance.
// Single owner; call destroy().
pub struct GridForecast {
pub:
	region_tag        energy.Tag
	boundary_kind     carbon.BoundaryKind
	accounting_method carbon.AccountingMethod
	source_tag        energy.Tag
	horizon_start     clock.Timestamp
	interval_sec      i64
	issued_at         clock.Timestamp
	max_age_sec       i64
mut:
	generation_kw              []f64
	generation_uncertainty_rel []f64
	carbon_gco2e_per_kwh       []f64
	valid                      bool
}

// new_grid_forecast validates cfg and clones series into an owning GridForecast.
pub fn new_grid_forecast(cfg GridForecastConfig) !GridForecast {
	cfg.validate()!
	return errors.new_literal(err_not_implemented, .unsupported, 'not implemented')
}

// is_valid reports whether gf is a live initialized GridForecast.
pub fn (gf &GridForecast) is_valid() bool {
	return gf.valid && gf.generation_kw.len > 0
}

// len returns the number of intervals in gf.
pub fn (gf &GridForecast) len() int {
	return gf.generation_kw.len
}

// is_fresh reports whether gf was issued within max_age_sec before as_of,
// failing with err_future_timestamp when issued_at > as_of.
pub fn (gf &GridForecast) is_fresh(as_of clock.Timestamp) !bool {
	if !gf.is_valid() || !as_of.is_valid() {
		return errors.new_literal(err_invalid_input, .invalid_input, 'invalid grid forecast or as_of timestamp')
	}
	return errors.new_literal(err_not_implemented, .unsupported, 'not implemented')
}

// destroy releases owned forecast slices idempotently under -gc none.
pub fn (mut gf GridForecast) destroy() {
	if !gf.valid {
		return
	}
	gf.valid = false
	unsafe {
		gf.generation_kw.free()
		gf.generation_uncertainty_rel.free()
		gf.carbon_gco2e_per_kwh.free()
	}
	gf.generation_kw = []f64{}
	gf.generation_uncertainty_rel = []f64{}
	gf.carbon_gco2e_per_kwh = []f64{}
}

// GridConstraints configures physical feeder limits, canonical site_scope binding,
// terminal SOC floor, sign convention, carbon pricing, and LP solver limits.
pub struct GridConstraints {
pub:
	site_scope                  string
	max_import_kw               f64
	max_export_kw               f64
	terminal_soc_min_kwh        f64
	sign_convention             SignConvention
	carbon_price_per_kg         f64
	max_lp_iterations           int
	use_conservative_generation bool
}

// validate checks GridConstraints including canonical site_scope <= max_tag_len fail-closed.
pub fn (c GridConstraints) validate() ! {
	if !security.is_canonical_path(c.site_scope) {
		return errors.new_literal(err_invalid_config, .invalid_input, 'site_scope must be a canonical path')
	}
	_ = energy.new_tag(c.site_scope) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'site_scope must fit in energy.Tag (1..32 ASCII bytes)')
	}
	if !math.is_finite(c.max_import_kw) || !math.is_finite(c.max_export_kw)
		|| !math.is_finite(c.terminal_soc_min_kwh) || !math.is_finite(c.carbon_price_per_kg) {
		return errors.new_literal(err_invalid_config, .invalid_input, 'grid constraints must be finite')
	}
	if c.max_import_kw < 0.0 || c.max_export_kw < 0.0 || c.terminal_soc_min_kwh < 0.0
		|| c.carbon_price_per_kg < 0.0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'grid constraint limits must be >= 0')
	}
	if c.sign_convention == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'sign_convention must be set')
	}
	if c.max_lp_iterations <= 0 || c.max_lp_iterations > 100_000 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'max_lp_iterations must be 1..100000')
	}
}

// DispatchInterval captures one simulated interval's power balance, storage flow, SOC, and cost.
pub struct DispatchInterval {
pub:
	step                  int
	grid_import_kw        f64
	grid_export_kw        f64
	net_grid_kw           f64
	charge_kw             f64
	discharge_kw          f64
	total_load_kw         f64
	soc_end_kwh           f64
	interval_cost         f64
	interval_carbon_gco2e f64
}

// LoadAllocation records one specific load's simulated dispatch power (kW) at one interval step.
pub struct LoadAllocation {
pub:
	load_id  u32
	step     int
	power_kw f64
}

// DispatchPlan owns the simulated multi-interval LP dispatch schedule, per-load
// allocations, site_scope binding, horizon metadata, and carbon accounting method.
// Always simulated-only (is_simulated_only == true); call destroy() under -gc none.
pub struct DispatchPlan {
pub:
	plan_id                       u64
	site_scope_tag                energy.Tag
	accounting_method             carbon.AccountingMethod
	sign_convention               SignConvention
	horizon_start                 clock.Timestamp
	issued_at                     clock.Timestamp
	interval_sec                  i64
	total_cost                    f64
	total_carbon_gco2e            f64
	max_power_balance_residual_kw f64
	is_simulated_only             bool
mut:
	intervals        []DispatchInterval
	load_allocations []LoadAllocation
	valid            bool
}

// is_valid reports whether dp is a live initialized DispatchPlan.
pub fn (dp &DispatchPlan) is_valid() bool {
	return dp.valid && dp.intervals.len > 0 && dp.is_simulated_only
}

// len returns the number of simulated DispatchIntervals in dp.
pub fn (dp &DispatchPlan) len() int {
	return dp.intervals.len
}

// interval_at returns the DispatchInterval at index, or none if out of bounds.
pub fn (dp &DispatchPlan) interval_at(index int) ?DispatchInterval {
	if !dp.valid || index < 0 || index >= dp.intervals.len {
		return none
	}
	return dp.intervals[index]
}

// load_allocation_count returns the number of per-load interval allocations in dp.
pub fn (dp &DispatchPlan) load_allocation_count() int {
	return dp.load_allocations.len
}

// load_allocation_at returns the LoadAllocation at index, or none if out of bounds.
pub fn (dp &DispatchPlan) load_allocation_at(index int) ?LoadAllocation {
	if !dp.valid || index < 0 || index >= dp.load_allocations.len {
		return none
	}
	return dp.load_allocations[index]
}

// destroy releases owned interval and load-allocation storage idempotently under -gc none.
pub fn (mut dp DispatchPlan) destroy() {
	if !dp.valid {
		return
	}
	dp.valid = false
	unsafe {
		dp.intervals.free()
		dp.load_allocations.free()
	}
	dp.intervals = []DispatchInterval{}
	dp.load_allocations = []LoadAllocation{}
}

// DispatchAuthorityConfig binds a canonical target site_scope, trusted CapabilityRegistry,
// plan freshness ceiling, and external actuation callback at adapter construction time.
pub struct DispatchAuthorityConfig {
pub:
	site_scope       string
	authority        &capabilities.CapabilityRegistry = unsafe { nil }
	max_plan_age_sec i64
	actuate_fn       DispatchActuateFn = unsafe { nil }
	user_data        voidptr
}

// validate verifies DispatchAuthorityConfig canonical scope, Tag fit, bound authority, and callback.
pub fn (c DispatchAuthorityConfig) validate() ! {
	if !security.is_canonical_path(c.site_scope) {
		return errors.new_literal(err_invalid_config, .invalid_input, 'dispatch site_scope must be a canonical path')
	}
	_ = energy.new_tag(c.site_scope) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'dispatch site_scope must fit in energy.Tag')
	}
	if c.authority == unsafe { nil } || !c.authority.is_valid() {
		return errors.new_literal(err_invalid_config, .invalid_input, 'dispatch authority registry must be valid')
	}
	if c.max_plan_age_sec <= 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'max_plan_age_sec must be > 0')
	}
	if c.actuate_fn == unsafe { nil } {
		return errors.new_literal(err_invalid_config, .invalid_input, 'dispatch actuate_fn must not be nil')
	}
}

// DispatchAuthority owns the trusted target scope, authority identity, and actuation
// hook separating authorization (authorize_dispatch) from execution (run_dispatch).
// Single owner; call destroy() idempotently under -gc none.
pub struct DispatchAuthority {
	authority_id     u64
	site_scope_tag   energy.Tag
	max_plan_age_sec i64
	actuate_fn       DispatchActuateFn = unsafe { nil }
	user_data        voidptr
mut:
	site_scope string
	valid      bool
}

// new_dispatch_authority constructs a validated DispatchAuthority cloning site_scope.
pub fn new_dispatch_authority(cfg DispatchAuthorityConfig) !DispatchAuthority {
	cfg.validate()!
	return errors.new_literal(err_not_implemented, .unsupported, 'not implemented')
}

// is_valid reports whether da is a live initialized DispatchAuthority.
pub fn (da &DispatchAuthority) is_valid() bool {
	return da.valid
}

// destroy releases owned site_scope storage idempotently under -gc none.
pub fn (mut da DispatchAuthority) destroy() {
	if !da.valid {
		return
	}
	da.valid = false
	if da.site_scope.len > 0 {
		unsafe { da.site_scope.free() }
		da.site_scope = ''
	}
}

// DispatchPermit is an opaque, zero-heap authorization artifact produced by authorize_dispatch
// binding one specific DispatchAuthority, DispatchPlan, and authorization timestamp.
pub struct DispatchPermit {
	authority_id   u64
	plan_id        u64
	site_scope_tag energy.Tag
	authorized_at  clock.Timestamp
	valid          bool
}

// is_valid reports whether p is an authorized DispatchPermit.
pub fn (p DispatchPermit) is_valid() bool {
	return p.valid && p.authority_id != 0 && p.plan_id != 0 && !p.site_scope_tag.is_empty()
		&& p.authorized_at.is_valid()
}

// DispatchReceipt records the observed outcome of an authorized run_dispatch execution.
pub struct DispatchReceipt {
pub:
	actuation_ref        u64
	interval_count       int
	total_cost           f64
	authorized_scope_tag energy.Tag
}

// plan_dispatch solves a multi-interval LP via linalg.optimize over borrowed []&Load
// (zero shallow copies), enforcing exact power balance, storage SOC dynamics, load
// delivery, feeder caps, and common interval alignment, returning a strictly simulated DispatchPlan.
pub fn plan_dispatch(ctx &bctx.Context, loads []&Load, storage StorageState, tariff &Tariff, forecast &GridForecast, constraints GridConstraints, as_of clock.Timestamp) !DispatchPlan {
	constraints.validate()!
	storage.validate()!
	_ = ctx
	_ = loads
	_ = tariff
	_ = forecast
	_ = as_of
	return errors.new_literal(err_not_implemented, .unsupported, 'not implemented')
}

// authorize_dispatch evaluates authority identity, plan validity, target scope match,
// plan freshness as of as_of, and live capabilities.right_exec, returning a DispatchPermit
// WITHOUT executing any external actuation effect.
pub fn authorize_dispatch(auth &DispatchAuthority, plan &DispatchPlan, mut reg capabilities.CapabilityRegistry, tok capabilities.CapabilityToken, as_of clock.Timestamp) !DispatchPermit {
	if !auth.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized dispatch authority')
	}
	_ = plan
	_ = reg
	_ = tok
	_ = as_of
	return errors.new_literal(err_not_implemented, .unsupported, 'not implemented')
}

// run_dispatch verifies permit binding and plan freshness as of as_of before invoking
// auth's construction-bound actuate_fn.
pub fn run_dispatch(auth &DispatchAuthority, plan &DispatchPlan, permit DispatchPermit, as_of clock.Timestamp) !DispatchReceipt {
	if !auth.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized dispatch authority')
	}
	_ = plan
	_ = permit
	_ = as_of
	return errors.new_literal(err_not_implemented, .unsupported, 'not implemented')
}
