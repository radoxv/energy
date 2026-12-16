# Ownership, Lifetime, and `-gc none` Discipline — `radoxv/energy`

Every module in `radoxv/energy` compiles and passes tests under both default
Boehm GC and `-gc none` with **0 leaks** verified by Linux GCC ASan/LSan/UBSan
(`make lsan` and `make ext-probe`).

## 1. Single-Owner Value vs Owning Resource Classification

| Module | Zero-Heap Value Types | Owning Types (`destroy()` required under `-gc none`) |
| --- | --- | --- |
| `energy` | `Tag`, `Energy`, `Power`, `Domain`, `CounterSpec`, `RawCounterSample`, `Reading`, `EnergySample`, `ScopeTotal`, `Meter` | `MeasureScope` |
| `energy.trials` | `Uncertainty`, `TrialSample`, `EnergyComparison`, `ParetoCandidate`, `ParetoConfig`, `ParetoPoint` | `EnergyReport`, `EnergyBaseline`, `ParetoFrontier` |
| `energy.budget` | `ThermalState`, `QualityFloor`, `Estimate`, `EnergyLimit`, `SettlementReport`, `BudgetSnapshot` | `EnergyBudget`, `Reservation` (`settle()`, `release()`, or `close()`) |
| `energy.carbon` | `TimeWindow`, `Intensity`, `OperationalEmissions`, `EmbodiedAllocation`, `SciReport`, `IntensityStats` (output structs store inline `energy.Tag`; input structs `Region`/`IntensityConfig`/`EmbodiedSpec`/`SciConfig` borrow `string`) | None |
| `energy.power` | `PowerCap`, `ThermalSensor`, `FrequencyPolicy`, `DeviceStatus`, `PowerCapReceipt` | `PowerController` (owns cloned `required_scope` string) |
| `energy.schedule` | `ForecastSlot`, `FlexibleJob`, `CostModel`, `SchedulePolicy`, `ScheduleDecision`, `SlotAllocation`, `TariffTranche`, `BatchFlowConfig`, `Planner` | `Forecast`, `BatchSchedule` |
| `energy.grid` | `MeterReading`, `StorageState`, `GridConstraints`, `DispatchInterval`, `LoadAllocation`, `DispatchPermit`, `DispatchReceipt` | `Load`, `Tariff`, `GridForecast`, `DispatchPlan`, `DispatchAuthority` |
| `energy.embedded_power` | `BatteryState`, `SleepTransitionRule`, `WakeEvent` | `DevicePower` (owns cloned `embedded.board.Board` and transitions slice) |

## 2. String & Slice Ownership Rules Under `-gc none`

1. **Idempotent `destroy()`:** every owning struct tracks ownership/validity
   explicitly, zeroes pointers/slices/flags on `destroy()`, and treats repeated
   `destroy()` calls as safe no-ops.
2. **Pre-sized `.noslices` arrays:** dynamic arrays constructed internally use
   explicit initial `cap` and `unsafe { arr.flags.set(.noslices) }` before
   pushing so growth never leaks superseded backing arrays (`vlint`
   `mem-append-uncapped-alloc`).
3. **Borrowed config strings vs inline output tags:** input/config structs
   (`carbon.Region`, `IntensityConfig`, `EmbodiedSpec`, `SciConfig`) borrow
   caller `string`s; output value structs (`Intensity`, `OperationalEmissions`,
   `EmbodiedAllocation`, `SciReport`, `DispatchPermit`, `DispatchReceipt`) store
   zero-heap inline `energy.Tag` (1..32 printable ASCII bytes in 4 `u64` words)
   so pure calculation outputs allocate **zero heap bytes**.
4. **Borrowed references for owning collections:** `grid.plan_dispatch` accepts
   `loads []&Load` so callers never shallow-copy owning `Load` structs into a
   temporary slice.
5. **Error cleanup:** all errors are created via `errors.new_literal(...)`
   (static literal message strings) and destroyed via `errors.destroy_error(err)`
   when caught and discarded by callers or tests.
6. **Zero-boxing provider callbacks:** hardware/external hooks (`MeterReadFn`,
   `TrialWorkloadFn`, `TrialQualityFn`, `StatusReadFn`, `ApplyCapFn`,
   `ApplyFreqFn`, `DispatchActuateFn`, `SleepEnterFn`, `BatteryReadFn`) are
   plain C-compatible function pointers with `user_data voidptr` as the **last**
   parameter (caller guarantees `user_data` outlives the controller/call).
7. **Compiler baseline traps avoided:**
   - Avoid `&T` methods returning `!R` containing owning slices/pointers
     (`schedule.plan_batch_lp` is a free function taking `Planner` by value),
     and use out-parameter extraction (`trials.pareto_candidate_from_report_into`)
     so V 0.5.3 escape analysis never heap-promotes `&EnergyReport` when callers
     append extracted candidates to `[]ParetoCandidate` under `-gc none`.
   - No `vlib/log` (`vlang/v#33871`), no `os.stat` (`vlang/v#33522`), no
     `os.mmap_open` (`vlang/v#33659`), and no narrow-result inline unwraps that
     leak under `-gc none` (`vlang/v#33658`).
   - Callers never rely on RAII for `Reservation` or `EnergyBudget`: drain
     active reservations with `settle()` or `release()` (still allowed after
     `close()`), or call `res.close()` as an idempotent fallback to prevent
     stranded `base.resources.Lease` handles under `-gc none`.
   - Dev-only DRIFT bridge files under `tools/drift/` are excluded from
     production `vlint`/`lsan` claims.

## 3. Concurrency Model

All stateful controllers (`Meter`, `EnergyBudget`, `PowerController`,
`DevicePower`, `DispatchAuthority`) are **single-owner / externally
synchronized**. Cross-thread sharing requires external synchronization by the
caller. Pure value computations hold no mutable shared global state.

## 4. Error Atomicity

Every fallible state-mutating method validates all preconditions (context,
authority identity, capabilities, bounds, freshness, quality floors, domain
hierarchy, counter monotonicity) **before** invoking provider callbacks or
committing state changes. External provider failures occurring *after* a write
callback is invoked return `err_provider_failed` / `err_actuation_failed` and
cannot roll back unknown physical hardware side effects. Multi-step allocations
use `mut ok := false; defer { if !ok { ... } }` guards.