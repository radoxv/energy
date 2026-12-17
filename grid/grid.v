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
import kernels.units
import linalg.optimize
import math
import security
import security.capabilities

// Explicit upper bounds preventing unbounded LP tableau allocations.
pub const max_grid_intervals = 96
pub const max_grid_loads = 32
pub const max_grid_lp_variables = 2048
pub const max_executed_plans = 1024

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
	if sign == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'sign_convention must not be unset')
	}
	if policy == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'quality policy must not be unset')
	}
	if !math.is_finite(uncertainty_rel) || uncertainty_rel < 0.0 || uncertainty_rel > 1.0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'calibration_uncertainty_rel must be in [0, 1]')
	}
	if sample.quality == .unset {
		return errors.new_literal(err_bad_telemetry_quality, .invalid_input, 'telemetry sample quality must not be unset')
	}
	sample.validate() or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_input, .invalid_input, 'invalid telemetry sample')
	}
	admitted := match policy {
		.good_only { sample.quality == .good }
		.good_and_uncertain { sample.quality == .good || sample.quality == .uncertain }
		.accept_all {
			sample.quality == .good || sample.quality == .uncertain || sample.quality == .bad
		}
		.unset { false }
	}
	if !admitted {
		return errors.new_literal(err_bad_telemetry_quality, .invalid_input, 'telemetry sample quality rejected by policy')
	}
	dim := sample.quantity.unit().dimension()
	watt_dim := units.unit_watt().dimension()
	joule_dim := units.unit_joule().dimension()
	mut is_power := false
	if dim.equals(watt_dim) {
		is_power = true
	} else if dim.equals(joule_dim) {
		is_power = false
	} else {
		return errors.new_literal(err_dimension_mismatch, .invalid_input, 'telemetry sample must have power (W) or energy (J) dimension')
	}
	return MeterReading{
		sample:                      sample
		sign_convention:             sign
		calibration_uncertainty_rel: uncertainty_rel
		is_power:                    is_power
		valid:                       true
	}
}

// is_valid reports whether r is a validated MeterReading.
pub fn (r MeterReading) is_valid() bool {
	return r.valid && r.sign_convention != .unset
}

// signed_power_kw returns the signed power in kilowatts under r.sign_convention
// (+kw for .positive_import_from_grid, -kw for .positive_export_to_grid),
// failing if r carries an energy sample instead of power.
pub fn (r MeterReading) signed_power_kw() !f64 {
	if !r.is_valid() || !r.is_power {
		return errors.new_literal(err_dimension_mismatch, .invalid_input, 'meter reading is not a valid power measurement')
	}
	watts_q := r.sample.quantity.convert(units.unit_watt()) or {
		errors.destroy_error(err)
		return errors.new_literal(err_dimension_mismatch, .invalid_input, 'failed to convert power sample to watts')
	}
	kw := watts_q.value() / 1000.0
	if !math.is_finite(kw) {
		return errors.new_literal(err_invalid_input, .invalid_input, 'non-finite power reading')
	}
	return match r.sign_convention {
		.positive_import_from_grid { kw }
		.positive_export_to_grid { -kw }
		.unset { errors.new_literal(err_invalid_config, .invalid_input, 'unset sign_convention') }
	}
}

// signed_energy_kwh returns the signed energy in kilowatt-hours under r.sign_convention
// (+kwh for .positive_import_from_grid, -kwh for .positive_export_to_grid),
// failing if r carries a power sample instead of energy.
pub fn (r MeterReading) signed_energy_kwh() !f64 {
	if !r.is_valid() || r.is_power {
		return errors.new_literal(err_dimension_mismatch, .invalid_input, 'meter reading is not a valid energy measurement')
	}
	joules_q := r.sample.quantity.convert(units.unit_joule()) or {
		errors.destroy_error(err)
		return errors.new_literal(err_dimension_mismatch, .invalid_input, 'failed to convert energy sample to joules')
	}
	kwh := joules_q.value() / energy.joules_per_kwh
	if !math.is_finite(kwh) {
		return errors.new_literal(err_invalid_input, .invalid_input, 'non-finite energy reading')
	}
	return match r.sign_convention {
		.positive_import_from_grid { kwh }
		.positive_export_to_grid { -kwh }
		.unset { errors.new_literal(err_invalid_config, .invalid_input, 'unset sign_convention') }
	}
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
	mut min_sum := 0.0
	mut min_comp := 0.0
	mut max_sum := 0.0
	mut max_comp := 0.0
	for i := 0; i < c.min_kw.len; i++ {
		lo := c.min_kw[i]
		hi := c.max_kw[i]
		if !math.is_finite(lo) || !math.is_finite(hi) || lo < 0.0 || hi < lo {
			return errors.new_literal(err_invalid_config, .invalid_input, 'invalid load interval kW bounds')
		}
		if c.kind == .inflexible_base && lo != hi {
			return errors.new_literal(err_invalid_config, .invalid_input, 'inflexible_base load requires min_kw == max_kw')
		}
		t_lo := lo * dt_h
		t_hi := hi * dt_h
		s_lo := min_sum + t_lo
		if math.abs(min_sum) >= math.abs(t_lo) {
			min_comp += (min_sum - s_lo) + t_lo
		} else {
			min_comp += (t_lo - s_lo) + min_sum
		}
		min_sum = s_lo
		s_hi := max_sum + t_hi
		if math.abs(max_sum) >= math.abs(t_hi) {
			max_comp += (max_sum - s_hi) + t_hi
		} else {
			max_comp += (t_hi - s_hi) + max_sum
		}
		max_sum = s_hi
		if !math.is_finite(min_sum + min_comp) || !math.is_finite(max_sum + max_comp) {
			return errors.new_literal(err_invalid_config, .invalid_input, 'load integrated kWh overflow')
		}
	}
	min_sum_kwh := min_sum + min_comp
	max_sum_kwh := max_sum + max_comp
	n_ops := f64(c.min_kw.len + 2)
	eps_f64 := 2.220446049250313e-16
	match c.kind {
		.inflexible_base {
			scale := math.max(min_sum_kwh, c.required_kwh)
			tol := math.max(math.min(1e-6, scale * 1e-6), n_ops * 4.0 * eps_f64 * scale)
			if math.abs(c.required_kwh - min_sum_kwh) > tol {
				return errors.new_literal(err_invalid_config, .invalid_input, 'inflexible_base required_kwh must match sum(min_kw * dt_h)')
			}
		}
		.flexible_shiftable, .curtailable {
			tol_lo := math.max(math.min(1e-9, min_sum_kwh * 1e-9), n_ops * 4.0 * eps_f64 * min_sum_kwh)
			tol_hi := math.max(math.min(1e-9, max_sum_kwh * 1e-9), n_ops * 4.0 * eps_f64 * max_sum_kwh)
			if (c.required_kwh < min_sum_kwh && (min_sum_kwh - c.required_kwh) > tol_lo)
				|| (c.required_kwh > max_sum_kwh && (c.required_kwh - max_sum_kwh) > tol_hi) {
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
	n := cfg.min_kw.len
	mut l := Load{
		id:           cfg.id
		kind:         cfg.kind
		required_kwh: cfg.required_kwh
		interval_sec: cfg.interval_sec
		min_kw:       []f64{cap: n}
		max_kw:       []f64{cap: n}
		valid:        true
	}
	unsafe {
		l.min_kw.flags.set(.noslices)
		l.max_kw.flags.set(.noslices)
	}
	mut ok := false
	defer {
		if !ok {
			l.destroy()
		}
	}
	for i := 0; i < n; i++ {
		l.min_kw << cfg.min_kw[i]
		l.max_kw << cfg.max_kw[i]
	}
	ok = true
	return l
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
	n := cfg.import_price_per_kwh.len
	mut t := Tariff{
		version:       cfg.version
		interval_sec:  cfg.interval_sec
		import_prices: []f64{cap: n}
		export_prices: []f64{cap: n}
		valid:         true
	}
	unsafe {
		t.import_prices.flags.set(.noslices)
		t.export_prices.flags.set(.noslices)
	}
	mut ok := false
	defer {
		if !ok {
			t.destroy()
		}
	}
	for i := 0; i < n; i++ {
		t.import_prices << cfg.import_price_per_kwh[i]
		t.export_prices << cfg.export_price_per_kwh[i]
	}
	ok = true
	return t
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
	region_tag := energy.new_tag(cfg.region.code) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid grid forecast region tag')
	}
	source_tag := energy.new_tag(cfg.source_tag) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid grid forecast source tag')
	}
	n := cfg.generation_kw.len
	mut gf := GridForecast{
		region_tag:                 region_tag
		boundary_kind:              cfg.region.boundary_kind
		accounting_method:          cfg.accounting_method
		source_tag:                 source_tag
		horizon_start:              cfg.horizon_start
		interval_sec:               cfg.interval_sec
		issued_at:                  cfg.issued_at
		max_age_sec:                cfg.max_age_sec
		generation_kw:              []f64{cap: n}
		generation_uncertainty_rel: []f64{cap: n}
		carbon_gco2e_per_kwh:       []f64{cap: n}
		valid:                      true
	}
	unsafe {
		gf.generation_kw.flags.set(.noslices)
		gf.generation_uncertainty_rel.flags.set(.noslices)
		gf.carbon_gco2e_per_kwh.flags.set(.noslices)
	}
	mut ok := false
	defer {
		if !ok {
			gf.destroy()
		}
	}
	for i := 0; i < n; i++ {
		gf.generation_kw << cfg.generation_kw[i]
		gf.generation_uncertainty_rel << cfg.generation_uncertainty_rel[i]
		gf.carbon_gco2e_per_kwh << cfg.carbon_gco2e_per_kwh[i]
	}
	ok = true
	return gf
}

// is_valid reports whether gf is a live initialized GridForecast.
pub fn (gf &GridForecast) is_valid() bool {
	return gf.valid && gf.generation_kw.len > 0
}

// len returns the number of intervals in gf.
pub fn (gf &GridForecast) len() int {
	return gf.generation_kw.len
}

fn is_timestamp_after(a clock.Timestamp, b clock.Timestamp) bool {
	return a.unix_seconds() > b.unix_seconds()
		|| (a.unix_seconds() == b.unix_seconds() && a.nanoseconds() > b.nanoseconds())
}

fn check_timestamp_within_age(issued_at clock.Timestamp, as_of clock.Timestamp, max_age_sec i64) !bool {
	if is_timestamp_after(issued_at, as_of) {
		return errors.new_literal(err_future_timestamp, .invalid_input, 'issued_at is in the future relative to as_of')
	}
	mut sec_diff := u64(as_of.unix_seconds()) - u64(issued_at.unix_seconds())
	mut nsec_diff := i64(as_of.nanoseconds()) - i64(issued_at.nanoseconds())
	if nsec_diff < 0 {
		sec_diff -= u64(1)
		nsec_diff += 1_000_000_000
	}
	max_age := u64(max_age_sec)
	if sec_diff > max_age {
		return false
	}
	if sec_diff == max_age && nsec_diff > 0 {
		return false
	}
	return true
}

// is_fresh reports whether gf was issued within max_age_sec before as_of,
// failing with err_future_timestamp when issued_at > as_of.
pub fn (gf &GridForecast) is_fresh(as_of clock.Timestamp) !bool {
	if !gf.is_valid() || !as_of.is_valid() {
		return errors.new_literal(err_invalid_input, .invalid_input, 'invalid grid forecast or as_of timestamp')
	}
	return check_timestamp_within_age(gf.issued_at, as_of, gf.max_age_sec)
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
	instance_id      u64
	authority_id     u64
	site_scope_tag   energy.Tag
	max_plan_age_sec i64
	actuate_fn       DispatchActuateFn = unsafe { nil }
	user_data        voidptr
mut:
	site_scope        string
	executed_plan_ids []u64
	valid             bool
}

// new_dispatch_authority constructs a validated DispatchAuthority cloning site_scope.
pub fn new_dispatch_authority(cfg DispatchAuthorityConfig) !DispatchAuthority {
	cfg.validate()!
	scope_tag := energy.new_tag(cfg.site_scope) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'dispatch site_scope must fit in energy.Tag')
	}
	mut executed := []u64{cap: max_executed_plans}
	unsafe {
		executed.flags.set(.noslices)
	}
	return DispatchAuthority{
		instance_id:       energy.next_instance_id()
		authority_id:      u64(voidptr(cfg.authority))
		site_scope_tag:    scope_tag
		max_plan_age_sec:  cfg.max_plan_age_sec
		actuate_fn:        cfg.actuate_fn
		user_data:         cfg.user_data
		site_scope:        cfg.site_scope.clone()
		executed_plan_ids: executed
		valid:             true
	}
}

// is_valid reports whether da is a live initialized DispatchAuthority.
pub fn (da &DispatchAuthority) is_valid() bool {
	return da.valid && da.instance_id != 0
}

// destroy releases owned site_scope and executed_plan_ids storage idempotently under -gc none.
pub fn (mut da DispatchAuthority) destroy() {
	if !da.valid {
		return
	}
	da.valid = false
	if da.site_scope.len > 0 {
		unsafe { da.site_scope.free() }
		da.site_scope = ''
	}
	unsafe { da.executed_plan_ids.free() }
	da.executed_plan_ids = []u64{}
}

// DispatchPermit is an opaque, zero-heap authorization artifact produced by authorize_dispatch
// binding one specific DispatchAuthority, DispatchPlan, CapabilityToken, and authorization timestamp.
pub struct DispatchPermit {
	instance_id    u64
	authority_id   u64
	plan_id        u64
	site_scope_tag energy.Tag
	authorized_at  clock.Timestamp
	token          capabilities.CapabilityToken
	valid          bool
}

// is_valid reports whether p is an authorized DispatchPermit.
pub fn (p DispatchPermit) is_valid() bool {
	return p.valid && p.instance_id != 0 && p.authority_id != 0 && p.plan_id != 0
		&& !p.site_scope_tag.is_empty() && p.authorized_at.is_valid() && p.token.is_valid()
}

// DispatchReceipt records the observed outcome of an authorized run_dispatch execution.
pub struct DispatchReceipt {
pub:
	actuation_ref        u64
	interval_count       int
	total_cost           f64
	authorized_scope_tag energy.Tag
}

fn splitmix64_step(x u64) u64 {
	mut z := x + u64(0x9e3779b97f4a7c15)
	z = (z ^ (z >> 30)) * u64(0xbf58476d1ce4e5b9)
	z = (z ^ (z >> 27)) * u64(0x94d049bb133111eb)
	return z ^ (z >> 31)
}

fn compute_plan_id(horizon_start clock.Timestamp, issued_at clock.Timestamp, interval_sec i64, scope_tag energy.Tag, accounting_method carbon.AccountingMethod, sign_convention SignConvention, total_cost f64, total_carbon_gco2e f64, intervals []DispatchInterval, load_allocations []LoadAllocation) u64 {
	mut h := splitmix64_step(u64(horizon_start.unix_seconds()))
	h = splitmix64_step(h ^ u64(horizon_start.nanoseconds()))
	h = splitmix64_step(h ^ u64(issued_at.unix_seconds()))
	h = splitmix64_step(h ^ u64(issued_at.nanoseconds()))
	h = splitmix64_step(h ^ u64(interval_sec))
	h = splitmix64_step(h ^ u64(int(accounting_method)))
	h = splitmix64_step(h ^ u64(int(sign_convention)))
	h = splitmix64_step(h ^ math.f64_bits(total_cost))
	h = splitmix64_step(h ^ math.f64_bits(total_carbon_gco2e))
	mut tag_buf := []u8{len: energy.max_tag_len}
	defer {
		unsafe { tag_buf.free() }
	}
	tag_len := scope_tag.format_into(mut tag_buf) or {
		errors.destroy_error(err)
		0
	}
	for i := 0; i < tag_len; i++ {
		h = splitmix64_step(h ^ u64(tag_buf[i]))
	}
	h = splitmix64_step(h ^ u64(intervals.len))
	for iv in intervals {
		h = splitmix64_step(h ^ u64(iv.step))
		h = splitmix64_step(h ^ math.f64_bits(iv.grid_import_kw))
		h = splitmix64_step(h ^ math.f64_bits(iv.grid_export_kw))
		h = splitmix64_step(h ^ math.f64_bits(iv.net_grid_kw))
		h = splitmix64_step(h ^ math.f64_bits(iv.charge_kw))
		h = splitmix64_step(h ^ math.f64_bits(iv.discharge_kw))
		h = splitmix64_step(h ^ math.f64_bits(iv.total_load_kw))
		h = splitmix64_step(h ^ math.f64_bits(iv.soc_end_kwh))
		h = splitmix64_step(h ^ math.f64_bits(iv.interval_cost))
		h = splitmix64_step(h ^ math.f64_bits(iv.interval_carbon_gco2e))
	}
	h = splitmix64_step(h ^ u64(load_allocations.len))
	for al in load_allocations {
		h = splitmix64_step(h ^ u64(al.load_id))
		h = splitmix64_step(h ^ u64(al.step))
		h = splitmix64_step(h ^ math.f64_bits(al.power_kw))
	}
	return h | u64(1)
}

fn check_dispatch_ctx(ctx &bctx.Context) ! {
	if ctx == unsafe { nil } || !ctx.is_initialized() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized context')
	}
	ctx.check() or {
		code := errors.code_of(err)
		errors.destroy_error(err)
		if code == bctx.err_canceled {
			return errors.new_literal(err_canceled, .canceled, 'grid dispatch canceled')
		}
		if code == bctx.err_deadline_exceeded {
			return errors.new_literal(err_deadline_exceeded, .timeout, 'grid dispatch deadline exceeded')
		}
		return errors.new_literal(err_invalid_input, .invalid_input, 'invalid context')
	}
}

// plan_dispatch solves a multi-interval LP via linalg.optimize over borrowed []&Load
// (zero shallow copies), enforcing exact power balance, storage SOC dynamics, load
// delivery, feeder caps, and common interval alignment, returning a strictly simulated DispatchPlan.
pub fn plan_dispatch(ctx &bctx.Context, loads []&Load, storage StorageState, tariff &Tariff, forecast &GridForecast, constraints GridConstraints, as_of clock.Timestamp) !DispatchPlan {
	constraints.validate()!
	storage.validate()!
	check_dispatch_ctx(ctx)!
	if tariff == unsafe { nil } || !tariff.is_valid() || forecast == unsafe { nil }
		|| !forecast.is_valid() || !as_of.is_valid() {
		return errors.new_literal(err_invalid_input, .invalid_input, 'invalid tariff, forecast, or as_of timestamp')
	}
	fresh := forecast.is_fresh(as_of)!
	if !fresh {
		return errors.new_literal(err_stale_forecast, .unavailable, 'grid forecast is stale')
	}
	if loads.len == 0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'at least one load is required')
	}
	if loads.len > max_grid_loads {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'loads exceed max_grid_loads')
	}
	return solve_dispatch_lp(ctx, loads, storage, tariff, forecast, constraints, as_of)
}

fn solve_dispatch_lp(ctx &bctx.Context, loads []&Load, storage StorageState, tariff &Tariff, forecast &GridForecast, constraints GridConstraints, as_of clock.Timestamp) !DispatchPlan {
	t_count := forecast.len()
	dt_sec := forecast.interval_sec
	dt_h := f64(dt_sec) / 3600.0
	if tariff.len() != t_count || tariff.interval_sec != dt_sec {
		return errors.new_literal(err_invalid_input, .invalid_input, 'tariff interval alignment mismatch')
	}
	if constraints.terminal_soc_min_kwh > storage.max_soc_kwh {
		return errors.new_literal(err_infeasible, .conflict, 'terminal_soc_min_kwh exceeds storage max_soc_kwh')
	}
	for i := 0; i < loads.len; i++ {
		lp := loads[i]
		if lp == unsafe { nil } || !lp.is_valid() || lp.len() != t_count
			|| lp.interval_sec != dt_sec {
			return errors.new_literal(err_invalid_input, .invalid_input, 'load interval alignment mismatch')
		}
		for j := 0; j < i; j++ {
			if loads[j].id == lp.id {
				return errors.new_literal(err_invalid_input, .invalid_input, 'duplicate load id')
			}
		}
	}

	vars_per_step := 5 + loads.len
	n_vars := t_count * vars_per_step
	if n_vars > max_grid_lp_variables {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'LP variables exceed max_grid_lp_variables')
	}
	n_constraints := 2 * t_count + loads.len

	mut prob := optimize.new_problem(.minimize, optimize.ProblemLimits{
		max_vars:        n_vars
		max_constraints: n_constraints
	}) or {
		errors.destroy_error(err)
		return errors.new_literal(err_solver_failed, .internal, 'failed to allocate LP problem')
	}
	defer {
		prob.destroy()
	}

	cycling_cost := 1e-9 * dt_h
	for t := 0; t < t_count; t++ {
		imp_cost := (tariff.import_prices[t] +
			constraints.carbon_price_per_kg * forecast.carbon_gco2e_per_kwh[t] * 1e-3) * dt_h
		exp_cost := -tariff.export_prices[t] * dt_h
		_ = prob.add_variable(imp_cost, 0.0, constraints.max_import_kw) or {
			errors.destroy_error(err)
			return errors.new_literal(err_solver_failed, .internal, 'failed to add import variable')
		}
		_ = prob.add_variable(exp_cost, 0.0, constraints.max_export_kw) or {
			errors.destroy_error(err)
			return errors.new_literal(err_solver_failed, .internal, 'failed to add export variable')
		}
		_ = prob.add_variable(cycling_cost, 0.0, storage.max_charge_kw) or {
			errors.destroy_error(err)
			return errors.new_literal(err_solver_failed, .internal, 'failed to add charge variable')
		}
		_ = prob.add_variable(cycling_cost, 0.0, storage.max_discharge_kw) or {
			errors.destroy_error(err)
			return errors.new_literal(err_solver_failed, .internal, 'failed to add discharge variable')
		}
		lower_soc := if t == t_count - 1 {
			math.max(storage.min_soc_kwh, constraints.terminal_soc_min_kwh)
		} else {
			storage.min_soc_kwh
		}
		_ = prob.add_variable(0.0, lower_soc, storage.max_soc_kwh) or {
			errors.destroy_error(err)
			return errors.new_literal(err_solver_failed, .internal, 'failed to add soc variable')
		}
		for i := 0; i < loads.len; i++ {
			_ = prob.add_variable(0.0, loads[i].min_kw[t], loads[i].max_kw[t]) or {
				errors.destroy_error(err)
				return errors.new_literal(err_solver_failed, .internal, 'failed to add load variable')
			}
		}
	}

	mut coeffs := []f64{len: n_vars}
	defer {
		unsafe { coeffs.free() }
	}

	for t := 0; t < t_count; t++ {
		base := t * vars_per_step
		for k := 0; k < n_vars; k++ {
			coeffs[k] = 0.0
		}
		coeffs[base + 0] = 1.0
		coeffs[base + 1] = -1.0
		coeffs[base + 2] = -1.0
		coeffs[base + 3] = 1.0
		for i := 0; i < loads.len; i++ {
			coeffs[base + 5 + i] = -1.0
		}
		eff_gen := if constraints.use_conservative_generation {
			forecast.generation_kw[t] * (1.0 - forecast.generation_uncertainty_rel[t])
		} else {
			forecast.generation_kw[t]
		}
		_ = prob.add_constraint(coeffs, .eq, -eff_gen) or {
			errors.destroy_error(err)
			return errors.new_literal(err_solver_failed, .internal, 'failed to add power balance constraint')
		}

		for k := 0; k < n_vars; k++ {
			coeffs[k] = 0.0
		}
		coeffs[base + 4] = 1.0
		if t > 0 {
			coeffs[(t - 1) * vars_per_step + 4] = -1.0
		}
		coeffs[base + 2] = -(storage.charge_efficiency * dt_h)
		coeffs[base + 3] = dt_h / storage.discharge_efficiency
		soc_rhs := if t == 0 { storage.soc_kwh } else { 0.0 }
		_ = prob.add_constraint(coeffs, .eq, soc_rhs) or {
			errors.destroy_error(err)
			return errors.new_literal(err_solver_failed, .internal, 'failed to add storage constraint')
		}
	}

	for i := 0; i < loads.len; i++ {
		if loads[i].kind == .inflexible_base {
			continue
		}
		for k := 0; k < n_vars; k++ {
			coeffs[k] = 0.0
		}
		for t := 0; t < t_count; t++ {
			coeffs[t * vars_per_step + 5 + i] = dt_h
		}
		ckind := if loads[i].kind == .flexible_shiftable {
			optimize.ConstraintKind.eq
		} else {
			optimize.ConstraintKind.ge
		}
		_ = prob.add_constraint(coeffs, ckind, loads[i].required_kwh) or {
			errors.destroy_error(err)
			return errors.new_literal(err_solver_failed, .internal, 'failed to add load energy constraint')
		}
	}

	solver_cfg := optimize.strict_lp_config(constraints.max_lp_iterations) or {
		errors.destroy_error(err)
		return errors.new_literal(err_solver_failed, .internal, 'failed to build LP solver config')
	}
	solver := optimize.new_solver(solver_cfg) or {
		errors.destroy_error(err)
		return errors.new_literal(err_solver_failed, .internal, 'failed to initialize LP solver')
	}
	mut sol := solver.solve(ctx, &prob) or {
		errors.destroy_error(err)
		return errors.new_literal(err_solver_failed, .internal, 'LP solver execution failed')
	}
	defer {
		sol.destroy()
	}
	match sol.status() {
		.optimal {}
		.infeasible {
			return errors.new_literal(err_infeasible, .conflict, 'grid dispatch LP is infeasible')
		}
		.canceled {
			return errors.new_literal(err_canceled, .canceled, 'grid dispatch LP canceled')
		}
		.time_limit {
			return errors.new_literal(err_deadline_exceeded, .timeout, 'grid dispatch LP deadline exceeded')
		}
		else {
			return errors.new_literal(err_solver_failed, .internal, 'grid dispatch LP did not reach optimality')
		}
	}

	site_scope_tag := energy.new_tag(constraints.site_scope) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid site_scope tag')
	}

	mut intervals := []DispatchInterval{cap: t_count}
	mut load_allocations := []LoadAllocation{cap: t_count * loads.len}
	unsafe {
		intervals.flags.set(.noslices)
		load_allocations.flags.set(.noslices)
	}
	mut ok := false
	defer {
		if !ok {
			unsafe {
				intervals.free()
				load_allocations.free()
			}
		}
	}

	mut total_cost := 0.0
	mut total_carbon := 0.0
	mut max_res := 0.0
	for t := 0; t < t_count; t++ {
		base := t * vars_per_step
		imp := sol.value_at(base + 0) or {
			return errors.new_literal(err_solver_failed, .internal, 'missing import primal')
		}
		exp := sol.value_at(base + 1) or {
			return errors.new_literal(err_solver_failed, .internal, 'missing export primal')
		}
		chg := sol.value_at(base + 2) or {
			return errors.new_literal(err_solver_failed, .internal, 'missing charge primal')
		}
		dis := sol.value_at(base + 3) or {
			return errors.new_literal(err_solver_failed, .internal, 'missing discharge primal')
		}
		if chg > 1e-6 && dis > 1e-6 {
			return errors.new_literal(err_infeasible, .conflict, 'non-implementable simultaneous charge and discharge')
		}
		soc_end := sol.value_at(base + 4) or {
			return errors.new_literal(err_solver_failed, .internal, 'missing soc primal')
		}
		mut total_load_kw := 0.0
		for i := 0; i < loads.len; i++ {
			ld_kw := sol.value_at(base + 5 + i) or {
				return errors.new_literal(err_solver_failed, .internal, 'missing load primal')
			}
			total_load_kw += ld_kw
			load_allocations << LoadAllocation{
				load_id:  loads[i].id
				step:     t
				power_kw: ld_kw
			}
		}
		net_grid_kw := if constraints.sign_convention == .positive_import_from_grid {
			imp - exp
		} else {
			exp - imp
		}
		interval_cost := (imp * tariff.import_prices[t] - exp * tariff.export_prices[t]) * dt_h
		interval_carbon := imp * dt_h * forecast.carbon_gco2e_per_kwh[t]
		if !math.is_finite(net_grid_kw) || !math.is_finite(soc_end)
			|| !math.is_finite(interval_cost) || !math.is_finite(interval_carbon) {
			return errors.new_literal(err_solver_failed, .internal, 'non-finite dispatch interval values')
		}
		eff_gen := if constraints.use_conservative_generation {
			forecast.generation_kw[t] * (1.0 - forecast.generation_uncertainty_rel[t])
		} else {
			forecast.generation_kw[t]
		}
		res := math.abs(imp - exp + eff_gen + dis - chg - total_load_kw)
		if res > max_res {
			max_res = res
		}
		total_cost += interval_cost
		total_carbon += interval_carbon
		intervals << DispatchInterval{
			step:                  t
			grid_import_kw:        imp
			grid_export_kw:        exp
			net_grid_kw:           net_grid_kw
			charge_kw:             chg
			discharge_kw:          dis
			total_load_kw:         total_load_kw
			soc_end_kwh:           soc_end
			interval_cost:         interval_cost
			interval_carbon_gco2e: interval_carbon
		}
	}

	if !math.is_finite(total_cost) || !math.is_finite(total_carbon) {
		return errors.new_literal(err_solver_failed, .internal, 'non-finite dispatch totals')
	}
	if max_res > 1e-5 || !math.is_finite(max_res) {
		return errors.new_literal(err_solver_failed, .internal, 'power balance residual exceeds tolerance')
	}

	plan_id := compute_plan_id(forecast.horizon_start, as_of, dt_sec, site_scope_tag,
		forecast.accounting_method, constraints.sign_convention, total_cost, total_carbon,
		intervals, load_allocations)
	ok = true
	return DispatchPlan{
		plan_id:                       plan_id
		site_scope_tag:                site_scope_tag
		accounting_method:             forecast.accounting_method
		sign_convention:               constraints.sign_convention
		horizon_start:                 forecast.horizon_start
		issued_at:                     as_of
		interval_sec:                  dt_sec
		total_cost:                    total_cost
		total_carbon_gco2e:            total_carbon
		max_power_balance_residual_kw: max_res
		is_simulated_only:             true
		intervals:                     intervals
		load_allocations:              load_allocations
		valid:                         true
	}
}

// authorize_dispatch evaluates authority identity, plan validity, target scope match,
// plan freshness as of as_of, and live capabilities.right_exec, returning a DispatchPermit
// WITHOUT executing any external actuation effect.
pub fn authorize_dispatch(auth &DispatchAuthority, plan &DispatchPlan, mut reg capabilities.CapabilityRegistry, tok capabilities.CapabilityToken, as_of clock.Timestamp) !DispatchPermit {
	if auth == unsafe { nil } || !auth.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized dispatch authority')
	}
	if plan == unsafe { nil } || !plan.is_valid() || !as_of.is_valid() {
		return errors.new_literal(err_invalid_input, .invalid_input, 'invalid dispatch plan or as_of timestamp')
	}
	if u64(voidptr(reg)) != auth.authority_id || !reg.is_valid() {
		return errors.new_literal(err_unauthorized, .conflict, 'dispatch authority registry mismatch')
	}
	if !plan.site_scope_tag.equals(auth.site_scope_tag) {
		return errors.new_literal(err_unauthorized, .conflict, 'dispatch plan site_scope mismatch')
	}
	fresh := check_timestamp_within_age(plan.issued_at, as_of, auth.max_plan_age_sec)!
	if !fresh {
		return errors.new_literal(err_stale_plan, .unavailable, 'dispatch plan is stale')
	}
	reg.check(tok, capabilities.right_exec, auth.site_scope) or {
		errors.destroy_error(err)
		return errors.new_literal(err_unauthorized, .conflict, 'dispatch capability check failed')
	}
	return DispatchPermit{
		instance_id:    auth.instance_id
		authority_id:   auth.authority_id
		plan_id:        plan.plan_id
		site_scope_tag: auth.site_scope_tag
		authorized_at:  as_of
		token:          tok
		valid:          true
	}
}

// run_dispatch verifies permit binding, timestamp ordering, plan freshness, live capability
// authority, and single-use consumption as of as_of before invoking auth's construction-bound actuate_fn.
pub fn run_dispatch(mut auth DispatchAuthority, plan &DispatchPlan, permit DispatchPermit, mut reg capabilities.CapabilityRegistry, as_of clock.Timestamp) !DispatchReceipt {
	if !auth.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized dispatch authority')
	}
	if plan == unsafe { nil } || !plan.is_valid() || !permit.is_valid() || !as_of.is_valid() {
		return errors.new_literal(err_invalid_input, .invalid_input, 'invalid dispatch plan, permit, or as_of timestamp')
	}
	if permit.instance_id != auth.instance_id || permit.authority_id != auth.authority_id
		|| permit.plan_id != plan.plan_id || !permit.site_scope_tag.equals(auth.site_scope_tag)
		|| !plan.site_scope_tag.equals(auth.site_scope_tag) {
		return errors.new_literal(err_unauthorized, .conflict, 'dispatch permit binding mismatch')
	}
	if is_timestamp_after(permit.authorized_at, as_of) {
		return errors.new_literal(err_future_timestamp, .invalid_input, 'as_of precedes permit authorization timestamp')
	}
	fresh := check_timestamp_within_age(plan.issued_at, as_of, auth.max_plan_age_sec)!
	if !fresh {
		return errors.new_literal(err_stale_plan, .unavailable, 'dispatch plan is stale')
	}
	if u64(voidptr(reg)) != auth.authority_id || !reg.is_valid() {
		return errors.new_literal(err_unauthorized, .conflict, 'dispatch authority registry mismatch')
	}
	reg.check(permit.token, capabilities.right_exec, auth.site_scope) or {
		errors.destroy_error(err)
		return errors.new_literal(err_unauthorized, .conflict, 'dispatch capability check failed')
	}
	for executed_id in auth.executed_plan_ids {
		if executed_id == plan.plan_id {
			return errors.new_literal(err_unauthorized, .conflict, 'dispatch plan already executed')
		}
	}
	if auth.executed_plan_ids.len >= max_executed_plans {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'dispatch authority executed plan history full')
	}
	auth.executed_plan_ids << plan.plan_id
	ref_id := auth.actuate_fn(plan, auth.user_data) or {
		errors.destroy_error(err)
		return errors.new_literal(err_actuation_failed, .unavailable, 'grid dispatch actuation failed')
	}
	return DispatchReceipt{
		actuation_ref:        ref_id
		interval_count:       plan.len()
		total_cost:           plan.total_cost
		authorized_scope_tag: auth.site_scope_tag
	}
}
