# Module Specification — `energy.budget` (Layer 1)

- **V6 Surface:** `energy.budget` (P2)
- **Error Range:** `170200..170299`
- **Runtime Imports:** `energy`, `base.context as bctx`, `base.errors`, `base.resources`, `math`
- **DRIFT Contract:** [`.drift/contracts/energy-budget.toml`](../../.drift/contracts/energy-budget.toml) (12 cases)

## 1. Purpose & Honest Boundaries

Cooperative energy budget accounting over `base.resources.Budget` / `Lease` in
exact microjoules (`uJ`, conservative ceiling for debits via `joules_to_uj_ceil`
and floor for ceilings via `joules_to_uj_floor`), strictly separating **estimated
reservations** (`acquire()`) from **caller-reported settled energy measurements**
(`settle()`), with explicit overshoot reporting, policy-owned thermal level and
freshness gating, and fail-closed `QualityFloorPolicy`.

- **Boundary:** `has_verified_hardware_enforcement()` always returns `false`;
  `declares_external_enforcement()` reports only whether the caller declared
  `.declared_external_cap`.
- **Boundary:** `release()` frees an unused reservation without recording fake
  measured energy; `settle()` requires explicit `energy.MeasurementQuality`
  (rejecting `.unset` and `.unavailable`); both drain cleanly after `close()`,
  and `Reservation.close()` provides an idempotent lease-cleanup fallback.

## 2. Public Types & Functions

- **Error codes:** `err_invalid_config = 170201`, `err_uninitialized = 170202`,
  `err_invalid_input = 170203`, `err_closed = 170204`,
  `err_canceled = 170205`, `err_deadline_exceeded = 170206`,
  `err_limit_exceeded = 170207`, `err_thermal_rejected = 170208`,
  `err_thermal_stale = 170209`, `err_quality_floor_violated = 170210`,
  `err_reservation_mismatch = 170211`, `err_active_reservations = 170212`,
  `err_overflow = 170213`, `err_clock_domain_mismatch = 170214`
- **Enums (`.unset = 0`):**
  - `EnforcementKind`: `unset`, `cooperative_accounting`, `declared_external_cap`
  - `ReservationBasis`: `unset`, `expected`, `upper_bound`
  - `ThermalLevel`: `unset`, `unknown`, `nominal`, `warm`, `throttled`, `critical`
  - `ThermalPolicy`: `unset`, `ignore`, `reject_critical`, `reject_throttled_or_worse`
  - `ThermalFreshnessPolicy`: `unset`, `ignore`, `require_fresh`
  - `QualityFloorPolicy`: `unset`, `disabled`, `enforce_floor`
- **Helpers:** `joules_to_uj_ceil(f64) !u64`, `joules_to_uj_floor(f64) !u64`
- **Value & config types (with `.validate() !`):**
  - `EnergyLimit`, `ThermalState` (`is_fresh(now_mono_ns, clock_domain_id, max_age_ns)`), `QualityFloor`, `Estimate` (`new_estimate` requiring `expected > 0` and `.estimated`), `BudgetConfig` (owning `thermal_freshness`, `thermal_max_age_ns`, `initial_mono_ns`), `SettlementReport`, `BudgetSnapshot`
- **Owning types:**
  - `Reservation` (`is_active`, `reserved_joules`, `reserved_microjoules`, `model_id`, `close`)
  - `EnergyBudget` (`new_budget`, `is_valid`, `declares_external_enforcement`, `has_verified_hardware_enforcement`, `update_thermal`, `acquire`, `settle`, `release`, `reset_period`, `snapshot() !BudgetSnapshot`, `close`, `destroy`)
