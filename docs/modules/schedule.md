# Module Specification — `energy.schedule` (Layer 2)

- **V6 Surface:** `energy.schedule` (P2)
- **Error Range:** `170500..170599`
- **Runtime Imports:** `energy`, `energy.carbon`, `base.clock`, `base.context as bctx`, `base.errors`, `linalg.optimize`, `math`, `tasks.schedule as tsched`
- **DRIFT Contract:** [`.drift/contracts/energy-schedule.toml`](../../.drift/contracts/energy-schedule.toml) (19 cases)

## 1. Purpose & Honest Boundaries

Carbon-aware job scheduling over forecasted grid carbon intensity and tariff
slots, preserving non-deferrable deadlines, enforcing explicit stale-forecast
fallback policies, supporting forecast-uncertainty-robust pricing, accelerating
sliding-window selection with cumulative prefix integrals and `O(log T)` binary
search while preserving exact `ScheduleDecision` and observable error
precedence, and providing both a bounded LP reference allocator (`plan_batch_lp`
via `linalg.optimize`) and an opt-in specialized bipartite min-cost flow solver
(`plan_batch_flow` / `plan_batch_flow_piecewise`) for divisible loads with
linear or convex piecewise-linear tariffs.

- **Boundary:** jobs marked `.inflexible_immediate` are **never** deferred
  (`chosen_start_sec == earliest_start_sec`).
- **Boundary:** stale forecasts never silently pretend to be fresh; the caller
  must choose `.fail_closed`, `.fallback_immediate`, or `.fallback_baseline_slot`.
- **Boundary:** `Planner.choose` preserves the exact linear-scan impediment
  precedence (`gap` -> `err_invalid_forecast` on missing price -> `capacity`)
  and bit-exact `ScheduleDecision` via first-impediment pointers, lazy
  subtraction-free segment-tree cancellation fallback, and direct recomputation
  of near-optimal candidates.
- **Boundary:** `plan_batch_flow` / `plan_batch_flow_piecewise` require
  explicit fail-closed `BatchFlowConfig` (`FlowOptimalityCheck` != `.unset`,
  with `max_augmentations` bounding both direct 3-hop pushes and Dinic
  blocking-flow BFS phases). For `TariffTranche`, tranches sharing a
  `slot_index` must arrive in non-decreasing `price_per_kwh` order (never
  auto-sorted) with exact `sum(capacity_kw) <= available_capacity_kw`; when
  tranches are provided for a slot, their sum defines that slot's effective
  dispatchable power capacity. Under `.primal_and_dual`, a single-pass
  `O(V + E)` BFS reduced-cost dual potential certificate verifies global
  optimality across every strictly positive (`> 0.0`) residual arc before
  returning `BatchSchedule`, and per-job conservation is checked with Neumaier
  compensated summation directly over the emitted public allocations against
  `min(conservation_tol_kwh, 1e-9 * job.energy_kwh)` with exact IEEE-754 floored
  sub-interval/tranche capacities (`cap_kwh <= (cap_kw * dt_sec) / 3600 < nextafter(cap_kwh, +Inf)`
  via exact 128-bit integer comparison across all finite `f64` and `u64` durations),
  159-bit compensated cumulative sink usage,
  and exact binary64 pre-solve aggregate capacity checks (for exact dyadic
  products such as 1800s/3600s/5400s/7200s, binary64 demand sums are compared
  strictly against slot capacity without implicit decimal slack—for example,
  `f64(0.1) + f64(0.2) > f64(0.3)` or `0.1 * 3.0` kWh into three exact `0.1` kW
  x 1h slots fails closed with `err_infeasible` in both `plan_batch_lp` and
  `plan_batch_flow`). On saturated zero-cost slots at 100 MW+ scale,
  `plan_batch_lp` may fail closed with `err_solver_failed` when simplex ULP
  overshoot triggers the cost-sensitivity guard; `plan_batch_flow` is the exact
  high-scale planner.
- **Boundary:** `Planner` computes schedules only; it never spawns OS processes
  or mutates external job queues.

## 2. Public Types & Functions

- **Error codes:** `err_invalid_config = 170501`, `err_uninitialized = 170502`,
  `err_invalid_input = 170503`, `err_canceled = 170504`,
  `err_deadline_exceeded = 170505`, `err_stale_forecast = 170506`,
  `err_infeasible = 170507`, `err_limit_exceeded = 170508`,
  `err_solver_failed = 170509`, `err_invalid_forecast = 170510`, `err_future_timestamp = 170511`
- **Bounds:** `max_forecast_slots = 16_384`, `max_batch_jobs = 64`,
  `max_lp_variables = 2048`, `max_lp_constraints = 2048`,
  `max_flow_jobs = 512`, `max_flow_subintervals = 4096`,
  `max_flow_edges = 131_072`, `max_tariff_tranches_per_slot = 16`
- **Enums (`.unset = 0`):**
  - `FlexibilityKind`: `unset`, `inflexible_immediate`, `deferrable_window`, `interruptible_slots`
  - `StaleForecastPolicy`: `unset`, `fail_closed`, `fallback_immediate`, `fallback_baseline_slot`
  - `UncertaintyPolicy`: `unset`, `expected_mean`, `upper_confidence_robust`
  - `FallbackReason`: `none`, `stale_forecast`, `below_min_savings`, `inflexible_job`
  - `FlowOptimalityCheck`: `unset`, `primal_only`, `primal_and_dual`
- **Value & config types (with `.validate() !`):**
  - `ForecastSlot` (`start_sec i64`, `end_sec i64`, `gco2e_per_kwh f64`, `uncertainty_rel f64`, `price_per_kwh f64`, `has_price bool`, `available_capacity_kw f64`)
  - `ForecastConfig` (`region carbon.Region`, `accounting_method carbon.AccountingMethod`, `source_tag string`, `issued_at clock.Timestamp`, `max_age_sec i64`, `timezone tsched.TimezoneSpec` [validated fixed-offset], `slots []ForecastSlot`)
  - `FlexibleJob` (overflow-safe unsigned window span + `energy_kwh <= power_kw * duration_h`)
  - `CostModel`, `SchedulePolicy`, `ScheduleDecision` (carrying `accounting_method`), `SlotAllocation`
  - `TariffTranche` (`slot_index int`, `capacity_kw f64`, `price_per_kwh f64`), `BatchFlowConfig` (`max_jobs`, `max_subintervals`, `max_edges`, `max_augmentations`, `conservation_tol_kwh`, `optimality_check`)
- **Owning types (`destroy()` required under `-gc none`):**
  - `Forecast` (`new_forecast`, `is_valid`, `slot_count`, `slot_at`, `is_fresh(as_of clock.Timestamp) !bool`, `destroy`)
  - `BatchSchedule` (`is_valid`, `allocation_count`, `allocation_at`, `accounting_method`, `total_carbon_gco2e`, `total_cost`, `max_conservation_residual_kwh`, `destroy`)
- **Planner, LP & min-cost flow batch entrypoints:**
  - `Planner` (`new_planner`, `is_valid`, `choose(ctx &bctx.Context, job FlexibleJob, forecast &Forecast, as_of clock.Timestamp) !ScheduleDecision`)
  - `plan_batch_lp(ctx &bctx.Context, planner Planner, jobs []FlexibleJob, forecast &Forecast, as_of clock.Timestamp) !BatchSchedule`
  - `plan_batch_flow(ctx &bctx.Context, planner Planner, jobs []FlexibleJob, forecast &Forecast, as_of clock.Timestamp, cfg BatchFlowConfig) !BatchSchedule`
  - `plan_batch_flow_piecewise(ctx &bctx.Context, planner Planner, jobs []FlexibleJob, forecast &Forecast, as_of clock.Timestamp, tranches []TariffTranche, cfg BatchFlowConfig) !BatchSchedule`
