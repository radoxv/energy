// Module budget implements V6 surface energy.budget: cooperative energy budget
// accounting over base.resources.Budget / Lease in exact microjoules (uJ),
// strictly separating estimated reservations from caller-reported settled energy
// measurements, with explicit overshoot reporting, policy-owned thermal level &
// freshness gating, and fail-closed QualityFloor enforcement.
module budget

import base.context as bctx
import base.errors
import base.resources
import energy
import math

// microjoules_per_joule scales joules to integer microjoules for exact resource leases.
pub const microjoules_per_joule = 1_000_000.0

// max_budget_joules bounds microjoule conversion within exact IEEE-754 integer precision (<= 2^53 uJ).
pub const max_budget_joules = 9.0e9

// Local stable error codes for module energy.budget (170200..170299).
pub const err_invalid_config = 170201
pub const err_uninitialized = 170202
pub const err_invalid_input = 170203
pub const err_closed = 170204
pub const err_canceled = 170205
pub const err_deadline_exceeded = 170206
pub const err_limit_exceeded = 170207
pub const err_thermal_rejected = 170208
pub const err_thermal_stale = 170209
pub const err_quality_floor_violated = 170210
pub const err_reservation_mismatch = 170211
pub const err_active_reservations = 170212
pub const err_overflow = 170213
pub const err_clock_domain_mismatch = 170214
pub const err_not_implemented = 170299

// EnforcementKind declares the caller's configured enforcement model. Zero value
// .unset fails closed; EnergyBudget itself never verifies hardware enforcement directly.
pub enum EnforcementKind {
	unset
	cooperative_accounting
	declared_external_cap
}

// ReservationBasis selects whether acquire() debits expected_joules or upper_bound_joules.
// Zero value .unset fails closed.
pub enum ReservationBasis {
	unset
	expected
	upper_bound
}

// ThermalLevel classifies observed thermal headroom. Zero value .unset fails closed;
// .unknown is strictly distinct from .nominal.
pub enum ThermalLevel {
	unset
	unknown
	nominal
	warm
	throttled
	critical
}

// ThermalPolicy controls which ThermalLevel values block acquire() (level policy only).
// Under any non-.ignore policy, missing thermal state or .unknown fails closed.
pub enum ThermalPolicy {
	unset
	ignore
	reject_critical
	reject_throttled_or_worse
}

// ThermalFreshnessPolicy controls whether stale thermal observations block acquire().
// Zero value .unset fails closed.
pub enum ThermalFreshnessPolicy {
	unset
	ignore
	require_fresh
}

// QualityFloorPolicy explicitly enables or disables quality-floor enforcement.
// Zero value .unset fails closed so a zero-value QualityFloor{} is always rejected.
pub enum QualityFloorPolicy {
	unset
	disabled
	enforce_floor
}

// joules_to_uj_ceil converts positive finite joules to u64 microjoules rounding UP
// (conservative for reservation debits so tiny positive estimates never round to 0 uJ).
pub fn joules_to_uj_ceil(joules f64) !u64 {
	if !math.is_finite(joules) || joules <= 0.0 || joules > max_budget_joules {
		return errors.new_literal(err_invalid_input, .invalid_input, 'debit joules must be finite and in (0, max_budget_joules]')
	}
	scaled := math.ceil(joules * microjoules_per_joule)
	if !math.is_finite(scaled) || scaled < 1.0 {
		return errors.new_literal(err_overflow, .limit_exceeded, 'microjoule ceiling conversion failed')
	}
	return u64(scaled)
}

// joules_to_uj_floor converts non-negative finite joules to u64 microjoules rounding DOWN
// (conservative for budget ceilings so a hard limit is never rounded upward).
pub fn joules_to_uj_floor(joules f64) !u64 {
	if !math.is_finite(joules) || joules < 0.0 || joules > max_budget_joules {
		return errors.new_literal(err_invalid_input, .invalid_input, 'limit joules must be finite and in [0, max_budget_joules]')
	}
	scaled := math.floor(joules * microjoules_per_joule)
	if !math.is_finite(scaled) || scaled < 0.0 {
		return errors.new_literal(err_overflow, .limit_exceeded, 'microjoule floor conversion failed')
	}
	return u64(scaled)
}

// EnergyLimit declares explicit period, soft limit, and hard limit in joules
// (conservative floor conversion ensures hard_uj >= 1 and soft_uj <= hard_uj).
pub struct EnergyLimit {
pub:
	period_ns   u64
	soft_joules f64
	hard_joules f64
}

// validate verifies EnergyLimit invariants and quantized microjoule bounds fail-closed.
pub fn (l EnergyLimit) validate() ! {
	if l.period_ns == 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'period_ns must be > 0')
	}
	if !math.is_finite(l.soft_joules) || !math.is_finite(l.hard_joules) {
		return errors.new_literal(err_invalid_config, .invalid_input, 'energy limits must be finite')
	}
	if l.soft_joules < 0.0 || l.hard_joules <= 0.0 || l.soft_joules > l.hard_joules {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid soft/hard energy limit bounds')
	}
	if l.hard_joules > max_budget_joules {
		return errors.new_literal(err_overflow, .limit_exceeded, 'hard_joules exceeds max_budget_joules')
	}
	soft_uj := joules_to_uj_floor(l.soft_joules)!
	hard_uj := joules_to_uj_floor(l.hard_joules)!
	if hard_uj == 0 || soft_uj > hard_uj {
		return errors.new_literal(err_invalid_config, .invalid_input, 'quantized hard limit must be >= 1 uJ and >= soft limit')
	}
}

// ThermalState records a timestamped thermal observation (freshness ceiling is owned by BudgetConfig).
pub struct ThermalState {
pub:
	level            ThermalLevel
	temp_celsius     f64
	has_temp         bool
	observed_mono_ns u64
	clock_domain_id  u64
}

// validate verifies ThermalState invariants fail-closed.
pub fn (t ThermalState) validate() ! {
	if t.level == .unset {
		return errors.new_literal(err_invalid_input, .invalid_input, 'thermal level must be set')
	}
	if t.clock_domain_id == 0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'thermal clock_domain_id must be > 0')
	}
	if t.has_temp && (!math.is_finite(t.temp_celsius) || t.temp_celsius < -273.15
		|| t.temp_celsius > 300.0) {
		return errors.new_literal(err_invalid_input, .invalid_input, 'thermal temp_celsius out of physical bounds')
	}
}

// is_fresh reports whether t is valid, matches clock_domain_id, has max_age_ns > 0,
// is not future-dated, and has age <= max_age_ns at now_mono_ns.
pub fn (t ThermalState) is_fresh(now_mono_ns u64, clock_domain_id u64, max_age_ns u64) bool {
	if t.level == .unset || t.clock_domain_id == 0 || clock_domain_id == 0 || max_age_ns == 0
		|| t.clock_domain_id != clock_domain_id {
		return false
	}
	if t.has_temp && (!math.is_finite(t.temp_celsius) || t.temp_celsius < -273.15
		|| t.temp_celsius > 300.0) {
		return false
	}
	if now_mono_ns < t.observed_mono_ns {
		return false
	}
	return (now_mono_ns - t.observed_mono_ns) <= max_age_ns
}

// QualityFloor enforces that energy savings never silently degrade output quality.
// Zero value QualityFloor{} has policy == .unset and fails validate().
pub struct QualityFloor {
pub:
	policy       QualityFloorPolicy
	min_score    f64
	require_pass bool
}

// validate verifies QualityFloor policy and min_score fail-closed.
pub fn (q QualityFloor) validate() ! {
	if q.policy == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'quality floor policy must be set')
	}
	if !math.is_finite(q.min_score) || q.min_score < 0.0 || q.min_score > 1.0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'quality floor min_score must be in [0, 1]')
	}
	if q.policy == .disabled && (q.min_score != 0.0 || q.require_pass) {
		return errors.new_literal(err_invalid_config, .invalid_input, 'disabled quality floor requires min_score == 0 and require_pass == false')
	}
}

// Estimate represents a strictly positive model-estimated energy cost with uncertainty.
// Strictly separated from measured energy via resources.CostKind.estimated.
pub struct Estimate {
pub:
	expected_joules    f64
	upper_bound_joules f64
	uncertainty_rel    f64
	model_id           u32
	cost_kind          resources.CostKind
mut:
	valid bool
}

// new_estimate constructs a validated positive energy Estimate requiring cost_kind == .estimated.
pub fn new_estimate(expected_joules f64, upper_bound_joules f64, uncertainty_rel f64, model_id u32, cost_kind resources.CostKind) !Estimate {
	if cost_kind != .estimated {
		return errors.new_literal(err_invalid_input, .invalid_input, 'estimate cost_kind must be .estimated')
	}
	if !math.is_finite(expected_joules) || !math.is_finite(upper_bound_joules)
		|| !math.is_finite(uncertainty_rel) {
		return errors.new_literal(err_invalid_input, .invalid_input, 'estimate values must be finite')
	}
	if expected_joules <= 0.0 || upper_bound_joules < expected_joules
		|| upper_bound_joules > max_budget_joules {
		return errors.new_literal(err_invalid_input, .invalid_input, 'estimate joules must be in (0, max_budget_joules] with expected <= upper')
	}
	if uncertainty_rel < 0.0 || uncertainty_rel > 1.0 || model_id == 0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'invalid estimate uncertainty or model_id')
	}
	return Estimate{
		expected_joules:    expected_joules
		upper_bound_joules: upper_bound_joules
		uncertainty_rel:    uncertainty_rel
		model_id:           model_id
		cost_kind:          cost_kind
		valid:              true
	}
}

// is_valid reports whether e was constructed via new_estimate.
pub fn (e Estimate) is_valid() bool {
	return e.valid && e.cost_kind == .estimated
}

// BudgetConfig configures an EnergyBudget with explicit limits, policy-owned thermal
// freshness ceiling, quality floor, reservation basis, period origin, and enforcement model.
pub struct BudgetConfig {
pub:
	limit                   EnergyLimit
	enforcement             EnforcementKind
	thermal_policy          ThermalPolicy
	thermal_freshness       ThermalFreshnessPolicy
	thermal_max_age_ns      u64
	quality_floor           QualityFloor
	reservation_basis       ReservationBasis
	max_active_reservations int
	clock_domain_id         u64
	initial_mono_ns         u64
}

// validate checks every BudgetConfig invariant fail-closed without mutating state.
pub fn (c BudgetConfig) validate() ! {
	c.limit.validate()!
	if c.enforcement == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'enforcement must be set')
	}
	if c.thermal_policy == .unset || c.thermal_freshness == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'thermal_policy and thermal_freshness must be set')
	}
	if c.thermal_freshness == .require_fresh && c.thermal_max_age_ns == 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'require_fresh requires thermal_max_age_ns > 0')
	}
	if c.thermal_freshness == .ignore && c.thermal_max_age_ns != 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'ignore thermal_freshness requires thermal_max_age_ns == 0')
	}
	c.quality_floor.validate()!
	if c.reservation_basis == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'reservation_basis must be set')
	}
	if c.max_active_reservations <= 0 || c.max_active_reservations > 65_536 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'max_active_reservations must be 1..65536')
	}
	if c.clock_domain_id == 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'clock_domain_id must be > 0')
	}
}

// Reservation represents an active estimated energy lease acquired from one EnergyBudget.
// Single owner; release via EnergyBudget.settle(), EnergyBudget.release(), or close() fallback.
pub struct Reservation {
	budget_id   u64
	reserved_uj u64
	reserved_j  f64
	model_id    u32
mut:
	lease  resources.Lease
	active bool
}

// is_active reports whether r still holds an unsettled reservation lease.
pub fn (r &Reservation) is_active() bool {
	return r.active && r.lease.is_active()
}

// reserved_joules returns the estimated joules held by r.
pub fn (r &Reservation) reserved_joules() f64 {
	return r.reserved_j
}

// reserved_microjoules returns the exact quantized microjoules held by r.
pub fn (r &Reservation) reserved_microjoules() u64 {
	return r.reserved_uj
}

// model_id returns the estimator model identifier associated with r.
pub fn (r &Reservation) model_id() u32 {
	return r.model_id
}

// close idempotently releases the underlying base.resources.Lease even if the parent
// EnergyBudget was already destroyed, preventing leaked allocations under -gc none.
pub fn (mut r Reservation) close() {
	if !r.active {
		return
	}
	r.active = false
	r.lease.close()
}

// SettlementReport reports exact reconciliation between an estimated Reservation
// and caller-reported measured energy, preserving MeasurementQuality provenance.
pub struct SettlementReport {
pub:
	reserved_joules              f64
	measured_joules              f64
	measurement_quality          energy.MeasurementQuality
	reservation_overshoot_joules f64
	period_hard_overshoot_joules f64
	soft_limit_exceeded          bool
	hard_limit_exceeded          bool
	quality_floor_met            bool
	should_stop                  bool
}

// BudgetSnapshot exposes separate estimated, caller-reported measured, and overshoot ledgers.
pub struct BudgetSnapshot {
pub:
	reserved_estimated_joules     f64
	reserved_estimated_uj         u64
	settled_estimated_joules      f64
	measured_joules               f64
	cumulative_overshoot_joules   f64
	active_reservations           int
	soft_limit_joules             f64
	hard_limit_joules             f64
	period_start_mono_ns          u64
	enforcement                   EnforcementKind
	declares_external_enforcement bool
	has_verified_hardware_cap     bool
	closed                        bool
}

// EnergyBudget tracks cooperative microjoule reservations over base.resources.Budget
// separately from caller-reported settled measured energy and overshoot.
// Single owner; drain active reservations via settle()/release() before destroy().
pub struct EnergyBudget {
	id      u64
	cfg     BudgetConfig
	soft_uj u64
	hard_uj u64
mut:
	inner                  resources.Budget
	thermal                ThermalState
	has_thermal            bool
	reserved_est_uj        u64
	settled_est_j          f64
	measured_j             f64
	cumulative_overshoot_j f64
	active_count           int
	period_start_mono_ns   u64
	closed                 bool
	valid                  bool
}

// new_budget constructs an EnergyBudget backed by a finite microjoule base.resources.Budget.
pub fn new_budget(cfg BudgetConfig) !EnergyBudget {
	cfg.validate()!
	soft_uj := joules_to_uj_floor(cfg.limit.soft_joules)!
	hard_uj := joules_to_uj_floor(cfg.limit.hard_joules)!
	inner := resources.new_budget(resources.BudgetOptions{
		limits:            resources.Limits{
			soft: resources.finite_limit(soft_uj)
			hard: resources.finite_limit(hard_uj)
		}
		max_active_leases: cfg.max_active_reservations
	})!
	return EnergyBudget{
		id:                   energy.next_instance_id()
		cfg:                  cfg
		soft_uj:              soft_uj
		hard_uj:              hard_uj
		inner:                inner
		period_start_mono_ns: cfg.initial_mono_ns
		valid:                true
	}
}

// is_valid reports whether b is an initialized EnergyBudget.
pub fn (b &EnergyBudget) is_valid() bool {
	return b.valid
}

// declares_external_enforcement reports whether caller configured .declared_external_cap.
pub fn (b &EnergyBudget) declares_external_enforcement() bool {
	return b.valid && b.cfg.enforcement == .declared_external_cap
}

// has_verified_hardware_enforcement honestly returns false: EnergyBudget performs
// software accounting only and never verifies hardware power-cap registers directly.
pub fn (b &EnergyBudget) has_verified_hardware_enforcement() bool {
	_ = b
	return false
}

// update_thermal records a validated ThermalState observation for b's clock domain.
pub fn (mut b EnergyBudget) update_thermal(state ThermalState) ! {
	if !b.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized energy budget')
	}
	if b.closed {
		return errors.new_literal(err_closed, .closed, 'energy budget is closed')
	}
	state.validate()!
	if state.clock_domain_id != b.cfg.clock_domain_id {
		return errors.new_literal(err_clock_domain_mismatch, .invalid_input, 'thermal clock_domain_id mismatch')
	}
	b.thermal = state
	b.has_thermal = true
}

// acquire checks context, thermal policy & freshness, quality floor, and quantized
// microjoule hard limit atomically, returning an active estimated Reservation on success.
pub fn (mut b EnergyBudget) acquire(ctx &bctx.Context, est Estimate, quality_score f64, quality_passed bool, now_mono_ns u64) !Reservation {
	if !b.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized energy budget')
	}
	if b.closed {
		return errors.new_literal(err_closed, .closed, 'energy budget is closed')
	}
	if ctx == unsafe { nil } || !ctx.is_initialized() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized context')
	}
	ctx.check() or {
		code := errors.code_of(err)
		errors.destroy_error(err)
		if code == bctx.err_canceled {
			return errors.new_literal(err_canceled, .canceled, 'context canceled')
		}
		if code == bctx.err_deadline_exceeded {
			return errors.new_literal(err_deadline_exceeded, .timeout, 'context deadline exceeded')
		}
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized context')
	}
	if !est.is_valid() {
		return errors.new_literal(err_invalid_input, .invalid_input, 'invalid energy estimate')
	}
	if !math.is_finite(quality_score) || quality_score < 0.0 || quality_score > 1.0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'quality_score must be finite and in [0, 1]')
	}
	if int(b.inner.active_leases()) >= b.cfg.max_active_reservations {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'max active reservations exceeded')
	}
	if b.cfg.quality_floor.policy == .enforce_floor {
		if (b.cfg.quality_floor.require_pass && !quality_passed)
			|| quality_score < b.cfg.quality_floor.min_score {
			return errors.new_literal(err_quality_floor_violated, .conflict, 'quality floor violated')
		}
	}
	if !b.has_thermal {
		if b.cfg.thermal_policy != .ignore {
			return errors.new_literal(err_thermal_rejected, .unavailable, 'missing thermal observation')
		}
		if b.cfg.thermal_freshness == .require_fresh {
			return errors.new_literal(err_thermal_stale, .unavailable, 'missing thermal observation for freshness check')
		}
	} else {
		if b.cfg.thermal_freshness == .require_fresh
			&& !b.thermal.is_fresh(now_mono_ns, b.cfg.clock_domain_id, b.cfg.thermal_max_age_ns) {
			return errors.new_literal(err_thermal_stale, .unavailable, 'thermal observation is stale')
		}
		if b.cfg.thermal_policy == .reject_critical
			&& (b.thermal.level == .unset || b.thermal.level == .unknown || b.thermal.level == .critical) {
			return errors.new_literal(err_thermal_rejected, .unavailable, 'thermal level rejected')
		}
		if b.cfg.thermal_policy == .reject_throttled_or_worse
			&& (b.thermal.level == .unset || b.thermal.level == .unknown || b.thermal.level == .throttled || b.thermal.level == .critical) {
			return errors.new_literal(err_thermal_rejected, .unavailable, 'thermal level rejected')
		}
	}
	debit_j := if b.cfg.reservation_basis == .expected {
		est.expected_joules
	} else {
		est.upper_bound_joules
	}
	debit_uj := joules_to_uj_ceil(debit_j)!
	if debit_uj > b.hard_uj || b.inner.used() > b.hard_uj - debit_uj {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'energy hard limit exceeded')
	}
	lease := b.inner.acquire(debit_uj) or {
		errors.destroy_error(err)
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'energy hard limit exceeded')
	}
	b.reserved_est_uj = b.inner.used()
	b.active_count = int(b.inner.active_leases())
	return Reservation{
		budget_id:   b.id
		reserved_uj: debit_uj
		reserved_j:  debit_j
		model_id:    est.model_id
		lease:       lease
		active:      true
	}
}

// settle releases res and posts caller-reported measured energy with explicit
// MeasurementQuality (rejecting .unset / .unavailable) into the separate measured ledger.
// Allowed on a closed budget so in-flight reservations can drain cleanly.
pub fn (mut b EnergyBudget) settle(mut res Reservation, measured energy.Energy, quality energy.MeasurementQuality, quality_score f64, quality_passed bool) !SettlementReport {
	if !b.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized energy budget')
	}
	if !res.is_active() || res.budget_id != b.id || res.reserved_uj > b.inner.used()
		|| b.inner.active_leases() == 0 {
		return errors.new_literal(err_reservation_mismatch, .conflict, 'reservation inactive or belongs to another budget')
	}
	if !measured.is_valid() {
		return errors.new_literal(err_invalid_input, .invalid_input, 'invalid measured energy')
	}
	if quality == .unset || quality == .unavailable {
		return errors.new_literal(err_invalid_input, .invalid_input, 'settlement measurement quality must be available')
	}
	if !math.is_finite(quality_score) || quality_score < 0.0 || quality_score > 1.0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'quality_score must be finite and in [0, 1]')
	}
	meas_j := measured.joules()
	res_overshoot := if meas_j > res.reserved_j { meas_j - res.reserved_j } else { 0.0 }
	next_measured := b.measured_j + meas_j
	next_settled_est := b.settled_est_j + res.reserved_j
	next_cum_overshoot := b.cumulative_overshoot_j + res_overshoot
	if !math.is_finite(next_measured) || !math.is_finite(next_settled_est)
		|| !math.is_finite(next_cum_overshoot) {
		return errors.new_literal(err_overflow, .limit_exceeded, 'settlement ledger overflow')
	}
	period_hard_overshoot := if next_measured > b.cfg.limit.hard_joules {
		next_measured - b.cfg.limit.hard_joules
	} else {
		0.0
	}
	soft_exceeded := next_measured > b.cfg.limit.soft_joules
	hard_exceeded := next_measured > b.cfg.limit.hard_joules
	q_met := if b.cfg.quality_floor.policy == .enforce_floor {
		(!b.cfg.quality_floor.require_pass || quality_passed)
			&& quality_score >= b.cfg.quality_floor.min_score
	} else {
		true
	}
	should_stop := hard_exceeded || !q_met

	reserved_j := res.reserved_j
	res.close()
	b.reserved_est_uj = b.inner.used()
	b.active_count = int(b.inner.active_leases())
	b.settled_est_j = next_settled_est
	b.measured_j = next_measured
	b.cumulative_overshoot_j = next_cum_overshoot

	return SettlementReport{
		reserved_joules:              reserved_j
		measured_joules:              meas_j
		measurement_quality:          quality
		reservation_overshoot_joules: res_overshoot
		period_hard_overshoot_joules: period_hard_overshoot
		soft_limit_exceeded:          soft_exceeded
		hard_limit_exceeded:          hard_exceeded
		quality_floor_met:            q_met
		should_stop:                  should_stop
	}
}

// release cancels an unused Reservation without recording any measured energy.
// Allowed on a closed budget so in-flight reservations can drain cleanly.
pub fn (mut b EnergyBudget) release(mut res Reservation) ! {
	if !b.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized energy budget')
	}
	if !res.is_active() || res.budget_id != b.id || res.reserved_uj > b.inner.used()
		|| b.inner.active_leases() == 0 {
		return errors.new_literal(err_reservation_mismatch, .conflict, 'reservation inactive or belongs to another budget')
	}
	res.close()
	b.reserved_est_uj = b.inner.used()
	b.active_count = int(b.inner.active_leases())
}

// reset_period clears period counters and advances period_start_mono_ns only when
// active_reservations == 0 and now_mono_ns >= period_start_mono_ns.
pub fn (mut b EnergyBudget) reset_period(now_mono_ns u64) ! {
	if !b.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized energy budget')
	}
	if b.closed {
		return errors.new_literal(err_closed, .closed, 'energy budget is closed')
	}
	if b.inner.active_leases() != 0 {
		return errors.new_literal(err_active_reservations, .conflict, 'cannot reset period with active reservations')
	}
	if now_mono_ns < b.period_start_mono_ns {
		return errors.new_literal(err_invalid_input, .invalid_input, 'reset timestamp precedes current period start')
	}
	b.settled_est_j = 0.0
	b.measured_j = 0.0
	b.cumulative_overshoot_j = 0.0
	b.period_start_mono_ns = now_mono_ns
}

// snapshot returns an immutable view separating estimated, measured, and overshoot ledgers,
// failing closed on an uninitialized EnergyBudget (never returning bogus 0.0 J).
pub fn (b &EnergyBudget) snapshot() !BudgetSnapshot {
	if !b.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized energy budget')
	}
	used_uj := b.inner.used()
	active_n := int(b.inner.active_leases())
	return BudgetSnapshot{
		reserved_estimated_joules:     f64(used_uj) / microjoules_per_joule
		reserved_estimated_uj:         used_uj
		settled_estimated_joules:      b.settled_est_j
		measured_joules:               b.measured_j
		cumulative_overshoot_joules:   b.cumulative_overshoot_j
		active_reservations:           active_n
		soft_limit_joules:             b.cfg.limit.soft_joules
		hard_limit_joules:             b.cfg.limit.hard_joules
		period_start_mono_ns:          b.period_start_mono_ns
		enforcement:                   b.cfg.enforcement
		declares_external_enforcement: b.declares_external_enforcement()
		has_verified_hardware_cap:     false
		closed:                        b.closed
	}
}

// close stops new acquire() calls idempotently while allowing existing reservations to drain.
pub fn (mut b EnergyBudget) close() {
	if !b.valid || b.closed {
		return
	}
	b.closed = true
	b.inner.close()
}

// destroy closes and releases underlying base.resources.Budget state idempotently under -gc none.
// Any remaining Reservation must still be closed via res.close() to release its lease handle.
pub fn (mut b EnergyBudget) destroy() {
	if !b.valid {
		return
	}
	b.close()
	b.valid = false
	b.inner.destroy()
}
