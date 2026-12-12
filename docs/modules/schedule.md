# Module Specification — `energy.schedule` (Layer 2)

- **V6 Surface:** `energy.schedule` (P2)
- **Error Range:** `170500..170599`
- **Runtime Imports:** `energy`, `energy.carbon`, `base.clock`, `base.context as bctx`, `base.errors`, `linalg.optimize`, `math`, `tasks.schedule as tsched`
- **DRIFT Contract:** [`.drift/contracts/energy-schedule.toml`](../../.drift/contracts/energy-schedule.toml) (12 cases)

## 1. Purpose & Honest Boundaries

Carbon-aware job scheduling over forecasted grid carbon intensity and tariff
slots, preserving non-deferrable deadlines, enforcing explicit stale-forecast
fallback policies, supporting forecast-uncertainty-robust pricing, and
providing an LP batch energy allocator via `linalg.optimize`.

- **Boundary:** jobs marked `.inflexible_immediate` are **never** deferred
  (`chosen_start_sec == earliest_start_sec`).
- **Boundary:** stale forecasts never silently pretend to be fresh; the caller
  must choose `.fail_closed`, `.fallback_immediate`, or `.fallback_baseline_slot`.
- **Boundary:** `Planner` computes schedules only; it never spawns OS processes
  or mutates external job queues.

## 2. Public Types & Functions

- **Error codes:** `err_invalid_config = 170501`, `err_uninitialized = 170502`,
  `err_invalid_input = 170503`, `err_canceled = 170504`,
  `err_deadline_exceeded = 170505`, `err_stale_forecast = 170506`,
  `err_infeasible = 170507`, `err_limit_exceeded = 170508`,
  `err_solver_failed = 170509`, `err_invalid_forecast = 170510`, `err_future_timestamp = 170511`
- **Bounds:** `max_forecast_slots = 512`, `max_batch_jobs = 64`, `max_lp_variables = 2048`, `max_lp_constraints = 2048`
- **Enums (`.unset = 0`):**
  - `FlexibilityKind`: `unset`, `inflexible_immediate`, `deferrable_window`, `interruptible_slots`
  - `StaleForecastPolicy`: `unset`, `fail_closed`, `fallback_immediate`, `fallback_baseline_slot`
  - `UncertaintyPolicy`: `unset`, `expected_mean`, `upper_confidence_robust`
  - `FallbackReason`: `none`, `stale_forecast`, `below_min_savings`, `inflexible_job`
- **Value & config types (with `.validate() !`):**
  - `ForecastSlot` (`start_sec i64`, `end_sec i64`, `gco2e_per_kwh f64`, `uncertainty_rel f64`, `price_per_kwh f64`, `has_price bool`, `available_capacity_kw f64`)
  - `ForecastConfig` (`region carbon.Region`, `accounting_method carbon.AccountingMethod`, `source_tag string`, `issued_at clock.Timestamp`, `max_age_sec i64`, `timezone tsched.TimezoneSpec` [validated fixed-offset], `slots []ForecastSlot`)
  - `FlexibleJob` (overflow-safe unsigned window span + `energy_kwh <= power_kw * duration_h`)
  - `CostModel`, `SchedulePolicy`, `ScheduleDecision` (carrying `accounting_method`), `SlotAllocation`
- **Owning types (`destroy()` required under `-gc none`):**
  - `Forecast` (`new_forecast`, `is_valid`, `slot_count`, `slot_at`, `is_fresh(as_of clock.Timestamp) !bool`, `destroy`)
  - `BatchSchedule` (`is_valid`, `allocation_count`, `allocation_at`, `accounting_method`, `total_carbon_gco2e`, `total_cost`, `max_conservation_residual_kwh`, `destroy`)
- **Planner & LP batch entrypoints:**
  - `Planner` (`new_planner`, `is_valid`, `choose(ctx &bctx.Context, job FlexibleJob, forecast &Forecast, as_of clock.Timestamp) !ScheduleDecision`)
  - `plan_batch_lp(ctx &bctx.Context, planner Planner, jobs []FlexibleJob, forecast &Forecast, as_of clock.Timestamp) !BatchSchedule`
