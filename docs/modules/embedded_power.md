# Module Specification — `energy.embedded_power` (Layer 2, V6 `embedded.power`)

- **V6 Surface:** `embedded.power` (P2) — named `energy.embedded_power` to avoid shadowing `radoxv/embedded`
- **Error Range:** `170700..170799`
- **Runtime Imports:** `energy`, `energy.power`, `base.errors`, `base.resources`, `embedded`, `embedded.board`, `kernels.units`, `math`
- **DRIFT Contract:** [`.drift/contracts/energy-embedded-power.toml`](../../.drift/contracts/energy-embedded-power.toml) (12 cases)

## 1. Purpose & Honest Boundaries

Board-capability-gated embedded sleep-mode transitions (always enforcing
`board.CapabilityKind.low_power_sleep` for sleep targets plus rule-specific
capabilities), observable wake-source attribution with clock-domain checking,
calibrated battery observation with explicit `has_soc` and
`energy.power.ThermalSensor` bridge, and strict separation of measured wake
energy vs estimated sleep energy (`base.resources.Cost`).

- **Boundary:** only capabilities explicitly declared `.supported` on
  `embedded.board.Board` are permitted; `.unknown` and `.unsupported` fail closed.
- **Boundary:** unknown or unavailable battery telemetry returns explicit
  errors or `has_soc == false`—never `0%` SoC or `0 mV`.
- **Boundary:** `estimate_sleep_energy(from, to, duration_ns)` always returns
  `resources.CostKind.estimated` using overflow-checked ceiling microjoule
  arithmetic, whereas `wake_energy_cost` returns `.measured` only when
  `WakeEvent.has_measured_energy` is `true`, and `.unavailable` otherwise.

## 2. Public Types & Functions

- **Error codes:** `err_invalid_config = 170701`, `err_uninitialized = 170702`,
  `err_invalid_input = 170703`, `err_unsupported_capability = 170704`,
  `err_invalid_transition = 170705`, `err_unsupported_wake_source = 170706`,
  `err_battery_unavailable = 170707`, `err_invalid_battery_state = 170708`,
  `err_provider_failed = 170709`, `err_clock_domain_mismatch = 170710`,
  `err_closed = 170711`, `err_overflow = 170712`
- **Enums (`.unset = 0`):** `SleepMode` (`to_embedded_power_state`), `WakeSource` (`wake_source_bit`, `all_wake_source_bits`), `BatteryHealth`
- **Callbacks (zero-boxing, `user_data` last):**
  - `SleepEnterFn = fn (SleepMode, u32, voidptr) !WakeEvent`
  - `BatteryReadFn = fn (voidptr) !BatteryState`
- **Value & config types (with `.validate() !`):**
  - `BatteryState` (`has_soc`, `is_known_soc`, `power_watts_signed`, `temperature_quantity`), `SleepTransitionRule` (unique `(from, to)` and defined wake bits), `WakeEvent` (including `clock_domain_id`), `DevicePowerConfig`
- **Owning type (`destroy()` required under `-gc none`):**
  - `DevicePower` (`new_device_power`, `is_valid`, `current_mode`, `last_wake`, `can_transition`, `enter_sleep`, `battery`, `estimate_sleep_energy(from, to, duration_ns)`, `close`, `destroy`)
- **Helpers:** `wake_energy_cost(ev WakeEvent) resources.Cost`, `battery_thermal_sensor(b BatteryState, sensor_id u32, critical_celsius f64) !power.ThermalSensor`
