// Module schedule implements V6 surface energy.schedule: carbon-aware job
// scheduling carrying carbon.AccountingMethod and carbon.Region provenance,
// strict non-deferral of inflexible jobs, explicit stale-forecast fallback
// precedence, uncertainty-robust slot pricing, baseline savings thresholds,
// cumulative-integral binary-search window evaluation, bounded linalg.optimize
// LP batch energy allocation, and an opt-in specialized bipartite min-cost flow
// solver for divisible loads with linear or convex piecewise-linear tariffs.
module schedule

import base.clock
import base.context as bctx
import base.errors
import energy
import energy.carbon
import linalg.optimize
import math
import tasks.schedule as tsched

// Explicit upper bounds preventing unbounded allocations across forecast indexing
// and linalg.optimize LP tableaus.
pub const max_forecast_slots = 16_384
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
	region_tag := energy.new_tag(cfg.region.code)!
	source_tag := energy.new_tag(cfg.source_tag)!
	mut cloned := []ForecastSlot{cap: cfg.slots.len}
	unsafe { cloned.flags.set(.noslices) }
	for s in cfg.slots {
		cloned << s
	}
	return Forecast{
		region_tag:        region_tag
		boundary_kind:     cfg.region.boundary_kind
		accounting_method: cfg.accounting_method
		source_tag:        source_tag
		issued_at:         cfg.issued_at
		max_age_sec:       cfg.max_age_sec
		dst_policy:        cfg.timezone.dst_policy
		offset_min:        cfg.timezone.offset_minutes
		slots:             cloned
		valid:             true
	}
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
	if f.issued_at.unix_seconds() > as_of.unix_seconds()
		|| (f.issued_at.unix_seconds() == as_of.unix_seconds()
			&& f.issued_at.nanoseconds() > as_of.nanoseconds()) {
		return errors.new_literal(err_future_timestamp, .invalid_input, 'forecast issued_at is in the future relative to as_of')
	}
	mut sec_diff := u64(as_of.unix_seconds()) - u64(f.issued_at.unix_seconds())
	mut nsec_diff := i64(as_of.nanoseconds()) - i64(f.issued_at.nanoseconds())
	if nsec_diff < 0 {
		sec_diff -= u64(1)
		nsec_diff += 1_000_000_000
	}
	return sec_diff < u64(f.max_age_sec)
		|| (sec_diff == u64(f.max_age_sec) && nsec_diff == 0)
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
	tol := math.max(math.min(1e-9, max_energy_kwh * 1e-9), 8.0 * 2.220446049250313e-16 * max_energy_kwh)
	if !math.is_finite(max_energy_kwh)
		|| (j.energy_kwh > max_energy_kwh && (j.energy_kwh - max_energy_kwh) > tol) {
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

struct WindowEval {
	feasible   bool
	raw_carbon f64
	eff_carbon f64
	total_cost f64
}

fn check_schedule_ctx(ctx &bctx.Context) ! {
	if ctx == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'nil context')
	}
	ctx.check() or {
		code := errors.code_of(err)
		errors.destroy_error(err)
		if code == bctx.err_canceled {
			return errors.new_literal(err_canceled, .canceled, 'schedule operation canceled')
		}
		if code == bctx.err_deadline_exceeded {
			return errors.new_literal(err_deadline_exceeded, .timeout, 'schedule operation deadline exceeded')
		}
		if code == bctx.err_uninitialized {
			return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized context')
		}
		return errors.new_literal(err_invalid_input, .invalid_input, 'context check failed')
	}
}

fn compute_eff_deadline(job FlexibleJob) i64 {
	deadline_span := u64(job.deadline_sec) - u64(job.earliest_start_sec)
	defer_span := u64(job.max_deferral_sec) + u64(job.duration_sec)
	eff_span := if defer_span < deadline_span {
		defer_span
	} else {
		deadline_span
	}
	return i64(u64(job.earliest_start_sec) + eff_span)
}

fn compute_latest_start(job FlexibleJob) i64 {
	deadline_span := u64(job.deadline_sec) - u64(job.earliest_start_sec)
	max_start_deadline := deadline_span - u64(job.duration_sec)
	max_start_defer := u64(job.max_deferral_sec)
	span := if max_start_defer < max_start_deadline {
		max_start_defer
	} else {
		max_start_deadline
	}
	return i64(u64(job.earliest_start_sec) + span)
}

fn sort_i64_insertion(mut a []i64) {
	for i := 1; i < a.len; i++ {
		key := a[i]
		mut j := i - 1
		for j >= 0 && a[j] > key {
			a[j + 1] = a[j]
			j--
		}
		a[j + 1] = key
	}
}

fn sift_down_i64(mut a []i64, start int, limit int) {
	mut root := start
	for {
		left := root * 2 + 1
		if left >= limit {
			break
		}
		mut swap_idx := root
		if a[swap_idx] < a[left] {
			swap_idx = left
		}
		right := left + 1
		if right < limit && a[swap_idx] < a[right] {
			swap_idx = right
		}
		if swap_idx == root {
			break
		}
		tmp := a[root]
		a[root] = a[swap_idx]
		a[swap_idx] = tmp
		root = swap_idx
	}
}

fn sort_i64_asc(mut a []i64) {
	n := a.len
	if n <= 24 {
		sort_i64_insertion(mut a)
		return
	}
	mut start := (n - 2) / 2
	for {
		sift_down_i64(mut a, start, n)
		if start == 0 {
			break
		}
		start--
	}
	mut end := n - 1
	for end > 0 {
		tmp := a[end]
		a[end] = a[0]
		a[0] = tmp
		sift_down_i64(mut a, 0, end)
		end--
	}
}

fn effective_intensity(slot ForecastSlot, policy UncertaintyPolicy) f64 {
	return match policy {
		.expected_mean { slot.gco2e_per_kwh }
		.upper_confidence_robust { slot.gco2e_per_kwh * (1.0 + slot.uncertainty_rel) }
		.unset { slot.gco2e_per_kwh }
	}
}

// upper_bound_slot_end_gt returns the smallest index i in [start_lo..slots.len]
// such that slots[i].end_sec > t.
fn upper_bound_slot_end_gt(slots []ForecastSlot, start_lo int, t i64) int {
	mut lo := start_lo
	mut hi := slots.len
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if slots[mid].end_sec <= t {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo
}

// lower_bound_slot_end_ge returns the smallest index i in [start_lo..slots.len]
// such that slots[i].end_sec >= t.
fn lower_bound_slot_end_ge(slots []ForecastSlot, start_lo int, t i64) int {
	mut lo := start_lo
	mut hi := slots.len
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if slots[mid].end_sec < t {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo
}

fn evaluate_window_from(p Planner, job FlexibleJob, forecast &Forecast, start_sec i64, first int) !WindowEval {
	end_sec := i64(u64(start_sec) + u64(job.duration_sec))
	mut cursor := start_sec
	mut raw_carbon := 0.0
	mut eff_carbon := 0.0
	mut tariff_cost := 0.0
	for i := first; i < forecast.slots.len; i++ {
		slot := forecast.slots[i]
		if slot.start_sec > cursor {
			return WindowEval{
				feasible: false
			}
		}
		if p.cost.energy_cost_weight > 0.0 && !slot.has_price {
			return errors.new_literal(err_invalid_forecast, .invalid_input, 'forecast slot missing price_per_kwh for positive energy_cost_weight')
		}
		if slot.available_capacity_kw < job.power_kw {
			return WindowEval{
				feasible: false
			}
		}
		overlap_end := if slot.end_sec < end_sec { slot.end_sec } else { end_sec }
		dt_sec := u64(overlap_end) - u64(cursor)
		frac := f64(dt_sec) / f64(job.duration_sec)
		e_sub := job.energy_kwh * frac
		eff_i := effective_intensity(slot, p.cost.uncertainty_policy)
		raw_carbon += e_sub * slot.gco2e_per_kwh
		eff_carbon += e_sub * eff_i
		if slot.has_price {
			tariff_cost += e_sub * slot.price_per_kwh
		}
		cursor = overlap_end
		if cursor == end_sec {
			break
		}
	}
	if cursor < end_sec {
		return WindowEval{
			feasible: false
		}
	}
	defer_hours := f64(u64(start_sec) - u64(job.earliest_start_sec)) / 3600.0
	total_cost := p.cost.carbon_weight * eff_carbon + p.cost.energy_cost_weight * tariff_cost +
		p.cost.deferral_penalty_per_hour * defer_hours
	if !math.is_finite(raw_carbon) || !math.is_finite(eff_carbon)
		|| !math.is_finite(tariff_cost) || !math.is_finite(total_cost) {
		return errors.new_literal(err_invalid_input, .invalid_input, 'non-finite carbon or cost total in window evaluation')
	}
	return WindowEval{
		feasible:   true
		raw_carbon: raw_carbon
		eff_carbon: eff_carbon
		total_cost: total_cost
	}
}

fn evaluate_window(p Planner, job FlexibleJob, forecast &Forecast, start_sec i64) !WindowEval {
	latest_start := compute_latest_start(job)
	if start_sec < job.earliest_start_sec || start_sec > latest_start {
		return WindowEval{
			feasible: false
		}
	}
	first := upper_bound_slot_end_gt(forecast.slots, 0, start_sec)
	if first >= forecast.slots.len {
		return WindowEval{
			feasible: false
		}
	}
	return evaluate_window_from(p, job, forecast, start_sec, first)
}

struct SlotWindowMeta {
	next_gap    int
	next_miss   int
	next_low    int
	uniform_end int
mut:
	pref_w f64
}

struct NearWindowCandidate {
	cand     i64
	first    int
	last     int
	dt_first u64
	dt_last  u64
	cost_lb  f64
}

fn build_window_seg_tree(p Planner, job FlexibleJob, slots []ForecastSlot) []f64 {
	n := slots.len
	inv_dur := f64(job.duration_sec)
	mut tree := []f64{len: n * 2, init: 0.0}
	unsafe { tree.flags.set(.noslices) }
	for i := 0; i < n; i++ {
		s := slots[i]
		dt := u64(s.end_sec) - u64(s.start_sec)
		e_sub := job.energy_kwh * (f64(dt) / inv_dur)
		eff_c := e_sub * effective_intensity(s, p.cost.uncertainty_policy)
		tar_c := if s.has_price { e_sub * s.price_per_kwh } else { 0.0 }
		tree[n + i] = p.cost.carbon_weight * eff_c + p.cost.energy_cost_weight * tar_c
	}
	for i := n - 1; i > 0; i-- {
		tree[i] = tree[i * 2] + tree[i * 2 + 1]
	}
	return tree
}

fn query_window_seg_tree(tree []f64, n int, l int, r int) f64 {
	mut a := l + n
	mut b := r + n
	mut s := 0.0
	for a < b {
		if a % 2 == 1 {
			s += tree[a]
			a++
		}
		if b % 2 == 1 {
			b--
			s += tree[b]
		}
		a /= 2
		b /= 2
	}
	return s
}

// choose selects a feasible execution window for job against forecast as of as_of.
// Stale forecast policy is evaluated first; .inflexible_immediate jobs are never deferred.
// Uses O(S) prefix-sum integrals, first-impediment pointers (preserving exact gap ->
// missing-price -> capacity error precedence), O(log S) binary-search window edges,
// lazy segment-tree fallback on floating-point cancellation, and exact direct
// recomputation on near-optimal candidates for bit-exact ScheduleDecision parity.
pub fn (p Planner) choose(ctx &bctx.Context, job FlexibleJob, forecast &Forecast, as_of clock.Timestamp) !ScheduleDecision {
	if !p.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized planner')
	}
	job.validate()!
	check_schedule_ctx(ctx)!
	if forecast == unsafe { nil } || !forecast.is_valid() {
		return errors.new_literal(err_invalid_input, .invalid_input, 'invalid forecast')
	}
	if forecast.slot_count() > p.policy.max_slots {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'forecast slot_count exceeds max_slots')
	}
	fresh := forecast.is_fresh(as_of)!
	if !fresh {
		if p.policy.stale_policy == .fail_closed {
			return errors.new_literal(err_stale_forecast, .unavailable, 'forecast is stale')
		}
		return ScheduleDecision{
			job_id:                job.job_id
			accounting_method:     forecast.accounting_method
			chosen_start_sec:      job.earliest_start_sec
			chosen_end_sec:        i64(u64(job.earliest_start_sec) + u64(job.duration_sec))
			baseline_start_sec:    job.earliest_start_sec
			chosen_carbon_gco2e:   math.nan()
			baseline_carbon_gco2e: math.nan()
			carbon_savings_gco2e:  math.nan()
			chosen_cost:           math.nan()
			baseline_cost:         math.nan()
			used_fallback:         true
			fallback_reason:       .stale_forecast
			feasible:              false
		}
	}

	base_eval := evaluate_window(p, job, forecast, job.earliest_start_sec)!
	if job.flexibility == .inflexible_immediate {
		if !base_eval.feasible {
			return errors.new_literal(err_infeasible, .conflict, 'inflexible job baseline window is infeasible')
		}
		return ScheduleDecision{
			job_id:                job.job_id
			accounting_method:     forecast.accounting_method
			chosen_start_sec:      job.earliest_start_sec
			chosen_end_sec:        i64(u64(job.earliest_start_sec) + u64(job.duration_sec))
			baseline_start_sec:    job.earliest_start_sec
			chosen_carbon_gco2e:   base_eval.raw_carbon
			baseline_carbon_gco2e: base_eval.raw_carbon
			carbon_savings_gco2e:  0.0
			chosen_cost:           base_eval.total_cost
			baseline_cost:         base_eval.total_cost
			used_fallback:         false
			fallback_reason:       .inflexible_job
			feasible:              true
		}
	}

	n := forecast.slots.len
	latest_start := compute_latest_start(job)

	// Build single cache-compact array of impediment pointers, uniform runs, and prefix integrals.
	mut meta := []SlotWindowMeta{len: n + 1, init: SlotWindowMeta{
		next_gap:    n
		next_miss:   n
		next_low:    n
		uniform_end: n
		pref_w:      0.0
	}}
	unsafe { meta.flags.set(.noslices) }
	defer {
		unsafe { meta.free() }
	}

	need_price := p.cost.energy_cost_weight > 0.0
	for i := n - 1; i >= 0; i-- {
		s := forecast.slots[i]
		is_gap := i > 0 && s.start_sec > forecast.slots[i - 1].end_sec
		ng := if is_gap { i } else { meta[i + 1].next_gap }
		nm := if need_price && !s.has_price { i } else { meta[i + 1].next_miss }
		nl := if s.available_capacity_kw < job.power_kw { i } else { meta[i + 1].next_low }
		mut ue := i
		if i + 1 < n {
			nx := forecast.slots[i + 1]
			dt0 := u64(s.end_sec) - u64(s.start_sec)
			dt1 := u64(nx.end_sec) - u64(nx.start_sec)
			if s.end_sec == nx.start_sec && dt0 == dt1 && s.gco2e_per_kwh == nx.gco2e_per_kwh
				&& s.uncertainty_rel == nx.uncertainty_rel && s.has_price == nx.has_price
				&& (!s.has_price || s.price_per_kwh == nx.price_per_kwh) {
				ue = meta[i + 1].uniform_end
			}
		}
		meta[i] = SlotWindowMeta{
			next_gap:    ng
			next_miss:   nm
			next_low:    nl
			uniform_end: ue
			pref_w:      0.0
		}
	}

	inv_dur := f64(job.duration_sec)
	mut sum_eff_all := 0.0
	mut sum_tar_all := 0.0
	mut use_fast_integral := job.energy_kwh >= 1e-290
		&& (p.cost.carbon_weight == 0.0 || p.cost.carbon_weight >= 1e-290)
		&& (p.cost.energy_cost_weight == 0.0 || p.cost.energy_cost_weight >= 1e-290)
	mut running_w := 0.0
	for i := 0; i < n; i++ {
		s := forecast.slots[i]
		dt := u64(s.end_sec) - u64(s.start_sec)
		e_sub := job.energy_kwh * (f64(dt) / inv_dur)
		eff_c := e_sub * effective_intensity(s, p.cost.uncertainty_policy)
		tar_c := if s.has_price { e_sub * s.price_per_kwh } else { 0.0 }
		wc := p.cost.carbon_weight * eff_c + p.cost.energy_cost_weight * tar_c
		sum_eff_all += eff_c
		sum_tar_all += tar_c
		if !math.is_finite(eff_c) || !math.is_finite(tar_c) || !math.is_finite(wc)
			|| (eff_c > 0.0 && eff_c < 1e-290) || (tar_c > 0.0 && tar_c < 1e-290)
			|| (wc > 0.0 && wc < 1e-290) {
			use_fast_integral = false
		}
		running_w += wc
		meta[i + 1].pref_w = running_w
	}
	if !math.is_finite(sum_eff_all) || !math.is_finite(sum_tar_all) || !math.is_finite(running_w)
		|| sum_eff_all > 1e305 || sum_tar_all > 1e305 || running_w > 1e305 {
		use_fast_integral = false
	}

	mut tree_w := []f64{}
	defer {
		if tree_w.len > 0 {
			unsafe { tree_w.free() }
		}
	}

	shortlist_cap := if n < 64 { n * 2 + 2 } else { 256 }
	mut shortlist := []NearWindowCandidate{cap: shortlist_cap}
	unsafe { shortlist.flags.set(.noslices) }
	defer {
		unsafe { shortlist.free() }
	}

	// Zero-sort O(S) streaming merge of sorted slot.start_sec and (slot.end_sec - duration_sec).
	mut idx_a := 0
	for idx_a < n && forecast.slots[idx_a].start_sec < job.earliest_start_sec {
		idx_a++
	}
	mut idx_b := 0
	for idx_b < n {
		if forecast.slots[idx_b].end_sec > job.earliest_start_sec
			&& u64(forecast.slots[idx_b].end_sec) - u64(job.earliest_start_sec) >= u64(job.duration_sec) {
			break
		}
		idx_b++
	}
	mut emitted_earliest := false
	mut emitted_latest := false
	mut has_prev := false
	mut prev_cand := i64(0)

	mut has_feasible := false
	mut earliest_start := i64(0)
	mut earliest_first := 0
	mut best_ub := math.inf(1)
	mut hint_first := 0
	mut hint_end := 0
	mut direct_best_start := i64(0)
	mut direct_best_eval := WindowEval{}
	mut has_direct_best := false

	for {
		mut has_a := false
		mut val_a := i64(0)
		if !emitted_earliest {
			has_a = true
			val_a = job.earliest_start_sec
		} else if idx_a < n && forecast.slots[idx_a].start_sec <= latest_start {
			has_a = true
			val_a = forecast.slots[idx_a].start_sec
		}

		mut has_b := false
		mut b_from_slot := false
		mut val_b := i64(0)
		if idx_b < n {
			eb := i64(u64(forecast.slots[idx_b].end_sec) - u64(job.duration_sec))
			if eb <= latest_start {
				has_b = true
				b_from_slot = true
				val_b = eb
			} else if !emitted_latest {
				has_b = true
				val_b = latest_start
			}
		} else if !emitted_latest {
			has_b = true
			val_b = latest_start
		}

		if !has_a && !has_b {
			break
		}
		mut cand := i64(0)
		if has_a && (!has_b || val_a <= val_b) {
			cand = val_a
			if !emitted_earliest {
				emitted_earliest = true
			} else {
				idx_a++
			}
		} else {
			cand = val_b
			if b_from_slot {
				idx_b++
			} else {
				emitted_latest = true
			}
		}

		if has_prev && cand == prev_cand {
			continue
		}
		has_prev = true
		prev_cand = cand

		end_sec := i64(u64(cand) + u64(job.duration_sec))
		if hint_first < n && forecast.slots[hint_first].end_sec <= cand {
			hint_first++
			if hint_first < n && forecast.slots[hint_first].end_sec <= cand {
				hint_first = upper_bound_slot_end_gt(forecast.slots, hint_first, cand)
			}
		}
		first := hint_first
		if first >= n || forecast.slots[first].start_sec > cand {
			continue
		}
		if hint_end < first {
			hint_end = first
		}
		if hint_end < n && forecast.slots[hint_end].end_sec < end_sec {
			hint_end++
			if hint_end < n && forecast.slots[hint_end].end_sec < end_sec {
				hint_end = lower_bound_slot_end_ge(forecast.slots, hint_end, end_sec)
			}
		}
		end_idx := hint_end
		limit := if end_idx < n { end_idx } else { n - 1 }
		g := if first + 1 < n { meta[first + 1].next_gap } else { n }
		m := meta[first].next_miss
		c := meta[first].next_low
		// Exact observable precedence: gap before missing_price before low_capacity.
		if m <= limit && m < g && m <= c {
			return errors.new_literal(err_invalid_forecast, .invalid_input, 'forecast slot missing price_per_kwh for positive energy_cost_weight')
		}
		if g <= limit || c <= limit || end_idx >= n {
			continue
		}
		last := end_idx
		if !has_feasible {
			has_feasible = true
			earliest_start = cand
			earliest_first = first
		}
		if !use_fast_integral || last <= first + 1 {
			ev := evaluate_window_from(p, job, forecast, cand, first)!
			if !has_direct_best || ev.total_cost < direct_best_eval.total_cost {
				has_direct_best = true
				direct_best_start = cand
				direct_best_eval = ev
			}
			if ev.total_cost < best_ub {
				best_ub = ev.total_cost
			}
			continue
		}

		dt_first := u64(forecast.slots[first].end_sec) - u64(cand)
		dt_last := u64(end_sec) - u64(forecast.slots[last].start_sec)
		sf := forecast.slots[first]
		sl := forecast.slots[last]
		ef := job.energy_kwh * (f64(dt_first) / inv_dur)
		wf := p.cost.carbon_weight * (ef * effective_intensity(sf, p.cost.uncertainty_policy)) +
			p.cost.energy_cost_weight * (if sf.has_price { ef * sf.price_per_kwh } else { 0.0 })
		el := job.energy_kwh * (f64(dt_last) / inv_dur)
		wl := p.cost.carbon_weight * (el * effective_intensity(sl, p.cost.uncertainty_policy)) +
			p.cost.energy_cost_weight * (if sl.has_price { el * sl.price_per_kwh } else { 0.0 })

		p_hi := meta[last].pref_w
		p_lo := meta[first + 1].pref_w
		mut interior := p_hi - p_lo
		mut err_bound := 0.0
		if p_hi <= 64.0 * interior + 1e-18 {
			err_bound = f64(last + 4) * 1e-15 * (p_hi + wf + wl)
		} else {
			// Cancellation guard: query subtraction-free segment tree built lazily once.
			if tree_w.len == 0 {
				tree_w = build_window_seg_tree(p, job, forecast.slots)
			}
			interior = query_window_seg_tree(tree_w, n, first + 1, last)
			err_bound = f64((last - first) + 64) * 1e-15 * (interior + wf + wl)
		}
		defer_hours := f64(u64(cand) - u64(job.earliest_start_sec)) / 3600.0
		defer_cost := p.cost.deferral_penalty_per_hour * defer_hours
		est_cost := wf + interior + wl + defer_cost
		// Conservative relative bound + absolute subnormal underflow margin.
		total_err := err_bound + 1e-13 * (est_cost + defer_cost) + f64(last - first + 4) * 1e-305
		if !math.is_finite(est_cost) || est_cost > 1e305 {
			_ = evaluate_window_from(p, job, forecast, cand, first)!
		}
		lb := est_cost - total_err
		ub := est_cost + total_err
		if lb <= best_ub {
			if shortlist.len > 0 && p.cost.deferral_penalty_per_hour == 0.0 {
				prev_sl := shortlist[shortlist.len - 1]
				if prev_sl.last - prev_sl.first == last - first && prev_sl.dt_first == dt_first
					&& prev_sl.dt_last == dt_last && meta[prev_sl.first].uniform_end >= last {
					if ub < best_ub {
						best_ub = ub
					}
					continue
				}
			}
			if ub < best_ub {
				best_ub = ub
			}
			if shortlist.len == shortlist.cap {
				mut w := 0
				for k := 0; k < shortlist.len; k++ {
					if shortlist[k].cost_lb <= best_ub {
						shortlist[w] = shortlist[k]
						w++
					}
				}
				shortlist.trim(w)
			}
			shortlist << NearWindowCandidate{
				cand:     cand
				first:    first
				last:     last
				dt_first: dt_first
				dt_last:  dt_last
				cost_lb:  lb
			}
		}
	}
	if !has_feasible {
		return errors.new_literal(err_infeasible, .conflict, 'no feasible execution window found')
	}

	mut best_start := direct_best_start
	mut best_eval := direct_best_eval
	mut best_set := has_direct_best
	for sc in shortlist {
		if sc.cost_lb > best_ub {
			continue
		}
		ev := evaluate_window_from(p, job, forecast, sc.cand, sc.first)!
		if !best_set || ev.total_cost < best_eval.total_cost
			|| (ev.total_cost == best_eval.total_cost && sc.cand < best_start) {
			best_set = true
			best_start = sc.cand
			best_eval = ev
			if ev.total_cost < best_ub {
				best_ub = ev.total_cost
			}
		}
	}

	mut ref_start := job.earliest_start_sec
	mut ref_eval := base_eval
	if !base_eval.feasible {
		ref_start = earliest_start
		if earliest_start == best_start {
			ref_eval = best_eval
		} else {
			ref_eval = evaluate_window_from(p, job, forecast, earliest_start, earliest_first)!
		}
	}

	if base_eval.feasible && best_start != job.earliest_start_sec
		&& p.policy.min_savings_ratio > 0.0 && base_eval.total_cost > 0.0 {
		ratio := (base_eval.total_cost - best_eval.total_cost) / base_eval.total_cost
		if ratio < p.policy.min_savings_ratio {
			return ScheduleDecision{
				job_id:                job.job_id
				accounting_method:     forecast.accounting_method
				chosen_start_sec:      job.earliest_start_sec
				chosen_end_sec:        i64(u64(job.earliest_start_sec) + u64(job.duration_sec))
				baseline_start_sec:    job.earliest_start_sec
				chosen_carbon_gco2e:   base_eval.raw_carbon
				baseline_carbon_gco2e: base_eval.raw_carbon
				carbon_savings_gco2e:  0.0
				chosen_cost:           base_eval.total_cost
				baseline_cost:         base_eval.total_cost
				used_fallback:         true
				fallback_reason:       .below_min_savings
				feasible:              true
			}
		}
	}

	carbon_savings := ref_eval.raw_carbon - best_eval.raw_carbon
	if !math.is_finite(carbon_savings) {
		return errors.new_literal(err_invalid_input, .invalid_input, 'non-finite carbon savings')
	}

	return ScheduleDecision{
		job_id:                job.job_id
		accounting_method:     forecast.accounting_method
		chosen_start_sec:      best_start
		chosen_end_sec:        i64(u64(best_start) + u64(job.duration_sec))
		baseline_start_sec:    ref_start
		chosen_carbon_gco2e:   best_eval.raw_carbon
		baseline_carbon_gco2e: ref_eval.raw_carbon
		carbon_savings_gco2e:  carbon_savings
		chosen_cost:           best_eval.total_cost
		baseline_cost:         ref_eval.total_cost
		used_fallback:         false
		fallback_reason:       .none
		feasible:              true
	}
}

// plan_batch_lp solves a bounded multi-job energy allocation LP via linalg.optimize.
// Requires every job to have flexibility == .interruptible_slots, unique job IDs, and
// problem size within max_lp_variables / max_lp_constraints.
pub fn plan_batch_lp(ctx &bctx.Context, planner Planner, jobs []FlexibleJob, forecast &Forecast, as_of clock.Timestamp) !BatchSchedule {
	if !planner.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized planner')
	}
	check_schedule_ctx(ctx)!
	if forecast == unsafe { nil } || !forecast.is_valid() {
		return errors.new_literal(err_invalid_input, .invalid_input, 'invalid forecast')
	}
	if jobs.len == 0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'jobs must not be empty')
	}
	if jobs.len > max_batch_jobs {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'jobs count exceeds max_batch_jobs')
	}
	if forecast.slot_count() > planner.policy.max_slots {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'forecast slot_count exceeds max_slots')
	}
	fresh := forecast.is_fresh(as_of)!
	if !fresh {
		return errors.new_literal(err_stale_forecast, .unavailable, 'forecast is stale for batch LP')
	}

	for i := 0; i < jobs.len; i++ {
		jobs[i].validate()!
		if jobs[i].flexibility != .interruptible_slots {
			return errors.new_literal(err_invalid_input, .invalid_input, 'plan_batch_lp requires .interruptible_slots jobs')
		}
		for k := 0; k < i; k++ {
			if jobs[k].job_id == jobs[i].job_id {
				return errors.new_literal(err_invalid_input, .invalid_input, 'duplicate job_id in batch')
			}
		}
	}

	n_slots := forecast.slots.len
	mut eff_deadlines := []i64{cap: jobs.len}
	unsafe { eff_deadlines.flags.set(.noslices) }
	defer {
		unsafe { eff_deadlines.free() }
	}
	for j := 0; j < jobs.len; j++ {
		eff_deadlines << compute_eff_deadline(jobs[j])
	}

	first_start := forecast.slots[0].start_sec
	last_end := forecast.slots[n_slots - 1].end_sec
	mut bp := []i64{cap: n_slots * 2 + jobs.len * 2}
	unsafe { bp.flags.set(.noslices) }
	defer {
		unsafe { bp.free() }
	}
	for s := 0; s < n_slots; s++ {
		bp << forecast.slots[s].start_sec
		bp << forecast.slots[s].end_sec
	}
	for j := 0; j < jobs.len; j++ {
		es := jobs[j].earliest_start_sec
		if es > first_start && es < last_end {
			bp << es
		}
		ed := eff_deadlines[j]
		if ed > first_start && ed < last_end {
			bp << ed
		}
	}
	sort_i64_asc(mut bp)

	max_subs := if bp.len > 1 { bp.len - 1 } else { 0 }
	mut sub_start := []i64{cap: max_subs}
	unsafe { sub_start.flags.set(.noslices) }
	defer {
		unsafe { sub_start.free() }
	}
	mut sub_end := []i64{cap: max_subs}
	unsafe { sub_end.flags.set(.noslices) }
	defer {
		unsafe { sub_end.free() }
	}
	mut sub_slot := []int{cap: max_subs}
	unsafe { sub_slot.flags.set(.noslices) }
	defer {
		unsafe { sub_slot.free() }
	}
	mut s_cur := 0
	for i := 0; i + 1 < bp.len; i++ {
		a := bp[i]
		b := bp[i + 1]
		if a == b {
			continue
		}
		for s_cur < n_slots && forecast.slots[s_cur].end_sec <= a {
			s_cur++
		}
		if s_cur < n_slots && forecast.slots[s_cur].start_sec <= a
			&& b <= forecast.slots[s_cur].end_sec {
			sub_start << a
			sub_end << b
			sub_slot << s_cur
		}
	}

	n_subs := sub_start.len
	mut sub_active := []bool{len: n_subs, init: false}
	unsafe { sub_active.flags.set(.noslices) }
	defer {
		unsafe { sub_active.free() }
	}

	mut n_vars := 0
	for j := 0; j < jobs.len; j++ {
		job := jobs[j]
		ed := eff_deadlines[j]
		mut job_vars := 0
		for k := 0; k < n_subs; k++ {
			if sub_start[k] < job.earliest_start_sec || sub_end[k] > ed {
				continue
			}
			slot := forecast.slots[sub_slot[k]]
			if planner.cost.energy_cost_weight > 0.0 && !slot.has_price {
				return errors.new_literal(err_invalid_forecast, .invalid_input, 'forecast slot missing price_per_kwh for positive energy_cost_weight')
			}
			cap_kw := if job.power_kw < slot.available_capacity_kw {
				job.power_kw
			} else {
				slot.available_capacity_kw
			}
			if cap_kw <= 0.0 {
				continue
			}
			sub_active[k] = true
			job_vars++
			n_vars++
		}
		if job_vars == 0 {
			return errors.new_literal(err_infeasible, .conflict, 'job has no eligible forecast slots')
		}
	}

	mut n_active_subs := 0
	for k := 0; k < n_subs; k++ {
		if sub_active[k] {
			n_active_subs++
		}
	}
	n_constraints := jobs.len + n_active_subs
	if n_vars > max_lp_variables || n_constraints > max_lp_constraints {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'batch LP dimensions exceed bounds')
	}

	return solve_batch_lp(ctx, planner, jobs, eff_deadlines, forecast, sub_start, sub_end,
		sub_slot, sub_active, n_vars, n_constraints)
}

fn solve_batch_lp(ctx &bctx.Context, planner Planner, jobs []FlexibleJob, eff_deadlines []i64, forecast &Forecast, sub_start []i64, sub_end []i64, sub_slot []int, sub_active []bool, n_vars int, n_constraints int) !BatchSchedule {
	n_subs := sub_start.len
	mut var_job := []int{cap: n_vars}
	unsafe { var_job.flags.set(.noslices) }
	defer {
		unsafe { var_job.free() }
	}
	mut var_slot := []int{cap: n_vars}
	unsafe { var_slot.flags.set(.noslices) }
	defer {
		unsafe { var_slot.free() }
	}
	mut var_sub := []int{cap: n_vars}
	unsafe { var_sub.flags.set(.noslices) }
	defer {
		unsafe { var_sub.free() }
	}
	mut var_max_e := []f64{cap: n_vars}
	unsafe { var_max_e.flags.set(.noslices) }
	defer {
		unsafe { var_max_e.free() }
	}
	mut var_unit_cost := []f64{cap: n_vars}
	unsafe { var_unit_cost.flags.set(.noslices) }
	defer {
		unsafe { var_unit_cost.free() }
	}

	for j := 0; j < jobs.len; j++ {
		job := jobs[j]
		ed := eff_deadlines[j]
		for k := 0; k < n_subs; k++ {
			if sub_start[k] < job.earliest_start_sec || sub_end[k] > ed {
				continue
			}
			s_idx := sub_slot[k]
			slot := forecast.slots[s_idx]
			cap_kw := if job.power_kw < slot.available_capacity_kw {
				job.power_kw
			} else {
				slot.available_capacity_kw
			}
			if cap_kw <= 0.0 {
				continue
			}
			dt_sec := u64(sub_end[k]) - u64(sub_start[k])
			max_e := sub_cap_kwh_floor(cap_kw, dt_sec)
			eff_i := effective_intensity(slot, planner.cost.uncertainty_policy)
			price := if slot.has_price { slot.price_per_kwh } else { 0.0 }
			unit_cost := planner.cost.carbon_weight * eff_i +
				planner.cost.energy_cost_weight * price
			if !math.is_finite(max_e) || !math.is_finite(unit_cost) {
				return errors.new_literal(err_solver_failed, .internal, 'non-finite batch LP variable bound or cost')
			}
			var_job << j
			var_slot << s_idx
			var_sub << k
			var_max_e << max_e
			var_unit_cost << unit_cost
		}
	}

	mut job_max_caps := []NeumaierSum{len: jobs.len, init: NeumaierSum{}}
	unsafe { job_max_caps.flags.set(.noslices) }
	defer {
		unsafe { job_max_caps.free() }
	}
	mut job_cap_err := []NeumaierSum{len: jobs.len, init: NeumaierSum{}}
	unsafe { job_cap_err.flags.set(.noslices) }
	defer {
		unsafe { job_cap_err.free() }
	}
	mut job_cap_covered := []bool{len: jobs.len, init: false}
	unsafe { job_cap_covered.flags.set(.noslices) }
	defer {
		unsafe { job_cap_covered.free() }
	}
	eps_f64 := 2.220446049250313e-16
	for v := 0; v < n_vars; v++ {
		vj := var_job[v]
		if job_cap_covered[vj] {
			continue
		}
		e_req := jobs[vj].energy_kwh
		v_cap := var_max_e[v]
		vk := var_sub[v]
		dt_sec := u64(sub_end[vk]) - u64(sub_start[vk])
		slot_v := forecast.slots[var_slot[v]]
		cap_kw_v := if jobs[vj].power_kw < slot_v.available_capacity_kw {
			jobs[vj].power_kw
		} else {
			slot_v.available_capacity_kw
		}
		if v_cap >= e_req {
			job_cap_covered[vj] = true
			continue
		}
		job_max_caps[vj].add(v_cap)
		job_cap_err[vj].add(sub_cap_error_bound(cap_kw_v, dt_sec, v_cap))
		cur_val := job_max_caps[vj].value()
		if !math.is_finite(cur_val) || job_max_caps[vj].diff_from(e_req) >= 0.0 {
			job_cap_covered[vj] = true
		}
	}
	for j := 0; j < jobs.len; j++ {
		if job_cap_covered[j] {
			continue
		}
		e_req := jobs[j].energy_kwh
		// Align per-job pre-check rounding allowance with FlexibleJob.validate() (8 * eps * e_req)
		// so rated-power multi-slot jobs like energy_kwh = 0.1 * 3.0 across 3 x 1h slots are never
		// falsely rejected as infeasible while slot capacity remains verified strictly below.
		job_round_tol := 8.0 * eps_f64 * e_req
		job_err_ub := job_cap_err[j].value() + job_cap_err[j].max_abs_error()
		shortfall := -job_max_caps[j].diff_from(e_req) - job_max_caps[j].max_abs_error() - job_err_ub - job_round_tol
		if !math.is_finite(shortfall) {
			return errors.new_literal(err_solver_failed, .internal, 'non-finite batch LP job capacity check')
		}
		if shortfall > 0.0 {
			return errors.new_literal(err_infeasible, .conflict, 'batch LP job demand exceeds eligible slot capacity')
		}
	}

	mut sub_caps := []f64{len: n_subs, init: 0.0}
	unsafe { sub_caps.flags.set(.noslices) }
	defer {
		unsafe { sub_caps.free() }
	}
	mut total_job_demand := NeumaierSum{}
	for j := 0; j < jobs.len; j++ {
		total_job_demand.add(jobs[j].energy_kwh)
	}
	tot_dem_val := total_job_demand.value()
	mut total_sub_cap := NeumaierSum{}
	mut tot_cap_err := NeumaierSum{}
	mut tot_covered := !math.is_finite(tot_dem_val)
	for k := 0; k < n_subs; k++ {
		if !sub_active[k] {
			continue
		}
		slot := forecast.slots[sub_slot[k]]
		dt_sec := u64(sub_end[k]) - u64(sub_start[k])
		max_sub_e := sub_cap_kwh_floor(slot.available_capacity_kw, dt_sec)
		if !math.is_finite(max_sub_e) {
			return errors.new_literal(err_solver_failed, .internal, 'non-finite sub-interval capacity bound')
		}
		sub_caps[k] = max_sub_e
		if tot_covered {
			continue
		}
		if max_sub_e > tot_dem_val && total_job_demand.diff_from(max_sub_e) <= 0.0 {
			tot_covered = true
			continue
		}
		total_sub_cap.add(max_sub_e)
		if dt_sec % u64(225) != 0 {
			tot_cap_err.add(sub_cap_error_bound(slot.available_capacity_kw, dt_sec, max_sub_e))
		}
		if !math.is_finite(total_sub_cap.value())
			|| total_job_demand.diff_from_sum(total_sub_cap) <= 0.0 {
			tot_covered = true
		}
	}
	if !tot_covered {
		tot_err_ub := tot_cap_err.value() + tot_cap_err.max_abs_error()
		tot_shortfall := total_job_demand.diff_from_sum(total_sub_cap) - total_job_demand.max_abs_error() - total_sub_cap.max_abs_error() - tot_err_ub
		if !math.is_finite(tot_shortfall) {
			return errors.new_literal(err_solver_failed, .internal, 'non-finite batch LP aggregate capacity check')
		}
		if tot_shortfall > 0.0 {
			return errors.new_literal(err_infeasible, .conflict, 'batch LP total demand exceeds available slot capacity')
		}
	}

	mut prob := optimize.new_problem(.minimize, optimize.ProblemLimits{
		max_vars:        n_vars
		max_constraints: n_constraints
	}) or {
		errors.destroy_error(err)
		return errors.new_literal(err_solver_failed, .internal, 'failed to initialize LP problem')
	}
	defer {
		prob.destroy()
	}
	for v := 0; v < n_vars; v++ {
		_ = prob.add_variable(var_unit_cost[v], 0.0, var_max_e[v]) or {
			errors.destroy_error(err)
			return errors.new_literal(err_solver_failed, .internal, 'failed to add LP variable')
		}
	}

	mut coeffs := []f64{len: n_vars, init: 0.0}
	unsafe { coeffs.flags.set(.noslices) }
	defer {
		unsafe { coeffs.free() }
	}

	for j := 0; j < jobs.len; j++ {
		for v := 0; v < n_vars; v++ {
			coeffs[v] = if var_job[v] == j { 1.0 } else { 0.0 }
		}
		_ = prob.add_constraint(coeffs, .eq, jobs[j].energy_kwh) or {
			errors.destroy_error(err)
			return errors.new_literal(err_solver_failed, .internal, 'failed to add LP job energy constraint')
		}
	}

	for k := 0; k < n_subs; k++ {
		if !sub_active[k] {
			continue
		}
		max_sub_e := sub_caps[k]
		for v := 0; v < n_vars; v++ {
			coeffs[v] = if var_sub[v] == k { 1.0 } else { 0.0 }
		}
		_ = prob.add_constraint(coeffs, .le, max_sub_e) or {
			errors.destroy_error(err)
			return errors.new_literal(err_solver_failed, .internal, 'failed to add LP sub-interval capacity constraint')
		}
	}

	lp_cfg := optimize.strict_lp_config(planner.policy.max_lp_iterations) or {
		errors.destroy_error(err)
		return errors.new_literal(err_solver_failed, .internal, 'failed to create LP solver config')
	}
	solver := optimize.new_solver(lp_cfg) or {
		errors.destroy_error(err)
		return errors.new_literal(err_solver_failed, .internal, 'failed to create LP solver')
	}
	mut sol := solver.solve(ctx, &prob) or {
		errors.destroy_error(err)
		return errors.new_literal(err_solver_failed, .internal, 'batch LP solver execution failed')
	}
	defer {
		sol.destroy()
	}

	match sol.status() {
		.optimal {}
		.infeasible {
			return errors.new_literal(err_infeasible, .conflict, 'batch LP is infeasible')
		}
		.canceled {
			return errors.new_literal(err_canceled, .canceled, 'batch LP canceled')
		}
		.time_limit {
			return errors.new_literal(err_deadline_exceeded, .timeout, 'batch LP deadline exceeded')
		}
		else {
			return errors.new_literal(err_solver_failed, .internal, 'batch LP solver failed to reach optimal status')
		}
	}

	mut job_sums := []NeumaierSum{len: jobs.len, init: NeumaierSum{}}
	unsafe { job_sums.flags.set(.noslices) }
	defer {
		unsafe { job_sums.free() }
	}
	mut sub_sums := []NeumaierSum{len: n_subs, init: NeumaierSum{}}
	unsafe { sub_sums.flags.set(.noslices) }
	defer {
		unsafe { sub_sums.free() }
	}

	mut allocs := []SlotAllocation{cap: n_vars}
	unsafe { allocs.flags.set(.noslices) }
	mut ok := false
	defer {
		if !ok {
			unsafe { allocs.free() }
		}
	}

	mut total_carbon := NeumaierSum{}
	mut total_cost := NeumaierSum{}
	mut cur_job := -1
	mut cur_slot := -1
	mut cur_energy := NeumaierSum{}
	for v := 0; v < n_vars; v++ {
		raw_x := sol.value_at(v) or {
			return errors.new_literal(err_solver_failed, .internal, 'missing lp primal value')
		}
		if !math.is_finite(raw_x) {
			return errors.new_literal(err_solver_failed, .internal, 'non-finite lp primal value')
		}
		v_cap := var_max_e[v]
		v_bound_tol := math.max(math.min(1e-9, v_cap * 1e-9), 8.0 * eps_f64 * v_cap)
		if raw_x < -v_bound_tol {
			return errors.new_literal(err_solver_failed, .internal, 'batch LP primal lower bound violated')
		}
		if raw_x > v_cap + v_bound_tol {
			return errors.new_literal(err_solver_failed, .internal, 'batch LP primal upper bound violated')
		}
		x_val := if raw_x > 0.0 { raw_x } else { 0.0 }
		vj := var_job[v]
		vs := var_slot[v]
		if vj != cur_job || vs != cur_slot {
			cur_e := cur_energy.value()
			if cur_job >= 0 && cur_e > 0.0 {
				al := make_slot_allocation(jobs[cur_job], forecast.slots[cur_slot], cur_slot,
					eff_deadlines[cur_job], cur_e)!
				allocs << al
				job_sums[cur_job].add(al.energy_kwh)
			}
			cur_job = vj
			cur_slot = vs
			cur_energy = NeumaierSum{}
		}
		if x_val > 0.0 {
			slot := forecast.slots[vs]
			cur_energy.add(x_val)
			sub_sums[var_sub[v]].add(x_val)
			total_carbon.add(x_val * slot.gco2e_per_kwh)
			total_cost.add(x_val * var_unit_cost[v])
		}
	}
	cur_e_last := cur_energy.value()
	if cur_job >= 0 && cur_e_last > 0.0 {
		al := make_slot_allocation(jobs[cur_job], forecast.slots[cur_slot], cur_slot,
			eff_deadlines[cur_job], cur_e_last)!
		allocs << al
		job_sums[cur_job].add(al.energy_kwh)
	}

	final_carbon := total_carbon.value()
	final_cost := total_cost.value()
	if !math.is_finite(final_carbon) || !math.is_finite(final_cost) {
		return errors.new_literal(err_solver_failed, .internal, 'non-finite batch LP carbon or cost total')
	}

	mut max_unit_cost := 0.0
	for v := 0; v < n_vars; v++ {
		if var_unit_cost[v] > max_unit_cost {
			max_unit_cost = var_unit_cost[v]
		}
	}
	cost_tol := math.max(1e-9, math.abs(final_cost) * 1e-9)
	for k := 0; k < n_subs; k++ {
		if !sub_active[k] {
			continue
		}
		cap := sub_caps[k]
		// sub_caps[k] is already conservatively floored <= C_exact by construction,
		// so excess measures only simplex primal overshoot above the true physical bound.
		sub_tol := f64(jobs.len + 2) * 4.0 * eps_f64 * cap
		excess := sub_sums[k].diff_from(cap) + sub_sums[k].max_abs_error()
		slot_k := forecast.slots[sub_slot[k]]
		eff_i_k := effective_intensity(slot_k, planner.cost.uncertainty_policy)
		price_k := if slot_k.has_price { slot_k.price_per_kwh } else { 0.0 }
		sub_ucost := planner.cost.carbon_weight * eff_i_k +
			planner.cost.energy_cost_weight * price_k
		cost_gap := if max_unit_cost > sub_ucost { max_unit_cost - sub_ucost } else { 0.0 }
		cost_impact := if excess > 0.0 { excess * cost_gap } else { 0.0 }
		if !math.is_finite(excess) || !math.is_finite(cost_impact) || excess > sub_tol
			|| cost_impact > cost_tol {
			return errors.new_literal(err_solver_failed, .internal, 'batch LP sub-interval capacity exceeded')
		}
	}

	mut max_res := 0.0
	for j := 0; j < jobs.len; j++ {
		res := math.abs(job_sums[j].diff_from(jobs[j].energy_kwh)) + job_sums[j].max_abs_error()
		if !math.is_finite(res) {
			return errors.new_literal(err_solver_failed, .internal, 'non-finite batch LP conservation residual')
		}
		if res > max_res {
			max_res = res
		}
		job_err_ub := job_cap_err[j].value() + job_cap_err[j].max_abs_error()
		job_tol := math.max(job_err_ub, math.min(1e-5, jobs[j].energy_kwh * 1e-6))
		if res > job_tol {
			return errors.new_literal(err_solver_failed, .internal, 'batch LP energy conservation residual exceeded tolerance')
		}
	}

	ok = true
	return BatchSchedule{
		accounting_method:             forecast.accounting_method
		total_carbon_gco2e:            final_carbon
		total_cost:                    final_cost
		max_conservation_residual_kwh: max_res
		allocations:                   allocs
		valid:                         true
	}
}
