# energy

[![CI](https://img.shields.io/github/actions/workflow/status/radoxv/energy/ci.yml?branch=main&label=CI&style=flat-square)](https://github.com/radoxv/energy/actions/workflows/ci.yml)
![V 0.5.3](https://img.shields.io/badge/V-0.5.3-5D87BF?style=flat-square)
[![License: MIT](https://img.shields.io/badge/license-MIT-455A64?style=flat-square)](LICENSE)
[![Sponsor](https://img.shields.io/badge/sponsor-rad--ox-EA4AAA?style=flat-square&logo=githubsponsors)](https://github.com/sponsors/rad-ox)

Energy metering, Software Carbon Intensity (SCI) accounting, cooperative
energy budgets, capability-gated power/DVFS control, carbon-aware scheduling,
LP grid dispatch simulation, and embedded sleep/battery profiles for V.

- **Missing meters are never zero:** unavailable sensors, thermal readers, or batteries return explicit errors or `.unknown`/`.unavailable` states instead of `0 J`, `0 W`, or `0%`.
- **No overlapping double-counting:** `MeasureScope` tracks acyclic domain ancestry (`system` → `package` → `core`) and rejects ancestor/descendant overlap.
- **GC and `-gc none`:** owning meters, budgets, controllers, and plans clean up via `destroy()`; Linux CI checks 0 leaks under ASan/LSan/UBSan.

## Installation

Install into `VMODULES` (`v install https://github.com/radoxv/energy`), or
declare direct dependencies in `v.mod` (exact tested refs including transitive
deps live in [`.github/workflows/ci.yml`](.github/workflows/ci.yml)):

<details>
<summary><code>v.mod</code> dependencies (11 entries)</summary>

```v
Module {
	name: 'my_app'
	version: '0.1.0'
	dependencies: [
		'https://github.com/radoxv/energy',
		'https://github.com/radoxv/base',
		'https://github.com/radoxv/bench',
		'https://github.com/radoxv/check',
		'https://github.com/radoxv/embedded',
		'https://github.com/radoxv/flow',
		'https://github.com/radoxv/kernels',
		'https://github.com/radoxv/linalg',
		'https://github.com/radoxv/observe',
		'https://github.com/radoxv/security',
		'https://github.com/radoxv/tasks',
	]
}
```

</details>

For verified multi-module installation from pinned release tarballs, see the
[organization distribution guide](https://github.com/radoxv/.github/blob/main/README.md#ecosystem-bill-of-materials-bom-and-clean-room-smoke-test)
([`ecosystem/versions.json`](https://github.com/radoxv/.github/blob/main/ecosystem/versions.json)
and [`tools/bootstrap_vmodules.py`](https://github.com/radoxv/.github/blob/main/tools/bootstrap_vmodules.py)).

## Quick Start

Read a differential energy sample from a wrap-aware counter and compute a
Software Carbon Intensity (SCI) report:

```v
module main

import base.clock
import base.errors
import energy
import energy.carbon

struct FakeMeter {
mut:
	step int
}

fn read_meter(ud voidptr) !energy.RawCounterSample {
	mut st := unsafe { &FakeMeter(ud) }
	st.step++
	return if st.step == 1 {
		energy.RawCounterSample{ raw_ticks: 1000, mono_ns: 1_000_000_000, clock_domain_id: 1, quality: .direct_calibrated }
	} else {
		energy.RawCounterSample{ raw_ticks: 4600, mono_ns: 3_000_000_000, clock_domain_id: 1, quality: .direct_calibrated }
	}
}

fn run() ! {
	pkg := energy.new_domain(1, .package, 0, false)!
	mut st := FakeMeter{}
	mut meter := energy.new_meter(energy.MeterConfig{
		domain:                      pkg
		counter:                     energy.CounterSpec{
			width_bits: 32, max_raw: u64(0xffffffff), joules_per_tick: 0.01
			wrap_policy: .single_wrap_modulo, max_sample_interval_ns: 60_000_000_000
		}
		read_fn:                     read_meter
		user_data:                   voidptr(&st)
		clock_domain_id:             1
		calibration_uncertainty_rel: 0.02
	})!

	r0 := meter.read()!
	r1 := meter.read()!
	sample := energy.measure_delta(r0, r1, energy.new_power_watts(2.0)!, 0.01, .net_subtract_idle_clamped)!
	assert sample.average_power()!.watts() > 0.0

	t0 := clock.new_timestamp(1_700_000_000, 0, 0, .utc_z, 0, .manual)!
	t1 := clock.new_timestamp(1_700_003_600, 0, 0, .utc_z, 0, .manual)!
	intensity := carbon.new_intensity(carbon.IntensityConfig{
		gco2e_per_kwh: 320.0, uncertainty_rel: 0.05
		region: carbon.Region{ code: 'EU-IT-NORTH', boundary_kind: .grid_zone }
		window: carbon.new_time_window(t0, t1)!, method: .location_based
		source_tag: 'grid-feed-v1', max_age_sec: 3600, observed_at: t0
	})!
	sci := carbon.compute_sci(sample.net_energy, intensity, none, t0, carbon.SciConfig{
		functional_unit_count: 100.0, functional_unit_label: 'requests', freshness_policy: .require_fresh
	})!
	assert sci.sci_gco2e_per_unit > 0.0 && !sci.is_audited_ghg_inventory
}

fn main() {
	run() or {
		errors.destroy_error(err)
		eprintln('energy quick start failed')
		exit(1)
	}
}
```

See [`examples/basic/main.v`](examples/basic/main.v) for cooperative budgets,
power caps, carbon-aware scheduling, and grid dispatch (verified leak-free with
`make lsan`).

## Modules

`energy.trials` avoids colliding with `radoxv/bench`/`vlib/benchmark`, and
`energy.embedded_power` avoids colliding with `radoxv/embedded`.

| Module | Import | Summary |
| :--- | :--- | :--- |
| [Energy](docs/modules/energy.md) | `import energy` | Wrap-aware `Meter`, differential `EnergySample`, non-overlapping `MeasureScope` |
| [Trials](docs/modules/trials.md) | `import energy.trials` | Quality-equivalent energy benchmarking and 2D Pareto frontier extraction over `radoxv/bench` |
| [Budget](docs/modules/budget.md) | `import energy.budget` | Cooperative microjoule estimates, `settle()` measurements, and overshoot ledgers |
| [Carbon](docs/modules/carbon.md) | `import energy.carbon` | Freshness-checked grid `Intensity` and GSF `SciReport` accounting |
| [Power](docs/modules/power.md) | `import energy.power` | `.read_only` vs capability-gated `.authorized_write` power/DVFS caps with rollback |
| [Schedule](docs/modules/schedule.md) | `import energy.schedule` | Carbon-aware window scheduling (cumulative integrals + binary search) and LP / bipartite min-cost flow batch allocation |
| [Grid](docs/modules/grid.md) | `import energy.grid` | Multi-interval LP dispatch simulation (`plan_dispatch` → `authorize_dispatch` → `run_dispatch`) |
| [Embedded Power](docs/modules/embedded_power.md) | `import energy.embedded_power` | Board-gated sleep/wake transitions and battery/SoC profiles |

## Scope & Limits

- **Estimates stay separate from measurements:** `energy.budget` tracks estimated reservations separately from settled measurements (`has_verified_hardware_enforcement() == false`).
- **Capability-gated writes & simulated-first dispatch:** `energy.power` writes require a bound `security.capabilities.CapabilityRegistry` and restorable prior snapshot; `energy.grid.plan_dispatch` is strictly simulated (`is_simulated_only == true`) until authorized with a `DispatchPermit`.
- **Not an audited GHG inventory:** `energy.carbon.SciReport` sets `is_audited_ghg_inventory == false`; hardware calibration and physical safety interlocks live outside this library.

## Documentation

- [Architecture & Import DAG](docs/architecture.md) · [API Design](docs/api-design.md)
- [Ownership & Lifetime (`-gc none`)](docs/ownership-lifetime.md) · [Mathematical Laws](docs/laws.md)
- [Behaviour Contracts (DRIFT)](docs/contract.md) · [Testing](docs/testing.md) · [Governance](docs/governance.md) · [Evidence](docs/evidence.md) · [Release Checklist](docs/release.md) · [Changelog](CHANGELOG.md)

## Verification & Development

Pins live in [`.v-version`](.v-version), [`tools/v-commit`](tools/v-commit),
[`vlint.toml`](vlint.toml), [`tools/drift/cli-version`](tools/drift/cli-version),
and [`.github/workflows/ci.yml`](.github/workflows/ci.yml) (8 contracts / 110
cases).

```sh
V_C_ERROR_BUG_REPORT_DISABLED=1 make check   # full local verification gate
make package                                  # reproducible source archive and SHA256SUMS in .build/dist
```

<details>
<summary>Individual verification targets</summary>

`make check-imports`, `make check-docs`, `make ext-probe`, `make fmt`, `make vet` (native production, test, and example files), `make test`, `make lsan`, `make lint`, `make bridge-provenance`, `make drift-check`, `make drift-sweep`, and `make drift-gate`.

</details>

Shared CI in [`radoxv/.github`](https://github.com/radoxv/.github) runs docs
checks, native Linux/Windows tests, Linux ASan/LSan/UBSan checks, `vlint`, and
DRIFT schema validation. The mutation-backed DRIFT gate runs locally and on
protected releases.

## Community & Support

- [Contributing](https://github.com/radoxv/.github/blob/main/CONTRIBUTING.md) · [Code of Conduct](https://github.com/radoxv/.github/blob/main/CODE_OF_CONDUCT.md)
- [Support](https://github.com/radoxv/.github/blob/main/SUPPORT.md) · [Security reporting](.github/SECURITY.md) · [Changelog](CHANGELOG.md)
- Sponsor development on GitHub Sponsors: [rad-ox](https://github.com/sponsors/rad-ox)

## License

MIT — see [`LICENSE`](LICENSE).
