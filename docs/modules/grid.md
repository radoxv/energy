# Module Specification — `energy.grid` (Layer 2)

- **V6 Surface:** `energy.grid` (P2)
- **Error Range:** `170600..170699`
- **Runtime Imports:** `energy`, `energy.carbon`, `base.clock`, `base.context as bctx`, `base.errors`, `flow.telemetry`, `kernels.units`, `linalg.optimize`, `math`, `security`, `security.capabilities`
- **DRIFT Contract:** [`.drift/contracts/energy-grid.toml`](../../.drift/contracts/energy-grid.toml) (12 cases)

## 1. Purpose & Honest Boundaries

Industrial flexible-load dispatch simulation and grid energy telemetry built on
`flow.telemetry.Sample`, `linalg.optimize` linear programming, `energy.carbon`
provenance, and strictly separated `authorize_dispatch` / `run_dispatch` over a
construction-bound `DispatchAuthority`.

- **Boundary:** `plan_dispatch` is **strictly simulated**: every returned
  `DispatchPlan` sets `is_simulated_only == true`, records per-load
  `LoadAllocation`s, `site_scope_tag`, `horizon_start`, and `accounting_method`,
  and never invokes an actuator.
- **Boundary:** `authorize_dispatch` evaluates authority identity, scope match,
  plan freshness against `as_of`, and live `capabilities.right_exec`, producing
  a `DispatchPermit` with **zero side effects**.
- **Boundary:** external execution occurs solely via `run_dispatch` given a
  valid fresh `DispatchPermit` matching the bound `DispatchAuthority` and `DispatchPlan`.
- **Boundary:** sign conventions (`SignConvention`) and units (`kW`, `kWh`) are
  explicit; bad-quality telemetry samples fail closed and never coerce to `0`.

## 2. Public Types & Functions

- **Error codes:** `err_invalid_config = 170601`, `err_uninitialized = 170602`,
  `err_invalid_input = 170603`, `err_canceled = 170604`,
  `err_deadline_exceeded = 170605`, `err_bad_telemetry_quality = 170606`,
  `err_dimension_mismatch = 170607`, `err_stale_forecast = 170608`,
  `err_infeasible = 170609`, `err_solver_failed = 170610`,
  `err_unauthorized = 170611`, `err_actuation_failed = 170612`,
  `err_limit_exceeded = 170613`, `err_future_timestamp = 170614`,
  `err_stale_plan = 170615`
- **Enums (`.unset = 0`):** `SignConvention`, `LoadKind`
- **Callback (zero-boxing, `user_data` last):** `DispatchActuateFn = fn (&DispatchPlan, voidptr) !u64`
- **Value & config types (with `.validate() !`):**
  - `MeterReading`, `LoadConfig` (kind-specific `required_kwh` checks), `TariffConfig` (enforcing `export <= import`), `StorageState` (enforcing zero rates when `capacity_kwh == 0`), `GridForecastConfig` (carrying `carbon.Region`, `carbon.AccountingMethod`, `horizon_start`), `GridConstraints` (binding canonical `site_scope`), `DispatchInterval`, `LoadAllocation`, `DispatchAuthorityConfig`, `DispatchPermit`, `DispatchReceipt`
- **Owning types (`destroy()` required under `-gc none`):**
  - `Load`, `Tariff`, `GridForecast`, `DispatchPlan` (`interval_at`, `load_allocation_count`, `load_allocation_at`, `destroy`), `DispatchAuthority` (`new_dispatch_authority`, `is_valid`, `destroy`)
- **Operations:**
  - `plan_dispatch(ctx &bctx.Context, loads []&Load, storage StorageState, tariff &Tariff, forecast &GridForecast, constraints GridConstraints, as_of clock.Timestamp) !DispatchPlan`
  - `authorize_dispatch(auth &DispatchAuthority, plan &DispatchPlan, mut reg capabilities.CapabilityRegistry, tok capabilities.CapabilityToken, as_of clock.Timestamp) !DispatchPermit`
  - `run_dispatch(mut auth DispatchAuthority, plan &DispatchPlan, permit DispatchPermit, mut reg capabilities.CapabilityRegistry, as_of clock.Timestamp) !DispatchReceipt` (re-verifies live `right_exec` revocation, single-use plan consumption, and plan freshness)
