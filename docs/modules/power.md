# Module Specification — `energy.power` (Layer 1)

- **V6 Surface:** `energy.power` (P2)
- **Error Range:** `170400..170499`
- **Runtime Imports:** `energy`, `base.errors`, `kernels.cpu`, `kernels.units`, `math`, `security`, `security.capabilities`
- **DRIFT Contract:** [`.drift/contracts/energy-power.toml`](../../.drift/contracts/energy-power.toml) (12 cases)

## 1. Purpose & Honest Boundaries

Explicit read-only device power telemetry (`DeviceStatus`, `ThermalSensor`),
trusted-authority capability-authorized `PowerCap` and DVFS `FrequencyPolicy`
actuation over zero-boxing OS/hardware provider adapters (`user_data` last),
strict controller hardware limit enforcement, and explicit prior-state restore.

- **Boundary:** `.unset` fails closed; `.read_only` rejects every write (`err_read_only`) with zero callback invocations.
- **Boundary:** `.authorized_write` binds a specific trusted
  `security.capabilities.CapabilityRegistry` at construction and requires a
  live `capabilities.right_write` token on canonical `required_scope`
  (`security.is_canonical_path`) before invoking any write or restore callback.
- **Boundary:** no universal tuning—every governor must be in
  `supported_governor_mask`, and every cap must fall within the controller's
  `[min_cap_watts, max_cap_watts]` and have a valid prior snapshot for restore.
- **Boundary:** `ThermalSensor.quality == .unavailable` fails closed
  (`err_sensor_unavailable`), never fabricating `0 °C`; `DevicePowerState.unknown`
  is strictly distinct from `.active`.

## 2. Public Types & Functions

- **Error codes:** `err_invalid_config = 170401`, `err_uninitialized = 170402`,
  `err_invalid_input = 170403`, `err_read_only = 170404`,
  `err_unauthorized = 170405`, `err_out_of_hardware_bounds = 170406`,
  `err_unsupported_governor = 170407`, `err_no_restore_state = 170408`,
  `err_sensor_unavailable = 170409`, `err_provider_failed = 170410`,
  `err_domain_mismatch = 170411`, `err_closed = 170412`
- **Enums (`.unset = 0`):** `AccessMode`, `DevicePowerState`, `FrequencyGovernor`
- **Helpers:** `governor_bit(g FrequencyGovernor) u32`, `all_governor_bits`
- **Callbacks (zero-boxing, `user_data` last):**
  - `StatusReadFn = fn (voidptr) !DeviceStatus`
  - `ApplyCapFn = fn (PowerCap, voidptr) !PowerCap`
  - `ApplyFreqFn = fn (FrequencyPolicy, voidptr) !FrequencyPolicy`
- **Value & config types (with `.validate() !`):**
  - `PowerCap`, `ThermalSensor` (using single-source `quality energy.MeasurementQuality`), `FrequencyPolicy`, `DeviceStatus`, `PowerCapReceipt` (`previous_cap`, `applied_cap`, `restore_available`), `ControllerConfig` (binding `authority &capabilities.CapabilityRegistry` and canonical `required_scope`)
- **Owning type (`destroy()` required under `-gc none`):**
  - `PowerController` (`new_controller`, `is_valid`, `access_mode`, `has_cap_restore`, `has_freq_restore`, `status`, `apply_power_cap`, `restore_power_cap`, `apply_frequency_policy`, `restore_frequency_policy`, `close`, `destroy`)
- **Host helper:** `host_cpu_topology() cpu.Topology`
