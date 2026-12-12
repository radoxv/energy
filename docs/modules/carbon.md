# Module Specification — `energy.carbon` (Layer 1)

- **V6 Surface:** `energy.carbon` (P2)
- **Error Range:** `170300..170399`
- **Runtime Imports:** `energy`, `base.clock`, `base.errors`, `kernels`, `kernels.stats`, `kernels.units`, `math`
- **DRIFT Contract:** [`.drift/contracts/energy-carbon.toml`](../../.drift/contracts/energy-carbon.toml) (12 cases)

## 1. Purpose & Honest Boundaries

Deterministic operational carbon emissions (`E * I`), embodied hardware
emissions allocation (`M`), Green Software Foundation Software Carbon Intensity
(`SCI = ((E * I) + M) / R`), and streaming intensity aggregation over
`kernels.stats.Moments`. All value types use inline `energy.Tag` labels so pure
carbon computations allocate **zero heap bytes**.

- **Boundary:** `SciReport.is_audited_ghg_inventory` is always `false`;
  emissions depend strictly on caller-supplied grid intensity factors,
  allocation methods, and system boundaries.
- **Boundary:** `TimeWindow` preserves RFC3339 offsets from `base.clock.Timestamp`
  and compares instants by exact UTC epoch + nanoseconds.

## 2. Public Types & Functions

- **Error codes:** `err_invalid_config = 170301`, `err_uninitialized = 170302`,
  `err_invalid_input = 170303`, `err_nan_or_inf = 170304`,
  `err_invalid_window = 170305`, `err_stale_intensity = 170306`,
  `err_invalid_functional_unit = 170307`, `err_region_mismatch = 170308`,
  `err_method_mismatch = 170309`,   `err_empty_samples = 170310`, `err_overflow = 170311`, `err_future_timestamp = 170312`
- **Enums (`.unset = 0`):**
  - `AccountingMethod`: `unset`, `location_based`, `market_based_residual`, `marginal`
  - `BoundaryKind`: `unset`, `grid_zone`, `country`, `datacenter`, `microgrid`
  - `AllocationMethod`: `unset`, `time_share`, `resource_share`, `time_and_resource_share`
  - `FreshnessPolicy`: `unset`, `require_fresh`, `allow_stale`
- **Value & config types:**
  - `Region` (`code string`, `boundary_kind BoundaryKind`; `.validate() !`)
  - `TimeWindow` (`new_time_window(start clock.Timestamp, end clock.Timestamp) !TimeWindow`, `is_valid`, `duration_seconds`)
  - `IntensityConfig` (`gco2e_per_kwh`, `uncertainty_rel`, `region`, `window`, `method`, `source_tag`, `max_age_sec`, `observed_at`; `.validate() !`)
  - `Intensity` (`new_intensity`, `is_valid`, `is_fresh(as_of clock.Timestamp) !bool`, `region_tag`, `source_tag_value`)
  - `OperationalEmissions` (`energy_kwh`, `intensity_gco2e_per_kwh`, `gco2e`, `lower_gco2e`, `upper_gco2e`, `method`, `region_tag`; `to_grams_quantity() !units.Quantity`, `to_kilograms_quantity() !units.Quantity`)
  - `EmbodiedSpec` (`total_embodied_gco2e`, `expected_lifespan_sec`, `active_duration_sec`, `reserved_resource_share`, `method`, `assumptions_tag`; `.validate() !`)
  - `EmbodiedAllocation` (`gco2e`, `time_ratio`, `resource_share`, `method`, `assumptions_tag`)
  - `SciConfig` (`functional_unit_count`, `functional_unit_label`, `freshness_policy`; embodied inclusion is controlled solely by `embodied ?EmbodiedSpec` on `compute_sci`)
  - `SciReport` (`operational`, `embodied`, `has_embodied`, `total_gco2e`, `sci_gco2e_per_unit`, `sci_lower_gco2e_per_unit`, `sci_upper_gco2e_per_unit`, `functional_unit_count`, `functional_unit_tag`, `is_audited_ghg_inventory`)
  - `IntensityStats` (`count`, `mean_gco2e_per_kwh`, `min_gco2e_per_kwh`, `max_gco2e_per_kwh`, `std_dev_gco2e_per_kwh`, `region_tag`, `method`)
- **Operations:**
  - `compute_operational(usage energy.Energy, intensity Intensity, as_of clock.Timestamp, policy FreshnessPolicy) !OperationalEmissions`
  - `compute_embodied(spec EmbodiedSpec) !EmbodiedAllocation`
  - `compute_sci(usage energy.Energy, intensity Intensity, embodied ?EmbodiedSpec, as_of clock.Timestamp, cfg SciConfig) !SciReport`
  - `aggregate_intensities(samples []Intensity) !IntensityStats`
