# energy

[![CI](https://github.com/radoxv/energy/actions/workflows/ci.yml/badge.svg)](https://github.com/radoxv/energy/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![8 modules](https://img.shields.io/badge/modules-8-2ea44f.svg)](#modules)
[![GitHub Sponsors](https://img.shields.io/badge/Sponsor-rad--ox-ea4aaa?logo=githubsponsors)](https://github.com/sponsors/rad-ox)

Explicit-policy energy, carbon, power, scheduling, grid dispatch, and embedded
power library for **V**: normalized joule/watt metering with counter wrap
handling and non-overlapping domain scopes, quality-equivalent energy
benchmarking, cooperative energy budgets, GSF Software Carbon Intensity (SCI)
accounting, capability-gated power/DVFS/thermal control, carbon-aware
scheduling, multi-interval LP grid dispatch simulation, and board-capability-gated
embedded sleep/wake/battery management.

- **Mechanism strictly separated from policy:** zero values and `.unset` enum
  discriminants fail closed across every configuration, unit, wrap policy,
  idle calibration policy, thermal state, quality floor, carbon freshness rule,
  power cap, forecast fallback, grid constraint, and sleep transition. Rejected
  calls never partially mutate state.
- **No `vlib` or `VMODULES` shadowing:** V6 surface `energy.bench` lives in
  `energy.trials` (avoiding `radoxv/bench` and `vlib/benchmark`), and V6
  surface `embedded.power` lives in `energy.embedded_power` (avoiding
  `radoxv/embedded`). Coexistence is verified by `make ext-probe`.
- **Honest physical and assurance boundaries:**
  - **Missing data is never zero:** unavailable meters, missing functional-unit
    denominators, failed quality checks, unavailable thermal sensors, and
    absent/unknown batteries return explicit errors or `.unknown` /
    `.unavailable` provenance—never `0 J`, `0 W`, `0 °C`, or `0%` SoC.
  - **No double counting overlapping domains:** `energy.MeasureScope` tracks
    acyclic domain ancestry (e.g. `system` → `package` → `core`), sums
    differential `EnergySample`s on a common clock domain, rejects ancestor /
    descendant overlap, and preserves worst-case `MeasurementQuality` in `ScopeTotal`.
  - **Estimation is never conflated with measurement:** `energy.budget` tracks
    estimated microjoule leases (`acquire()`), caller-reported settled
    measurements (`settle()`), and explicit overshoot in separate ledgers
    (`has_verified_hardware_enforcement()` is always `false`);
    `energy.embedded_power` tags sleep estimates with
    `resources.CostKind.estimated` and actual wake measurements with
    `resources.CostKind.measured`.
  - **Explicit `.read_only` mode & bound-authority writes:** `energy.power`
    requires explicit `AccessMode` (`.unset` fails closed), binds a trusted
    `security.capabilities.CapabilityRegistry` at construction for
    `.authorized_write`, requires live `right_write` on a canonical scope,
    enforces controller hardware bounds, and requires a restorable prior
    snapshot (`restore_power_cap` / `restore_frequency_policy`).
  - **Simulation before authorization and execution:** `energy.grid.plan_dispatch`
    produces strictly simulated plans (`is_simulated_only == true`) with
    per-load allocations and carbon provenance; `authorize_dispatch` evaluates
    a bound `DispatchAuthority` and produces a `DispatchPermit` with zero side
    effects; `run_dispatch` executes only against a fresh valid permit.
  - **Non-audited accounting disclosure:** `energy.carbon.SciReport` sets
    `is_audited_ghg_inventory == false`; hardware calibration, grid factors,
    and external physical safety interlocks remain outside the library.
- **Dual memory mode (GC default & `-gc none`):** designed to compile and run
  under both default GC and `-gc none` with idempotent `destroy()` and zero-boxing
  provider callbacks (`make lsan`, `make ext-probe`, and `make lint` verify the
  implementation once Phase 4 lands).
- **Strictly acyclic Phase-07 DAG:** runtime dependencies are limited
  exclusively to [`radoxv/base`](https://github.com/radoxv/base),
  [`radoxv/bench`](https://github.com/radoxv/bench),
  [`radoxv/check`](https://github.com/radoxv/check),
  [`radoxv/embedded`](https://github.com/radoxv/embedded),
  [`radoxv/flow`](https://github.com/radoxv/flow),
  [`radoxv/kernels`](https://github.com/radoxv/kernels),
  [`radoxv/linalg`](https://github.com/radoxv/linalg),
  [`radoxv/observe`](https://github.com/radoxv/observe),
  [`radoxv/security`](https://github.com/radoxv/security), and
  [`radoxv/tasks`](https://github.com/radoxv/tasks) (plus permitted transitive
  lower layers pinned in [`.github/workflows/ci.yml`](.github/workflows/ci.yml)
  `v_deps`), audited by `python3 tools/check_imports.py`.

## Installation

Toolchain baseline is pinned in [`.v-version`](.v-version) and
[`tools/v-commit`](tools/v-commit); linter rules are configured in
[`vlint.toml`](vlint.toml) and executed by
[`.github/workflows/ci.yml`](.github/workflows/ci.yml). Add `radoxv/energy`
and its dependencies to your `v.mod`:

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

## Quick Start

Read a differential energy sample from a wrap-aware meter, compute a Software
Carbon Intensity (SCI) report, and settle an estimated reservation against the
measured energy under `-gc none`.

```v
module main

import base.clock
import base.context as bctx
import base.errors
import base.resources
import energy
import energy.budget
import energy.carbon

struct FakeMeterState {
mut:
	step int
}

fn read_fake_meter(user_data voidptr) !energy.RawCounterSample {
	mut st := unsafe { &FakeMeterState(user_data) }
	st.step++
	if st.step == 1 {
		return energy.RawCounterSample{
			raw_ticks:       1000
			mono_ns:         1_000_000_000
			clock_domain_id: 1
			quality:         .direct_calibrated
		}
	}
	return energy.RawCounterSample{
		raw_ticks:       4600
		mono_ns:         3_000_000_000
		clock_domain_id: 1
		quality:         .direct_calibrated
	}
}

fn run() ! {
	pkg := energy.new_domain(1, .package, 0, false)!
	mut st := FakeMeterState{}
	mut meter := energy.new_meter(energy.MeterConfig{
		domain:                      pkg
		counter:                     energy.CounterSpec{
			width_bits:             32
			max_raw:                u64(0xffffffff)
			joules_per_tick:        0.01
			wrap_policy:            .single_wrap_modulo
			max_sample_interval_ns: 60_000_000_000
		}
		read_fn:                     read_fake_meter
		user_data:                   voidptr(&st)
		clock_domain_id:             1
		calibration_uncertainty_rel: 0.02
	})!

	r0 := meter.read()!
	r1 := meter.read()!
	idle := energy.new_power_watts(2.0)!
	sample := energy.measure_delta(r0, r1, idle, 0.01, .net_subtract_idle_clamped)!
	avg_w := sample.average_power()!

	t0 := clock.new_timestamp(1_700_000_000, 0, 0, .utc_z, 0, .manual)!
	t1 := clock.new_timestamp(1_700_003_600, 0, 0, .utc_z, 0, .manual)!
	intensity := carbon.new_intensity(carbon.IntensityConfig{
		gco2e_per_kwh:   320.0
		uncertainty_rel: 0.05
		region:          carbon.Region{
			code:          'EU-IT-NORTH'
			boundary_kind: .grid_zone
		}
		window:          carbon.new_time_window(t0, t1)!
		method:          .location_based
		source_tag:      'grid-feed-v1'
		max_age_sec:     3600
		observed_at:     t0
	})!
	sci := carbon.compute_sci(sample.net_energy, intensity, none, t0, carbon.SciConfig{
		functional_unit_count: 100.0
		functional_unit_label: 'requests'
		freshness_policy:      .require_fresh
	})!

	mut eb := budget.new_budget(budget.BudgetConfig{
		limit:                   budget.EnergyLimit{
			period_ns:   60_000_000_000
			soft_joules: 40.0
			hard_joules: 100.0
		}
		enforcement:             .cooperative_accounting
		thermal_policy:          .ignore
		thermal_freshness:       .ignore
		thermal_max_age_ns:      0
		quality_floor:           budget.QualityFloor{
			policy:       .enforce_floor
			min_score:    0.95
			require_pass: true
		}
		reservation_basis:       .upper_bound
		max_active_reservations: 8
		clock_domain_id:         1
		initial_mono_ns:         1_000_000_000
	})!
	defer {
		eb.destroy()
	}

	ctx := bctx.background()
	est := budget.new_estimate(30.0, 35.0, 0.1, 1, resources.CostKind.estimated)!
	mut res := eb.acquire(&ctx, est, 0.99, true, 1_000_000_000)!
	settlement := eb.settle(mut res, sample.net_energy, sample.quality, 0.99, true)!
	println('net_j=${sample.net_energy.joules():.2f} avg_w=${avg_w.watts():.2f} sci=${sci.sci_gco2e_per_unit:.6f} overshoot_j=${settlement.reservation_overshoot_joules:.2f}')
}

fn main() {
	run() or {
		errors.destroy_error(err)
		eprintln('energy quick start failed')
		exit(1)
	}
}
```

> **Phase-3 status note:** Public interfaces, validators, examples, and DRIFT
> contracts are currently type-checked against the pinned toolchain; runtime
> implementation, native/law tests, sanitizer runs, and DRIFT bridge execution
> follow owner contract approval in Phase 4.

## Modules

| Layer | Module | V6 Surface | Error Range | Specification |
| --- | --- | --- | --- | --- |
| 0 | `energy` | `energy` (P2) | `170000..170099` | [docs/modules/energy.md](docs/modules/energy.md) |
| 1 | `energy.trials` | `energy.bench` (P1) | `170100..170199` | [docs/modules/trials.md](docs/modules/trials.md) |
| 1 | `energy.budget` | `energy.budget` (P2) | `170200..170299` | [docs/modules/budget.md](docs/modules/budget.md) |
| 1 | `energy.carbon` | `energy.carbon` (P2) | `170300..170399` | [docs/modules/carbon.md](docs/modules/carbon.md) |
| 1 | `energy.power` | `energy.power` (P2) | `170400..170499` | [docs/modules/power.md](docs/modules/power.md) |
| 2 | `energy.schedule` | `energy.schedule` (P2) | `170500..170599` | [docs/modules/schedule.md](docs/modules/schedule.md) |
| 2 | `energy.grid` | `energy.grid` (P2) | `170600..170699` | [docs/modules/grid.md](docs/modules/grid.md) |
| 2 | `energy.embedded_power` | `embedded.power` (P2) | `170700..170799` | [docs/modules/embedded_power.md](docs/modules/embedded_power.md) |

## Documentation

- [Architecture and acyclic DAG](docs/architecture.md) · [API design standard](docs/api-design.md)
- [Ownership, `-gc none`, and error atomicity](docs/ownership-lifetime.md) · [Mathematical laws and independent oracles](docs/laws.md)
- [DRIFT behavioural contracts (8 contracts / 96 cases)](docs/contract.md) · [Testing and verification strategy](docs/testing.md)
- [DRIFT governance](docs/governance.md) · [Evidence and reproducibility](docs/evidence.md) · [Release checklist](docs/release.md) · [Changelog](CHANGELOG.md)

## Verification & Development

Native CI calls the shared `radoxv/.github` workflow pinned in
[`.github/workflows/ci.yml`](.github/workflows/ci.yml). Run the local
verification suite with the pinned toolchain and Python 3.11+:

```sh
make check-imports
make check
```

Individual targets:

- `make check-imports` — strict Phase-07 per-module import allow-list and DAG cycle audit.
- `make check-docs` — version/metadata/DRIFT count/module-spec/link audit + Quick Start `-W -gc none -check`.
- `make ext-probe` — external `VMODULES` coexistence probe (`vlib/benchmark`, `radoxv/bench`, `radoxv/embedded`, `energy.*`) under GC and `-gc none` + ASan/LSan/UBSan.
- `make fmt`, `make vet` (every `.v` file including `*_test.v`), `make test`, `make lsan`, `make lint` (`vlint` with `--fail-on-warn --check-suppressions`).
- `make bridge-provenance`, `make drift-check`, `make drift-sweep`, `make drift-gate` — DRIFT 0.3 contract and bridge verification (8 contracts / 96 cases).
- `make package` — reproducible source archive and inner/outer `SHA256SUMS`.

## Community & Support

- [Contributing](https://github.com/radoxv/.github/blob/main/CONTRIBUTING.md) · [Code of Conduct](https://github.com/radoxv/.github/blob/main/CODE_OF_CONDUCT.md)
- [Support](https://github.com/radoxv/.github/blob/main/SUPPORT.md) · [Security reporting](.github/SECURITY.md) · [Changelog](CHANGELOG.md)
- Sponsor development on GitHub Sponsors: [rad-ox](https://github.com/sponsors/rad-ox)

## License

MIT License ([`LICENSE`](LICENSE)).
