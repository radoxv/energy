// Module carbon implements V6 surface energy.carbon: grid carbon intensity
// freshness checks (separating future skew from stale data), operational
// emissions (kWh * gCO2e/kWh), per-method embodied hardware allocation,
// Green Software Foundation SCI ((E * I + M) / R), and streaming intensity
// statistics via kernels.stats.Moments.
// All public output structs are zero-heap value types using inline energy.Tag;
// string fields appear only on borrowed config/input structs.
module carbon

import base.clock
import base.errors
import energy
import kernels
import kernels.stats
import kernels.units
import math

// Local stable error codes for module energy.carbon (170300..170399).
pub const err_invalid_config = 170301
pub const err_uninitialized = 170302
pub const err_invalid_input = 170303
pub const err_nan_or_inf = 170304
pub const err_invalid_window = 170305
pub const err_stale_intensity = 170306
pub const err_invalid_functional_unit = 170307
pub const err_region_mismatch = 170308
pub const err_method_mismatch = 170309
pub const err_empty_samples = 170310
pub const err_overflow = 170311
pub const err_future_timestamp = 170312
pub const err_not_implemented = 170399

// AccountingMethod distinguishes location-based, market-based residual, and
// marginal carbon intensity factors. Zero value .unset fails closed.
pub enum AccountingMethod {
	unset
	location_based
	market_based_residual
	marginal
}

// BoundaryKind classifies the geographic or organizational scope of a Region.
// Zero value .unset fails closed.
pub enum BoundaryKind {
	unset
	grid_zone
	country
	datacenter
	microgrid
}

// AllocationMethod selects how hardware embodied emissions are allocated to a workload.
// Zero value .unset fails closed.
pub enum AllocationMethod {
	unset
	time_share
	resource_share
	time_and_resource_share
}

// FreshnessPolicy controls whether stale (old) grid carbon intensity factors are rejected.
// Future-dated observations (observed_at > as_of) are always rejected with err_future_timestamp.
// Zero value .unset fails closed.
pub enum FreshnessPolicy {
	unset
	require_fresh
	allow_stale
}

// Region identifies a geographic or grid carbon accounting boundary (borrowed input config).
pub struct Region {
pub:
	code          string
	boundary_kind BoundaryKind
}

// validate verifies Region code (2..32 printable ASCII chars) and explicit boundary_kind.
pub fn (r Region) validate() ! {
	if r.boundary_kind == .unset {
		return errors.new_literal(err_invalid_input, .invalid_input, 'region boundary_kind must be set')
	}
	if r.code.len < 2 || r.code.len > energy.max_tag_len {
		return errors.new_literal(err_invalid_input, .invalid_input, 'region code length must be 2..32')
	}
	_ = energy.new_tag(r.code) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_input, .invalid_input, 'region code contains invalid characters')
	}
}

// ordered_timestamp_diff_seconds computes (end - start) in seconds without signed i64 overflow.
// Precondition: end is strictly after start.
fn ordered_timestamp_diff_seconds(start clock.Timestamp, end clock.Timestamp) f64 {
	mut sec_diff := u64(end.unix_seconds()) - u64(start.unix_seconds())
	mut nsec_diff := i64(end.nanoseconds()) - i64(start.nanoseconds())
	if nsec_diff < 0 {
		sec_diff -= u64(1)
		nsec_diff += 1_000_000_000
	}
	return f64(sec_diff) + f64(nsec_diff) * 1e-9
}

// TimeWindow represents a half-open [start, end) civil/UTC time interval preserving
// original RFC3339 offsets from base.clock.Timestamp. Zero value fails closed.
pub struct TimeWindow {
pub:
	start clock.Timestamp
	end   clock.Timestamp
mut:
	valid bool
}

// new_time_window constructs a validated TimeWindow requiring end strictly after start.
pub fn new_time_window(start clock.Timestamp, end clock.Timestamp) !TimeWindow {
	if !start.is_valid() || !end.is_valid() {
		return errors.new_literal(err_invalid_window, .invalid_input, 'invalid time window timestamps')
	}
	if end.unix_seconds() < start.unix_seconds()
		|| (end.unix_seconds() == start.unix_seconds() && end.nanoseconds() <= start.nanoseconds()) {
		return errors.new_literal(err_invalid_window, .invalid_input, 'time window end must be strictly after start')
	}
	return TimeWindow{
		start: start
		end:   end
		valid: true
	}
}

// is_valid reports whether w is a validated TimeWindow.
pub fn (w TimeWindow) is_valid() bool {
	return w.valid && w.start.is_valid() && w.end.is_valid()
}

// duration_seconds returns the positive length of w in seconds using overflow-safe arithmetic.
pub fn (w TimeWindow) duration_seconds() !f64 {
	if !w.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized time window')
	}
	return ordered_timestamp_diff_seconds(w.start, w.end)
}

// IntensityConfig configures a grid carbon Intensity observation.
pub struct IntensityConfig {
pub:
	gco2e_per_kwh   f64
	uncertainty_rel f64
	region          Region
	window          TimeWindow
	method          AccountingMethod
	source_tag      string
	max_age_sec     i64
	observed_at     clock.Timestamp
}

// validate verifies all IntensityConfig fields fail-closed.
pub fn (c IntensityConfig) validate() ! {
	if !math.is_finite(c.gco2e_per_kwh) || !math.is_finite(c.uncertainty_rel) {
		return errors.new_literal(err_nan_or_inf, .invalid_input, 'intensity values must be finite')
	}
	if c.gco2e_per_kwh < 0.0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'gco2e_per_kwh must be >= 0')
	}
	if c.uncertainty_rel < 0.0 || c.uncertainty_rel > 1.0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'uncertainty_rel must be in [0, 1]')
	}
	c.region.validate()!
	if !c.window.is_valid() {
		return errors.new_literal(err_invalid_window, .invalid_input, 'invalid intensity window')
	}
	if c.method == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'accounting method must be set')
	}
	_ = energy.new_tag(c.source_tag) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid intensity source_tag')
	}
	if c.max_age_sec <= 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'max_age_sec must be > 0')
	}
	if !c.observed_at.is_valid() {
		return errors.new_literal(err_invalid_config, .invalid_input, 'observed_at must be a valid timestamp')
	}
}

// Intensity is a validated zero-heap grid carbon intensity observation (gCO2e/kWh).
pub struct Intensity {
pub:
	gco2e_per_kwh   f64
	uncertainty_rel f64
	boundary_kind   BoundaryKind
	window          TimeWindow
	method          AccountingMethod
	max_age_sec     i64
	observed_at     clock.Timestamp
mut:
	reg_tag energy.Tag
	src_tag energy.Tag
	valid   bool
}

// new_intensity constructs a validated zero-heap Intensity value.
pub fn new_intensity(cfg IntensityConfig) !Intensity {
	cfg.validate()!
	return Intensity{
		gco2e_per_kwh:   if cfg.gco2e_per_kwh == 0.0 { 0.0 } else { cfg.gco2e_per_kwh }
		uncertainty_rel: if cfg.uncertainty_rel == 0.0 { 0.0 } else { cfg.uncertainty_rel }
		boundary_kind:   cfg.region.boundary_kind
		window:          cfg.window
		method:          cfg.method
		max_age_sec:     cfg.max_age_sec
		observed_at:     cfg.observed_at
		reg_tag:         energy.new_tag(cfg.region.code)!
		src_tag:         energy.new_tag(cfg.source_tag)!
		valid:           true
	}
}

// is_valid reports whether i was constructed via new_intensity.
pub fn (i Intensity) is_valid() bool {
	return i.valid && i.method != .unset && !i.reg_tag.is_empty() && !i.src_tag.is_empty()
}

// region_tag returns the inline zero-heap Region code tag.
pub fn (i Intensity) region_tag() energy.Tag {
	return i.reg_tag
}

// source_tag_value returns the inline zero-heap provenance source tag.
pub fn (i Intensity) source_tag_value() energy.Tag {
	return i.src_tag
}

// is_fresh reports whether i was observed within max_age_sec before as_of,
// failing with err_future_timestamp when observed_at is strictly after as_of.
pub fn (i Intensity) is_fresh(as_of clock.Timestamp) !bool {
	if !i.is_valid() || !as_of.is_valid() {
		return errors.new_literal(err_invalid_input, .invalid_input, 'invalid intensity or as_of timestamp')
	}
	if i.observed_at.unix_seconds() > as_of.unix_seconds()
		|| (i.observed_at.unix_seconds() == as_of.unix_seconds()
			&& i.observed_at.nanoseconds() > as_of.nanoseconds()) {
		return errors.new_literal(err_future_timestamp, .invalid_input, 'intensity observed_at is in the future relative to as_of')
	}
	mut sec_diff := u64(as_of.unix_seconds()) - u64(i.observed_at.unix_seconds())
	mut nsec_diff := i64(as_of.nanoseconds()) - i64(i.observed_at.nanoseconds())
	if nsec_diff < 0 {
		sec_diff -= u64(1)
		nsec_diff += 1_000_000_000
	}
	return sec_diff < u64(i.max_age_sec)
		|| (sec_diff == u64(i.max_age_sec) && nsec_diff == 0)
}

// OperationalEmissions holds calculated operational emissions (gCO2e) and uncertainty bounds.
pub struct OperationalEmissions {
pub:
	energy_kwh              f64
	intensity_gco2e_per_kwh f64
	gco2e                   f64
	lower_gco2e             f64
	upper_gco2e             f64
	method                  AccountingMethod
	region_tag              energy.Tag
}

// to_grams_quantity converts operational emissions to a kernels.units.Quantity in grams.
pub fn (o OperationalEmissions) to_grams_quantity() !units.Quantity {
	if o.method == .unset || o.region_tag.is_empty() || !math.is_finite(o.gco2e)
		|| o.gco2e < 0.0 {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized operational emissions')
	}
	return units.new_quantity(o.gco2e, units.unit_gram())
}

// to_kilograms_quantity converts operational emissions to a kernels.units.Quantity in kilograms.
pub fn (o OperationalEmissions) to_kilograms_quantity() !units.Quantity {
	if o.method == .unset || o.region_tag.is_empty() || !math.is_finite(o.gco2e)
		|| o.gco2e < 0.0 {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized operational emissions')
	}
	return units.new_quantity(o.gco2e / 1000.0, units.unit_kilogram())
}

// EmbodiedSpec specifies total hardware embodied emissions (TE), expected lifespan (EL),
// active duration (Ti), reserved resource share (RS), allocation method, and assumptions tag.
// Active parameters are strictly checked per method so ignored contradictory inputs fail closed:
// - .time_share: requires EL > 0, 0 <= Ti <= EL, and reserved_resource_share == 1.0 (M = TE * Ti / EL).
// - .resource_share: requires 0 < RS <= 1.0, active_duration_sec == 0, expected_lifespan_sec == 0 (M = TE * RS).
// - .time_and_resource_share: requires EL > 0, 0 <= Ti <= EL, 0 < RS <= 1.0 (M = TE * (Ti / EL) * RS).
pub struct EmbodiedSpec {
pub:
	total_embodied_gco2e    f64
	expected_lifespan_sec   f64
	active_duration_sec     f64
	reserved_resource_share f64
	method                  AllocationMethod
	assumptions_tag         string
}

// validate checks every EmbodiedSpec invariant per AllocationMethod fail-closed.
pub fn (e EmbodiedSpec) validate() ! {
	if !math.is_finite(e.total_embodied_gco2e) || !math.is_finite(e.expected_lifespan_sec)
		|| !math.is_finite(e.active_duration_sec) || !math.is_finite(e.reserved_resource_share) {
		return errors.new_literal(err_nan_or_inf, .invalid_input, 'embodied spec values must be finite')
	}
	if e.total_embodied_gco2e < 0.0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'total_embodied_gco2e must be >= 0')
	}
	match e.method {
		.unset {
			return errors.new_literal(err_invalid_input, .invalid_input, 'allocation method must be set')
		}
		.time_share {
			if e.expected_lifespan_sec <= 0.0 || e.active_duration_sec < 0.0
				|| e.active_duration_sec > e.expected_lifespan_sec {
				return errors.new_literal(err_invalid_input, .invalid_input, 'time_share requires EL > 0 and 0 <= Ti <= EL')
			}
			if e.reserved_resource_share != 1.0 {
				return errors.new_literal(err_invalid_input, .invalid_input, 'time_share requires reserved_resource_share == 1.0')
			}
		}
		.resource_share {
			if e.expected_lifespan_sec != 0.0 || e.active_duration_sec != 0.0 {
				return errors.new_literal(err_invalid_input, .invalid_input, 'resource_share requires lifespan and active duration == 0')
			}
			if e.reserved_resource_share <= 0.0 || e.reserved_resource_share > 1.0 {
				return errors.new_literal(err_invalid_input, .invalid_input, 'resource_share requires RS in (0, 1]')
			}
		}
		.time_and_resource_share {
			if e.expected_lifespan_sec <= 0.0 || e.active_duration_sec < 0.0
				|| e.active_duration_sec > e.expected_lifespan_sec {
				return errors.new_literal(err_invalid_input, .invalid_input, 'time_and_resource_share requires EL > 0 and 0 <= Ti <= EL')
			}
			if e.reserved_resource_share <= 0.0 || e.reserved_resource_share > 1.0 {
				return errors.new_literal(err_invalid_input, .invalid_input, 'time_and_resource_share requires RS in (0, 1]')
			}
		}
	}
	_ = energy.new_tag(e.assumptions_tag) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_input, .invalid_input, 'invalid assumptions_tag')
	}
}

// EmbodiedAllocation holds the allocated embodied emissions (gCO2e) and ratios.
pub struct EmbodiedAllocation {
pub:
	gco2e           f64
	time_ratio      f64
	resource_share  f64
	method          AllocationMethod
	assumptions_tag energy.Tag
}

// SciConfig configures a Green Software Foundation SCI calculation.
// Embodied inclusion is controlled solely by the embodied ?EmbodiedSpec parameter of compute_sci.
pub struct SciConfig {
pub:
	functional_unit_count f64
	functional_unit_label string
	freshness_policy      FreshnessPolicy
}

// validate verifies SciConfig fail-closed, requiring strictly positive functional_unit_count.
pub fn (c SciConfig) validate() ! {
	if !math.is_finite(c.functional_unit_count) || c.functional_unit_count <= 0.0 {
		return errors.new_literal(err_invalid_functional_unit, .invalid_input, 'functional_unit_count must be finite and > 0')
	}
	_ = energy.new_tag(c.functional_unit_label) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid functional_unit_label')
	}
	if c.freshness_policy == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'freshness_policy must be set')
	}
}

// SciReport holds operational, optional embodied, total emissions, and SCI per functional unit.
// is_audited_ghg_inventory is always false (deterministic calculation, not a regulatory audit).
pub struct SciReport {
pub:
	operational              OperationalEmissions
	embodied                 EmbodiedAllocation
	has_embodied             bool
	total_gco2e              f64
	sci_gco2e_per_unit       f64
	sci_lower_gco2e_per_unit f64
	sci_upper_gco2e_per_unit f64
	functional_unit_count    f64
	functional_unit_tag      energy.Tag
	is_audited_ghg_inventory bool
}

// IntensityStats holds streaming moments over compatible carbon Intensity observations.
pub struct IntensityStats {
pub:
	count                 u64
	mean_gco2e_per_kwh    f64
	min_gco2e_per_kwh     f64
	max_gco2e_per_kwh     f64
	std_dev_gco2e_per_kwh f64
	region_tag            energy.Tag
	method                AccountingMethod
}

fn scaled_mul_div(a f64, b f64, d f64) f64 {
	ma, ea := math.frexp(a)
	mb, eb := math.frexp(b)
	md, ed := math.frexp(d)
	return math.ldexp((ma * mb) / md, ea + eb - ed)
}

fn scaled_mul3_div(a f64, b f64, c f64, d f64) f64 {
	ma, ea := math.frexp(a)
	mb, eb := math.frexp(b)
	mc, ec := math.frexp(c)
	md, ed := math.frexp(d)
	return math.ldexp(((ma * mb) / md) * mc, ea + eb + ec - ed)
}

// compute_operational calculates operational emissions E(kWh) * I(gCO2e/kWh) with freshness check.
pub fn compute_operational(usage energy.Energy, intensity Intensity, as_of clock.Timestamp, policy FreshnessPolicy) !OperationalEmissions {
	if !usage.is_valid() || !intensity.is_valid() || !as_of.is_valid() || policy == .unset {
		return errors.new_literal(err_invalid_input, .invalid_input, 'invalid operational emissions input')
	}
	fresh := intensity.is_fresh(as_of)!
	if policy == .require_fresh && !fresh {
		return errors.new_literal(err_stale_intensity, .unavailable, 'carbon intensity is stale')
	}
	e_j := usage.joules()
	e_kwh := usage.kwh()
	direct_gco2e := e_kwh * intensity.gco2e_per_kwh
	raw_gco2e := if e_j > 0.0 && intensity.gco2e_per_kwh > 0.0
		&& (e_kwh < 1e-307 || direct_gco2e < 1e-307) {
		scaled_mul_div(e_j, intensity.gco2e_per_kwh, energy.joules_per_kwh)
	} else {
		direct_gco2e
	}
	gco2e := if raw_gco2e == 0.0 { 0.0 } else { raw_gco2e }
	half_band := gco2e * intensity.uncertainty_rel
	lower := if gco2e > half_band { gco2e - half_band } else { 0.0 }
	upper := gco2e + half_band
	if !math.is_finite(e_kwh) || !math.is_finite(gco2e) || !math.is_finite(half_band)
		|| !math.is_finite(lower) || !math.is_finite(upper) {
		return errors.new_literal(err_overflow, .limit_exceeded, 'operational emissions overflow')
	}
	return OperationalEmissions{
		energy_kwh:              e_kwh
		intensity_gco2e_per_kwh: intensity.gco2e_per_kwh
		gco2e:                   gco2e
		lower_gco2e:             lower
		upper_gco2e:             upper
		method:                  intensity.method
		region_tag:              intensity.region_tag()
	}
}

// compute_embodied calculates allocated embodied emissions M from spec.
pub fn compute_embodied(spec EmbodiedSpec) !EmbodiedAllocation {
	spec.validate()!
	mut time_ratio := 0.0
	mut rs := 0.0
	mut m := 0.0
	match spec.method {
		.unset {
			return errors.new_literal(err_invalid_input, .invalid_input, 'allocation method must be set')
		}
		.time_share {
			time_ratio = spec.active_duration_sec / spec.expected_lifespan_sec
			rs = 1.0
			direct_m := spec.total_embodied_gco2e * time_ratio
			m = if spec.total_embodied_gco2e > 0.0 && spec.active_duration_sec > 0.0
				&& (time_ratio < 1e-307 || direct_m < 1e-307) {
				scaled_mul_div(spec.total_embodied_gco2e, spec.active_duration_sec, spec.expected_lifespan_sec)
			} else {
				direct_m
			}
		}
		.resource_share {
			time_ratio = 0.0
			rs = spec.reserved_resource_share
			m = spec.total_embodied_gco2e * rs
		}
		.time_and_resource_share {
			time_ratio = spec.active_duration_sec / spec.expected_lifespan_sec
			rs = spec.reserved_resource_share
			direct_m := spec.total_embodied_gco2e * time_ratio * rs
			m = if spec.total_embodied_gco2e > 0.0 && spec.active_duration_sec > 0.0
				&& (time_ratio < 1e-307 || direct_m < 1e-307) {
				scaled_mul3_div(spec.total_embodied_gco2e, spec.active_duration_sec, rs,
					spec.expected_lifespan_sec)
			} else {
				direct_m
			}
		}
	}
	if !math.is_finite(time_ratio) || !math.is_finite(rs) || !math.is_finite(m) {
		return errors.new_literal(err_overflow, .limit_exceeded, 'embodied allocation overflow')
	}
	tag := energy.new_tag(spec.assumptions_tag)!
	return EmbodiedAllocation{
		gco2e:           if m == 0.0 { 0.0 } else { m }
		time_ratio:      if time_ratio == 0.0 { 0.0 } else { time_ratio }
		resource_share:  rs
		method:          spec.method
		assumptions_tag: tag
	}
}

// compute_sci computes the GSF Software Carbon Intensity report ((E * I) + M) / R.
// embodied == none sets has_embodied = false and M = 0; otherwise spec is validated and included.
pub fn compute_sci(usage energy.Energy, intensity Intensity, embodied ?EmbodiedSpec, as_of clock.Timestamp, cfg SciConfig) !SciReport {
	cfg.validate()!
	op := compute_operational(usage, intensity, as_of, cfg.freshness_policy)!
	mut has_emb := false
	mut emb := EmbodiedAllocation{}
	if spec := embodied {
		emb = compute_embodied(spec)!
		has_emb = true
	}
	emb_val := if has_emb { emb.gco2e } else { 0.0 }
	total := op.gco2e + emb_val
	lower_total := op.lower_gco2e + emb_val
	upper_total := op.upper_gco2e + emb_val
	sci := total / cfg.functional_unit_count
	sci_lower := lower_total / cfg.functional_unit_count
	sci_upper := upper_total / cfg.functional_unit_count
	if !math.is_finite(total) || !math.is_finite(lower_total) || !math.is_finite(upper_total)
		|| !math.is_finite(sci) || !math.is_finite(sci_lower) || !math.is_finite(sci_upper) {
		return errors.new_literal(err_overflow, .limit_exceeded, 'sci calculation overflow')
	}
	fu_tag := energy.new_tag(cfg.functional_unit_label)!
	return SciReport{
		operational:              op
		embodied:                 emb
		has_embodied:             has_emb
		total_gco2e:              total
		sci_gco2e_per_unit:       sci
		sci_lower_gco2e_per_unit: sci_lower
		sci_upper_gco2e_per_unit: sci_upper
		functional_unit_count:    cfg.functional_unit_count
		functional_unit_tag:      fu_tag
		is_audited_ghg_inventory: false
	}
}

// aggregate_intensities computes streaming mean/min/max/std_dev over same-region,
// same-method Intensity samples via kernels.stats.Moments.
pub fn aggregate_intensities(samples []Intensity) !IntensityStats {
	if samples.len == 0 {
		return errors.new_literal(err_empty_samples, .invalid_input, 'samples must not be empty')
	}
	if !samples[0].is_valid() {
		return errors.new_literal(err_invalid_input, .invalid_input, 'invalid intensity sample')
	}
	ref_reg := samples[0].region_tag()
	ref_boundary := samples[0].boundary_kind
	ref_method := samples[0].method
	mut min_sample := samples[0].gco2e_per_kwh
	mut max_sample := samples[0].gco2e_per_kwh
	for s in samples {
		if !s.is_valid() {
			return errors.new_literal(err_invalid_input, .invalid_input, 'invalid intensity sample')
		}
		if !s.region_tag().equals(ref_reg) || s.boundary_kind != ref_boundary {
			return errors.new_literal(err_region_mismatch, .invalid_input, 'intensity sample region mismatch')
		}
		if s.method != ref_method {
			return errors.new_literal(err_method_mismatch, .invalid_input, 'intensity sample method mismatch')
		}
		if s.gco2e_per_kwh < min_sample {
			min_sample = s.gco2e_per_kwh
		}
		if s.gco2e_per_kwh > max_sample {
			max_sample = s.gco2e_per_kwh
		}
	}
	use_scale := max_sample > 1e140 || (max_sample > 0.0 && max_sample < 1e-140)
	scale := if use_scale { max_sample } else { 1.0 }
	mut mom := stats.new_moments(kernels.NanPolicy.reject)!
	for s in samples {
		v := if use_scale { s.gco2e_per_kwh / scale } else { s.gco2e_per_kwh }
		mom.add(v) or {
			errors.destroy_error(err)
			return errors.new_literal(err_overflow, .limit_exceeded, 'intensity aggregation moments overflow')
		}
	}
	raw_mean := mom.mean() or {
		errors.destroy_error(err)
		return errors.new_literal(err_overflow, .limit_exceeded, 'intensity aggregation mean overflow')
	}
	raw_sd := if mom.count() >= 2 {
		mom.std_dev(1) or {
			errors.destroy_error(err)
			return errors.new_literal(err_overflow, .limit_exceeded, 'intensity aggregation std_dev overflow')
		}
	} else {
		0.0
	}
	mean_v := if use_scale { raw_mean * scale } else { raw_mean }
	min_v := min_sample
	max_v := max_sample
	sd_v := if use_scale { raw_sd * scale } else { raw_sd }
	if !math.is_finite(mean_v) || !math.is_finite(min_v) || !math.is_finite(max_v)
		|| !math.is_finite(sd_v) {
		return errors.new_literal(err_overflow, .limit_exceeded, 'intensity aggregation non-finite statistic')
	}
	return IntensityStats{
		count:                 mom.count()
		mean_gco2e_per_kwh:    mean_v
		min_gco2e_per_kwh:     min_v
		max_gco2e_per_kwh:     max_v
		std_dev_gco2e_per_kwh: sd_v
		region_tag:            ref_reg
		method:                ref_method
	}
}
