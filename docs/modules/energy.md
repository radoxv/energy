# Module Specification — `energy` (Root, Layer 0)

- **V6 Surface:** `energy` (P2)
- **Error Range:** `170000..170099`
- **Runtime Imports:** `base.clock`, `base.errors`, `kernels.units`, `math`, `observe.meters`, `sync.stdatomic`, `time`
- **DRIFT Contract:** [`.drift/contracts/energy-core.toml`](../../.drift/contracts/energy-core.toml) (12 cases)

## 1. Purpose & Honest Boundaries

Provides normalized energy (`J`, `kWh`) and power (`W`, `kW`) values (returning
`NaN` when invalid so an uninitialized zero value never prints `0.0`), zero-heap
inline `Tag` labels, hierarchical `Domain` and non-overlapping `MeasureScope`
over differential `EnergySample`s (preserving worst-case provenance in
`ScopeTotal`), counter wrap-around `Meter` with `max_sample_interval_ns` and
meter/generation-bound `Reading`s, differential `measure_delta`, and an
`observe.meters` instrumentation bridge.

- **Boundary:** `is_physical_hardware_calibrated()` returns `false`; physical
  RAPL/IPMI/external meter calibration is the provider's responsibility.
- **Boundary:** `MeasurementQuality.unavailable` is the single source of
  unavailability and fails closed (`err_unavailable`), never returning `0 J`.
- **Boundary:** `.single_wrap_modulo` requires `max_sample_interval_ns > 0` to
  bound multi-wrap risk; reads exceeding that interval fail closed (`err_counter_wrap`).

## 2. Public Types & Constants

- `pub const version = '0.1.0'`
- `pub const joules_per_kwh = 3_600_000.0`
- `pub const max_tag_len = 32`
- **Error codes:** `err_invalid_config = 170001`, `err_uninitialized = 170002`,
  `err_invalid_input = 170003`, `err_nan_or_inf = 170004`,
  `err_unavailable = 170005`, `err_clock_regression = 170006`,
  `err_clock_domain_mismatch = 170007`, `err_counter_wrap = 170008`,
  `err_overlapping_domains = 170009`, `err_domain_mismatch = 170010`,
  `err_invalid_duration = 170011`, `err_underflow = 170012`,
  `err_overflow = 170013`, `err_buffer_too_small = 170014`,
  `err_provider_failed = 170015`, `err_limit_exceeded = 170016`
- **Enums (`.unset = 0`, fail-closed):**
  - `DomainKind`, `MeasurementQuality`, `WrapPolicy`, `IdlePolicy`
- **Value types (zero heap):**
  - `Tag` (`new_tag`, `is_empty`, `len`, `equals`, `equals_str`, `format_into(mut dst []u8) !int`)
  - `Energy` (`new_energy_joules`, `energy_from_kwh`, `energy_from_quantity`, `is_valid`, `joules` [NaN if invalid], `kwh` [NaN if invalid], `to_quantity`, `add`, `sub`)
  - `Power` (`new_power_watts`, `power_from_kw`, `power_from_quantity`, `is_valid`, `watts` [NaN if invalid], `kilowatts` [NaN if invalid], `to_quantity`, `energy_over`)
  - `Domain` (`new_domain`, `is_valid`, `equals`)
  - `CounterSpec` (`width_bits`, `max_raw`, `joules_per_tick`, `wrap_policy`, `max_sample_interval_ns`; `.validate() !`)
  - `RawCounterSample` (`raw_ticks`, `mono_ns`, `clock_domain_id`, `quality`, `has_wall_time`, `wall_time`)
  - `MeterReadFn = fn (voidptr) !RawCounterSample`
  - `MeterConfig` (`domain`, `counter`, `read_fn`, `user_data`, `clock_domain_id`, `calibration_uncertainty_rel`; `.validate() !`)
  - `Reading` (`meter_id`, `baseline_gen`, `domain`, `energy`, `delta_energy`, `has_delta`, `raw_ticks`, `mono_ns`, `clock_domain_id`, `quality`, `wrapped`, `uncertainty_rel`, `has_wall_time`, `wall_time`)
  - `EnergySample` (`domain`, `gross_energy`, `net_energy`, `idle_energy`, `start_mono_ns`, `end_mono_ns`, `duration_ns`, `clock_domain_id`, `idle_policy`, `quality`, `uncertainty_rel`; `average_power() !Power`, `gross_average_power() !Power`)
  - `ScopeTotal` (`gross_energy`, `net_energy`, `worst_quality`, `uncertainty_rel`, `domain_count`, `clock_domain_id`)
  - `Meter` (`new_meter`, `is_valid`, `domain`, `has_reading`, `wrap_count`, `read`, `reset_baseline`)
- **Owning type (`destroy()` required under `-gc none`):**
  - `MeasureScope` (`new_measure_scope`, `is_valid`, `len`, `contains_domain`, `is_ancestor`, `sum_non_overlapping(samples []EnergySample) !ScopeTotal`, `destroy`)
- **Functions:**
  - `counter_delta_ticks(prev_raw u64, next_raw u64, spec CounterSpec) !(u64, bool)`
  - `measure_delta(start Reading, end Reading, idle_power Power, idle_uncertainty_rel f64, policy IdlePolicy) !EnergySample`
  - `record_sample_to_meters(reg &meters.MeterRegistry, energy_h meters.GaugeHandle, power_h meters.GaugeHandle, labels []meters.Label, sample EnergySample) !`
  - `is_physical_hardware_calibrated() bool`

## 3. Key Invariants

- Non-negative finite energy/power; negative, NaN, `+-Inf`, or overflow values fail closed.
- `Meter.read()` rejects unavailable readings, `clock_domain_id` mismatches, monotonic regressions (`mono_ns < prev_mono_ns`), `raw_ticks > max_raw`, and wraps under `.reject_wrap` without mutating internal meter state.
- `MeasureScope.sum_non_overlapping` rejects duplicate domain IDs, unknown domains, and any pair where one domain is an ancestor of another.
- `EnergySample.average_power()` requires `duration_ns > 0`.
