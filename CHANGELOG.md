# Changelog

All notable changes to `radoxv/energy` are documented in this file.

## [Unreleased]

- No unreleased changes since `0.1.0`.

## 0.1.0

- Root module `energy` (`170000..170099`): validated `Energy`/`Power`
  (returning `NaN` when invalid), zero-heap `Tag`, `Domain`, acyclic
  `MeasureScope` over differential `EnergySample` returning provenance-preserving
  `ScopeTotal`, `CounterSpec` with `max_sample_interval_ns` and 64-bit-safe
  wrap delta, meter/generation-bound `Reading`, error-atomic `Meter`, and
  `observe.meters` export.
- Submodule `energy.trials` (`170100..170199`, V6 `energy.bench` P1):
  fail-closed `.unset`-first policies (`MeterQualityPolicy`,
  `DomainMatchPolicy`, `EnergyBasis`), `bench.analysis`-aligned CI/bootstrap
  validation, quality-equivalent baseline comparison rejecting unchecked or
  `.higher_is_better` configs.
- Submodule `energy.budget` (`170200..170299`, V6 `energy.budget`):
  `acquire()` / `settle()` / `release()` cooperative microjoule accounting
  with conservative ceiling/floor quantization, policy-owned thermal level &
  freshness gating, fail-closed `QualityFloorPolicy`, provenance-checked
  settlement, `Reservation.close()`, and honest `has_verified_hardware_enforcement() == false`.
- Submodule `energy.carbon` (`170300..170399`, V6 `energy.carbon`):
  overflow-safe `TimeWindow`, separate stale vs future-dated intensity checks,
  per-method `EmbodiedSpec` validation, GSF `SciReport` controlled solely by
  `?EmbodiedSpec`, and `kernels.stats.Moments` aggregation.
- Submodule `energy.power` (`170400..170499`, V6 `energy.power`): explicit
  `.read_only` / `.authorized_write` `PowerController` binding a trusted
  `security.capabilities.CapabilityRegistry` and canonical `required_scope`,
  `apply_*` / `restore_*` lifecycle, controller hardware bounds, and
  single-source `MeasurementQuality` `ThermalSensor`.
- Submodule `energy.schedule` (`170500..170599`, V6 `energy.schedule`):
  `energy.carbon`-tagged `Forecast`, overflow-safe `FlexibleJob` validation,
  strict stale-first / non-deferral precedence, fixed-offset `tasks.schedule`
  timezone validation, and bounded `linalg.optimize` LP `plan_batch_lp`.
- Submodule `energy.grid` (`170600..170699`, V6 `energy.grid`): borrowed
  `[]&Load` multi-interval LP `plan_dispatch` with per-load `LoadAllocation`
  and `energy.carbon` provenance, strictly separated `authorize_dispatch`
  (pure `DispatchPermit`) and `run_dispatch` over a bound `DispatchAuthority`.
- Submodule `energy.embedded_power` (`170700..170799`, V6 `embedded.power`):
  `embedded.board.Board` `.low_power_sleep` + rule capability gating,
  clock-domain-checked `WakeEvent`, `has_soc` `BatteryState` +
  `energy.power.ThermalSensor` bridge, and overflow-checked `(from, to)`
  `estimate_sleep_energy`.
- Full unit, negative, boundary, independent-oracle law suites (`*_test.v`,
  `*_laws_test.v`), runnable 8-module `examples/basic`, and 8 owner-approved
  DRIFT 0.3 contracts (96 cases). Native suites, `examples/basic`, and
  `ext-probe` are verified under `-gc none` with 0 leaks under GCC
  ASan/LSan/UBSan and 0 `vlint` diagnostics (dev-only `tools/drift/` bridge
  files are excluded from production LSan/vlint claims).
