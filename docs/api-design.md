# API Design Standard — `radoxv/energy`

This library conforms to **V Design Standard 0.2 (V6)**. Approved runtime
behaviour is governed solely by the DRIFT contracts under `.drift/contracts/`;
this document states the public API grammar and review checklist.

## 1. Core Rules

1. **Native first:** use V `[]T`, `?T`, `!T`, `IError`, `time.Duration`, and
   upstream ecosystem types (`base.clock`, `base.context as bctx`, `base.errors`,
   `base.resources`, `kernels.units`, `bench.FunctionalUnit`, `flow.telemetry.Sample`,
   `security.capabilities`, `embedded.board.Board`) before inventing local wrappers.
2. **Strict mechanism vs policy separation:** every `*Config` and policy enum
   has zero hidden defaults. Policy/mode/state enums declare `.unset` as
   discriminant `0`, and zero-value structs fail closed via `.validate() !` or
   constructors. Input structs never expose `pub: valid bool` or
   `pub: initialized bool` fields.
3. **Explicit units, signs, and clock domains:** joules (`J`), kilowatt-hours
   (`kWh`), watts (`W`), kilowatts (`kW`), microjoules (`uJ`), grams CO2e per
   kWh (`gCO2e/kWh`), degrees Celsius (`°C`), monotonic nanoseconds (`mono_ns`
   with `clock_domain_id`), and power-flow signs (`SignConvention`) are typed
   parts of the API contract.
4. **Absence is never zero:** unavailable meters, missing denominators, bad
   telemetry samples, unavailable thermal sensors, and absent/unknown batteries
   either return a categorized `base.errors` error or an explicit `.unknown` /
   `.unavailable` state—never `0`.
5. **Stable disjoint error codes (`170000..171999`):** every error is created
   with `errors.new_literal(err_*, .category, '...')` from the module's 100-code
   sub-range (`170000..170799`). Control flow inspects `errors.code_of(err)` or
   `errors.category_of(err)`, never message text.
6. **Error atomicity:** any rejected call leaves existing stateful objects
   (`Meter`, `EnergyBudget`, `PowerController`, `DevicePower`) completely
   unchanged.
7. **Canonical verb & parameter conventions:**
   - Constructors: `new_<type>(...) !Type`
   - Validation: `pub fn (c <Type>Config) validate() !`
   - Validity predicates: `is_valid() bool`, `is_fresh(...)`
   - Destination-provided writes (`*_into`): `(inputs..., mut dst, policy/limits...)` with canonical parameter name `dst`.
   - Context propagation: `ctx &bctx.Context` (non-blocking checks) as the first parameter after the receiver; pure computations do not take a context.
   - Zero-boxing provider callbacks: `(fn_ptr, user_data voidptr)` with `user_data` as the last parameter in user callbacks (no V interfaces in `-gc none` hot paths).
   - Cleanup: idempotent `destroy()` on every owning type.
8. **Docstrings on all public symbols:** every `pub const`, `pub enum`,
   `pub struct`, `pub type`, and `pub fn` carries a concise English docstring
   documenting preconditions, units, ownership, and error state.

## 2. API Review Checklist

- [ ] Every public verb matches the Design Standard 0.2 dictionary or an established energy-domain term.
- [ ] Upstream ecosystem types are reused where canonical; no duplicate types or `vlib`/`VMODULES` shadowing.
- [ ] Every policy/mode/state enum starts with `.unset` and fails closed on zero values.
- [ ] Every `*Config` struct implements `pub fn (c *Config) validate() !`; no input struct exposes `pub: valid` or `pub: initialized` booleans.
- [ ] Units, sign conventions, clock domains, and epistemic boundaries (measured vs estimated vs simulated vs unavailable) are explicit.
- [ ] Rejected operations preserve error atomicity (zero partial mutation).
- [ ] Ownership, lifetime, and idempotent `destroy()` are documented and verified under `-gc none` + ASan/LSan/UBSan.
- [ ] All runtime imports comply with `python3 tools/check_imports.py` (strictly acyclic Phase-07 DAG).
- [ ] Positive, negative, boundary, law/oracle, and DRIFT contract cases cover every promised invariant.
