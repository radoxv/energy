// Module schedule implements V6 surface energy.schedule: carbon-aware job
// scheduling carrying carbon.AccountingMethod and carbon.Region provenance,
// strict non-deferral of inflexible jobs, explicit stale-forecast fallback
// precedence, uncertainty-robust slot pricing, baseline savings thresholds,
// and bounded linalg.optimize LP batch energy allocation.
module schedule

import base.clock
import base.context as bctx
import base.errors
import energy
import energy.carbon
import math
import tasks.schedule as tsched

// Explicit upper bounds preventing unbounded LP tableau allocations in linalg.optimize.
pub const max_forecast_slots = 512
pub const max_batch_jobs = 64
pub const max_lp_variables = 2048
pub const max_lp_constraints = 2048

// Local stable error codes for module energy.schedule (170500..170599).
pub const err_invalid_config = 170501
pub const err_uninitialized = 170502
pub const err_invalid_input = 170503
pub const err_canceled = 170504
pub const err_deadline_exceeded = 170505
pub const err_stale_forecast = 170506
pub const err_infeasible = 170507
pub const err_limit_exceeded = 170508
pub const err_solver_failed = 170509
pub const err_invalid_forecast = 170510
pub const err_future_timestamp = 170511
pub const err_not_implemented = 170599

// FlexibilityKind declares whether a job may be deferred or split across slots.
// Zero value .unset fails closed; .inflexible_immediate is never deferred.
pub enum FlexibilityKind {
	unset
	inflexible_immediate
	deferrable_window
	interruptible_slots
}

// StaleForecastPolicy controls Planner behaviour when a Forecast is stale relative to as_of.
// Precedence: stale check runs before slot selection; under .fail_closed stale forecasts
// always fail with err_stale_forecast; future issued_at > as_of always fails with err_future_timestamp.
// Zero value .unset fails closed.
pub enum StaleForecastPolicy {
	unset
	fail_closed
	fallback_immediate
	fallback_baseline_slot
}

// UncertaintyPolicy controls how forecast intensity uncertainty enters slot pricing.
// Zero value .unset fails closed.
pub enum UncertaintyPolicy {
	unset
	expected_mean
	upper_confidence_robust
}

// FallbackReason explains why Planner selected the baseline/immediate slot.
pub enum FallbackReason {
	none
	stale_forecast
	below_min_savings
	inflexible_job
}

// ForecastSlot describes one half-open [start_sec, end_sec) carbon & tariff forecast slot.
pub struct ForecastSlot {
pub:
	start_sec             i64
	end_sec               i64
	gco2e_per_kwh         f64
	uncertainty_rel       f64
	price_per_kwh         f64
	has_price             bool
	available_capacity_kw f64
}

// validate verifies ForecastSlot ordering, non-negative finite rates, and uncertainty bounds.
pub fn (s ForecastSlot) validate() ! {
	if s.end_sec <= s.start_sec {
		return errors.new_literal(err_invalid_forecast, .invalid_input, 'forecast slot end_sec must be > start_sec')
	}
	if !math.is_finite(s.gco2e_per_kwh) || !math.is_finite(s.uncertainty_rel)
		|| !math.is_finite(s.available_capacity_kw) {
		return errors.new_literal(err_invalid_forecast, .invalid_input, 'forecast slot values must be finite')
	}
	if s.gco2e_per_kwh < 0.0 || s.uncertainty_rel < 0.0 || s.uncertainty_rel > 1.0
		|| s.available_capacity_kw < 0.0 {
		return errors.new_literal(err_invalid_forecast, .invalid_input, 'forecast slot values out of range')
	}
	if s.has_price && (!math.is_finite(s.price_per_kwh) || s.price_per_kwh < 0.0) {
		return errors.new_literal(err_invalid_forecast, .invalid_input, 'forecast slot price_per_kwh must be finite and >= 0')
	}
}

// ForecastConfig configures an owning Forecast with carbon.Region, carbon.AccountingMethod,
// provenance, freshness ceiling, fixed-offset TimezoneSpec, and sorted non-overlapping slots.
pub struct ForecastConfig {
pub:
	region            carbon.Region
	accounting_method carbon.AccountingMethod
	source_tag        string
	issued_at         clock.Timestamp
	max_age_sec       i64
	timezone          tsched.TimezoneSpec
	slots             []ForecastSlot
}

// validate verifies ForecastConfig provenance, carbon region & method, fixed-offset
// timezone bounds, freshness ceiling, and strictly ordered non-overlapping slots.
pub fn (c ForecastConfig) validate() ! {
	c.region.validate() or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_forecast, .invalid_input, 'invalid forecast carbon region')
	}
	if c.accounting_method == .unset {
		return errors.new_literal(err_invalid_forecast, .invalid_input, 'forecast accounting_method must be set')
	}
	_ = energy.new_tag(c.source_tag) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_forecast, .invalid_input, 'invalid forecast source_tag')
	}
	if !c.issued_at.is_valid() || c.max_age_sec <= 0 {
		return errors.new_literal(err_invalid_forecast, .invalid_input, 'invalid forecast issued_at or max_age_sec')
	}
	if c.timezone.dst_policy != .fixed_offset || c.timezone.transitions.len != 0
		|| c.timezone.offset_minutes < -720 || c.timezone.offset_minutes > 840 {
		return errors.new_literal(err_invalid_forecast, .invalid_input, 'forecast timezone must use fixed_offset in [-720, 840] with no DST transitions')
	}
	if c.slots.len == 0 || c.slots.len > max_forecast_slots {
		return errors.new_literal(err_invalid_forecast, .invalid_input, 'forecast slots count must be 1..max_forecast_slots')
	}
	for i := 0; i < c.slots.len; i++ {
		c.slots[i].validate()!
		if i > 0 && c.slots[i].start_sec < c.slots[i - 1].end_sec {
			return errors.new_literal(err_invalid_forecast, .invalid_input, 'forecast slots must be sorted and non-overlapping')
		}
	}
}

// Forecast owns a validated sequence of carbon/tariff ForecastSlots with explicit carbon provenance.
// Single owner; call destroy() idempotently under -gc none.
pub struct Forecast {
pub:
	region_tag        energy.Tag
	boundary_kind     carbon.BoundaryKind
	accounting_method carbon.AccountingMethod
	source_tag        energy.Tag
	issued_at         clock.Timestamp
	max_age_sec       i64
	dst_policy        tsched.DstPolicy
	offset_min        int
mut:
	slots []ForecastSlot
	valid bool
}

// new_forecast validates cfg and clones its slot slice into an owning Forecast.
pub fn new_forecast(cfg ForecastConfig) !Forecast {
	cfg.validate()!
	return errors.new_literal(err_not_implemented, .unsupported, 'not implemented')
}

// is_valid reports whether f is a live initialized Forecast.
pub fn (f &Forecast) is_valid() bool {
	return f.valid && f.slots.len > 0
}

// slot_count returns the number of ForecastSlots in f.
pub fn (f &Forecast) slot_count() int {
	return f.slots.len
}

// slot_at returns the ForecastSlot at index, or none if out of bounds.
pub fn (f &Forecast) slot_at(index int) ?ForecastSlot {
	if !f.valid || index < 0 || index >= f.slots.len {
		return none
	}
	return f.slots[index]
}

// is_fresh reports whether f was issued within max_age_sec before as_of,
// failing with err_future_timestamp when issued_at is strictly after as_of.
pub fn (f &Forecast) is_fresh(as_of clock.Timestamp) !bool {
	if !f.is_valid() || !as_of.is_valid() {
		return errors.new_literal(err_invalid_input, .invalid_input, 'invalid forecast or as_of timestamp')
	}
	return errors.new_literal(err_not_implemented, .unsupported, 'not implemented')
}

// destroy releases owned slot storage idempotently under -gc none.
pub fn (mut f Forecast) destroy() {
	if !f.valid {
		return
	}
	f.valid = false
	unsafe { f.slots.free() }
	f.slots = []ForecastSlot{}
}

// FlexibleJob declares a workload's flexibility class, execution window, deadline,
// energy/power bounds (power_kw is the peak required power; energy_kwh <= power_kw * duration_h),
// and deferral bound relative to earliest_start_sec.
pub struct FlexibleJob {
pub:
	job_id                 u64
	flexibility            FlexibilityKind
	earliest_start_sec     i64
	deadline_sec           i64
	duration_sec           i64
	energy_kwh             f64
	power_kw               f64
	min_quality_score      f64
	baseline_quality_score f64
	max_deferral_sec       i64
}

// validate checks every FlexibleJob deadline (overflow-safe unsigned span), energy/power
// consistency, and quality invariant fail-closed.
pub fn (j FlexibleJob) validate() ! {
	if j.job_id == 0 || j.flexibility == .unset {
		return errors.new_literal(err_invalid_input, .invalid_input, 'job_id and flexibility must be set')
	}
	if j.duration_sec <= 0 || j.deadline_sec <= j.earliest_start_sec {
		return errors.new_literal(err_invalid_input, .invalid_input, 'invalid job duration or deadline ordering')
	}
	span_sec := u64(j.deadline_sec) - u64(j.earliest_start_sec)
	if span_sec < u64(j.duration_sec) {
		return errors.new_literal(err_invalid_input, .invalid_input, 'job window shorter than duration_sec')
	}
	if j.max_deferral_sec < 0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'max_deferral_sec must be >= 0')
	}
	if !math.is_finite(j.energy_kwh) || !math.is_finite(j.power_kw) || j.energy_kwh <= 0.0
		|| j.power_kw <= 0.0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'job energy_kwh and power_kw must be finite and > 0')
	}
	max_energy_kwh := j.power_kw * (f64(j.duration_sec) / 3600.0)
	if !math.is_finite(max_energy_kwh) || j.energy_kwh > max_energy_kwh + 1e-9 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'job energy_kwh exceeds power_kw * duration')
	}
	if !math.is_finite(j.min_quality_score) || !math.is_finite(j.baseline_quality_score)
		|| j.min_quality_score < 0.0 || j.min_quality_score > 1.0
		|| j.baseline_quality_score < j.min_quality_score || j.baseline_quality_score > 1.0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'invalid job quality scores')
	}
}

// CostModel weights carbon emissions, tariff cost, deferral delay, quality delta,
// and forecast uncertainty pricing.
pub struct CostModel {
pub:
	carbon_weight             f64
	energy_cost_weight        f64
	deferral_penalty_per_hour f64
	quality_penalty_weight    f64
	uncertainty_policy        UncertaintyPolicy
}

// validate verifies CostModel weights and explicit uncertainty_policy fail-closed.
pub fn (c CostModel) validate() ! {
	if !math.is_finite(c.carbon_weight) || !math.is_finite(c.energy_cost_weight)
		|| !math.is_finite(c.deferral_penalty_per_hour)
		|| !math.is_finite(c.quality_penalty_weight) {
		return errors.new_literal(err_invalid_config, .invalid_input, 'cost model weights must be finite')
	}
	if c.carbon_weight < 0.0 || c.energy_cost_weight < 0.0 || c.deferral_penalty_per_hour < 0.0
		|| c.quality_penalty_weight < 0.0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'cost model weights must be >= 0')
	}
	if c.carbon_weight == 0.0 && c.energy_cost_weight == 0.0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'at least one of carbon_weight or energy_cost_weight must be > 0')
	}
	if c.uncertainty_policy == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'uncertainty_policy must be set')
	}
}

// SchedulePolicy controls stale-forecast fallback, slot caps, minimum savings ratio,
// and LP solver iteration ceiling.
pub struct SchedulePolicy {
pub:
	stale_policy      StaleForecastPolicy
	max_slots         int
	min_savings_ratio f64
	max_lp_iterations int
}

// validate verifies SchedulePolicy invariants fail-closed.
pub fn (p SchedulePolicy) validate() ! {
	if p.stale_policy == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'stale_policy must be set')
	}
	if p.max_slots <= 0 || p.max_slots > max_forecast_slots {
		return errors.new_literal(err_invalid_config, .invalid_input, 'max_slots must be 1..max_forecast_slots')
	}
	if !math.is_finite(p.min_savings_ratio) || p.min_savings_ratio < 0.0
		|| p.min_savings_ratio >= 1.0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'min_savings_ratio must be in [0, 1)')
	}
	if p.max_lp_iterations <= 0 || p.max_lp_iterations > 100_000 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'max_lp_iterations must be 1..100000')
	}
}

// ScheduleDecision records the chosen slot, carbon accounting method, baseline comparison,
// savings, and fallback state.
pub struct ScheduleDecision {
pub:
	job_id                u64
	accounting_method     carbon.AccountingMethod
	chosen_start_sec      i64
	chosen_end_sec        i64
	baseline_start_sec    i64
	chosen_carbon_gco2e   f64
	baseline_carbon_gco2e f64
	carbon_savings_gco2e  f64
	chosen_cost           f64
	baseline_cost         f64
	used_fallback         bool
	fallback_reason       FallbackReason
	feasible              bool
}

// SlotAllocation records one interruptible job's LP-allocated energy and average power in one slot.
pub struct SlotAllocation {
pub:
	job_id     u64
	slot_index int
	energy_kwh f64
	power_kw   f64
}

// BatchSchedule owns LP slot allocations across a batch of .interruptible_slots jobs.
// Single owner; call destroy() idempotently under -gc none.
pub struct BatchSchedule {
pub:
	accounting_method             carbon.AccountingMethod
	total_carbon_gco2e            f64
	total_cost                    f64
	max_conservation_residual_kwh f64
mut:
	allocations []SlotAllocation
	valid       bool
}

// is_valid reports whether bs is a live initialized BatchSchedule.
pub fn (bs &BatchSchedule) is_valid() bool {
	return bs.valid
}

// allocation_count returns the number of SlotAllocations in bs.
pub fn (bs &BatchSchedule) allocation_count() int {
	return bs.allocations.len
}

// allocation_at returns the SlotAllocation at index, or none if out of bounds.
pub fn (bs &BatchSchedule) allocation_at(index int) ?SlotAllocation {
	if !bs.valid || index < 0 || index >= bs.allocations.len {
		return none
	}
	return bs.allocations[index]
}

// destroy releases owned allocation storage idempotently under -gc none.
pub fn (mut bs BatchSchedule) destroy() {
	if !bs.valid {
		return
	}
	bs.valid = false
	unsafe { bs.allocations.free() }
	bs.allocations = []SlotAllocation{}
}

// Planner selects carbon-aware execution windows under explicit CostModel and SchedulePolicy.
pub struct Planner {
	cost   CostModel
	policy SchedulePolicy
	valid  bool
}

// new_planner constructs a validated Planner.
pub fn new_planner(cost CostModel, policy SchedulePolicy) !Planner {
	cost.validate()!
	policy.validate()!
	return Planner{
		cost:   cost
		policy: policy
		valid:  true
	}
}

// is_valid reports whether p was constructed via new_planner.
pub fn (p Planner) is_valid() bool {
	return p.valid
}

// choose selects a feasible execution window for job against forecast as of as_of.
// Stale forecast policy is evaluated first; .inflexible_immediate jobs are never deferred.
pub fn (p Planner) choose(ctx &bctx.Context, job FlexibleJob, forecast &Forecast, as_of clock.Timestamp) !ScheduleDecision {
	if !p.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized planner')
	}
	job.validate()!
	_ = ctx
	_ = forecast
	_ = as_of
	return errors.new_literal(err_not_implemented, .unsupported, 'not implemented')
}

// plan_batch_lp solves a bounded multi-job energy allocation LP via linalg.optimize.
// Requires every job to have flexibility == .interruptible_slots, unique job IDs, and
// problem size within max_lp_variables / max_lp_constraints.
pub fn plan_batch_lp(ctx &bctx.Context, planner Planner, jobs []FlexibleJob, forecast &Forecast, as_of clock.Timestamp) !BatchSchedule {
	if !planner.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized planner')
	}
	_ = ctx
	_ = jobs
	_ = forecast
	_ = as_of
	return errors.new_literal(err_not_implemented, .unsupported, 'not implemented')
}
