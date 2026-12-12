# Mathematical Laws and Independent Reference Oracles — `radoxv/energy`

Every module pairs unit and negative tests with deterministic, fixed-seed
law/property tests (`*_laws_test.v`) backed by **independent reference oracles**
(never reusing internal SUT helper formulas).

| Module | Law / Property | Independent Oracle / Invariant | Limits & Precision |
| --- | --- | --- | --- |
| `energy` | Unit conversion round-trip (`J ↔ kWh ↔ Quantity`) | `kWh = J / 3_600_000.0`; `Quantity.convert` checked against direct rational division | IEEE-754 `f64` relative tolerance `<= 1e-12` |
| `energy` | Counter wrap-around modular conservation | Independent widened `u128`/split-64 modular arithmetic: `delta = (end - start) mod (max_raw + 1)` across 16..64-bit counter widths | Exact integer ticks; single wrap only (multi-wrap unobservable from two samples) |
| `energy` | Average power & energy conservation | `avg_power_w * (duration_ns * 1e-9) == energy_j` for positive `duration_ns` | `f64` relative tolerance `<= 1e-12`; `duration_ns == 0` rejected |
| `energy` | MeasureScope antichain non-overlap | Independent graph transitive closure (BFS/DFS ancestry matrix): sum accepted iff no pair `(u, v)` has `u` ancestor of `v`, and sum equals direct fold over leaf readings | Finite acyclic domain DAG |
| `energy` | Meter error atomicity | Snapshot pre-call `(has_prev, prev_raw, prev_mono_ns, cumulative_j)` equals post-error state on every rejected read | Exact equality |
| `energy.trials` | Functional-unit scaling invariance | Doubling both verified work and measured energy preserves `J / unit` identically (`2E / 2W == E / W`) | `f64` tolerance `<= 1e-12` |
| `energy.trials` | Idle subtraction monotonicity | For fixed gross energy and duration, increasing `idle_watts` monotonically decreases `net_joules` (clamped at `0.0` under clamped policy) | Exact inequality |
| `energy.trials` | Quality-equivalence gate soundness | Baseline comparison succeeds iff functional units are compatible, domains match (when required), and quality satisfies `QualityEquivalencePolicy` | Exact boolean equivalence |
| `energy.budget` | Estimation vs measurement ledger separation | `reserved_estimated_j` tracks only active reservations; `measured_j` changes solely on `settle()`; `release()` leaves `measured_j` strictly unchanged | Microjoule quantization tolerance `<= 1e-6 J` |
| `energy.budget` | Overshoot conservation | `reservation_overshoot == max(0, measured - reserved)` and `cumulative_overshoot == sum(reservation_overshoots)` | `f64` tolerance `<= 1e-9` |
| `energy.budget` | Hard-limit boundedness & error atomicity | Active reserved microjoules never exceed `hard_limit_uj`; every rejected `reserve()` leaves all snapshot fields bit-identical | Exact `u64` bound |
| `energy.carbon` | Operational emissions linearity | `operational(E1 + E2, I) == operational(E1, I) + operational(E2, I)` and `lower <= gco2e <= upper` with `upper - gco2e == gco2e - lower` | `f64` relative tolerance `<= 1e-12` |
| `energy.carbon` | Embodied allocation bounds & time-partition additivity | `0 <= M <= TE`; for time-dependent methods (`.time_share`, `.time_and_resource_share`), partitioning `active_duration` into disjoint intervals sums to full-interval embodied allocation | `f64` relative tolerance `<= 1e-12`; not applicable to `.resource_share` |
| `energy.carbon` | GSF SCI formula identity | Independent formula `((E_J / 3_600_000.0) * I + M) / R` matches `SciReport.sci_gco2e_per_unit` | `f64` relative tolerance `<= 1e-12`; `R > 0` required |
| `energy.power` | Capability & read-only enforcement | No write callback is ever invoked in `.read_only` mode or with wrong authority / revoked / insufficient / wrong-scope `CapabilityToken`; controller state unchanged on pre-write rejection | Exact call count (`0`) + state snapshot |
| `energy.power` | Restore inverse law | Given a valid restorable prior snapshot, `restore(apply(cap_new))` restores `cap_prev` identically and clears the restore slot (second restore fails with `err_no_restore_state`) | Exact equality when provider succeeds |
| `energy.schedule` | Inflexible non-deferral | For every job with `.inflexible_immediate`, `chosen_start_sec == earliest_start_sec` regardless of forecast carbon profile | Exact integer equality |
| `energy.schedule` | Brute-force slot optimality oracle | Independent exhaustive scan over all candidate feasible slots matches `Planner.choose` objective and deterministic earliest-tie-break | `f64` tolerance `<= 1e-12` |
| `energy.schedule` | Batch LP energy conservation | For every scheduled job `j`, `sum_t alloc[j][t] == job[j].energy_kwh` and per-slot `sum_j power[j][t] <= slot[t].available_capacity_kw` | LP feasibility tolerance `<= 1e-6` |
| `energy.grid` | Multi-interval power balance & SOC conservation | Independent forward simulation of `DispatchPlan` verifies `|import - export + gen + discharge - charge - load| <= 1e-6 kW` and `soc[t+1] == soc[t] + (eta_c * charge - discharge / eta_d) * dt_h` within `[min_soc, max_soc]` | LP feasibility tolerance `<= 1e-6` |
| `energy.grid` | Cost optimality vs no-storage baseline | With valid battery storage and price spread exceeding round-trip losses (`p_high * eta_c * eta_d > p_low`), LP total cost is strictly lower than zero-storage baseline | Strict inequality (`total_cost < baseline_cost`) |
| `energy.grid` | Simulation-only & separated authority invariant | `plan_dispatch` always sets `is_simulated_only == true`; `authorize_dispatch` invokes `actuate_fn` `0` times; `run_dispatch` requires a matching fresh `DispatchPermit` | Exact boolean & call-count invariants |
| `energy.embedded_power` | Transition graph & capability closure | `enter_sleep` succeeds iff transition `(current, target)` is declared, board supports `required_capability`, and `enabled_wake_mask` is a non-empty subset of `wake_sources_mask`; failed transitions never alter current mode | Exact state machine oracle |
| `energy.embedded_power` | Cost provenance separation | `estimate_sleep_energy` always yields `CostKind.estimated`; `wake_energy_cost` yields `.measured` iff `has_measured_energy`, else `.unavailable` | Exact enum equality |