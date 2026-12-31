// Specialized bipartite min-cost flow solver for divisible (.interruptible_slots)
// workloads over breakpoint-aligned forecast sub-intervals, supporting both linear
// slot tariffs and convex piecewise-linear marginal tariff tranches. Because all
// internal arcs carry zero cost and non-negative unit costs reside strictly on
// sub-interval->sink arcs, cost-tiered incremental max-flow (ascending cost tiers,
// direct 3-hop pushes, and CSR-backed Dinic blocking flows) executes an exact
// successive-shortest-augmenting-path sequence, paired with an exact single-pass
// O(V + E) BFS reduced-cost dual potential certificate.
module schedule

import base.clock
import base.context as bctx
import base.errors
import math

// Explicit upper bounds for the specialized bipartite min-cost flow batch solver.
pub const max_flow_jobs = 512
pub const max_flow_subintervals = 4096
pub const max_flow_edges = 131_072
pub const max_tariff_tranches_per_slot = 16

// FlowOptimalityCheck selects post-solve optimality verification for plan_batch_flow.
// Zero value .unset fails closed.
pub enum FlowOptimalityCheck {
	unset
	primal_only
	primal_and_dual
}

// TariffTranche defines one marginal capacity block of a convex piecewise-linear
// tariff for a forecast slot. Tranches sharing a slot_index must be supplied in
// non-decreasing price_per_kwh order (never auto-sorted) with exact sum(capacity_kw)
// <= slot.available_capacity_kw; when tranches are provided for a slot, their sum
// defines that slot's effective dispatchable power capacity.
pub struct TariffTranche {
pub:
	slot_index    int
	capacity_kw   f64
	price_per_kwh f64
}

// validate verifies TariffTranche index non-negativity, positive finite capacity_kw,
// and non-negative finite price_per_kwh fail-closed.
pub fn (t TariffTranche) validate() ! {
	if t.slot_index < 0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'tariff tranche slot_index must be >= 0')
	}
	if !math.is_finite(t.capacity_kw) || t.capacity_kw <= 0.0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'tariff tranche capacity_kw must be finite and > 0')
	}
	if !math.is_finite(t.price_per_kwh) || t.price_per_kwh < 0.0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'tariff tranche price_per_kwh must be finite and >= 0')
	}
}

// BatchFlowConfig configures explicit graph bounds, augmentation ceiling (counting
// both direct 3-hop pushes and Dinic blocking-flow BFS phases), energy conservation
// tolerance (bounded per job by min(conservation_tol_kwh, 1e-9 * job.energy_kwh)),
// and optimality verification for plan_batch_flow.
pub struct BatchFlowConfig {
pub:
	max_jobs             int
	max_subintervals     int
	max_edges            int
	max_augmentations    int
	conservation_tol_kwh f64
	optimality_check     FlowOptimalityCheck
}

// validate checks every BatchFlowConfig bound, tolerance, and optimality policy fail-closed.
pub fn (c BatchFlowConfig) validate() ! {
	if c.max_jobs <= 0 || c.max_jobs > max_flow_jobs {
		return errors.new_literal(err_invalid_config, .invalid_input, 'max_jobs must be 1..max_flow_jobs')
	}
	if c.max_subintervals <= 0 || c.max_subintervals > max_flow_subintervals {
		return errors.new_literal(err_invalid_config, .invalid_input, 'max_subintervals must be 1..max_flow_subintervals')
	}
	if c.max_edges <= 0 || c.max_edges > max_flow_edges {
		return errors.new_literal(err_invalid_config, .invalid_input, 'max_edges must be 1..max_flow_edges')
	}
	if c.max_augmentations <= 0 || c.max_augmentations > 1_000_000 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'max_augmentations must be 1..1000000')
	}
	if !math.is_finite(c.conservation_tol_kwh) || c.conservation_tol_kwh <= 0.0
		|| c.conservation_tol_kwh > 1e-3 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'conservation_tol_kwh must be finite in (0, 1e-3]')
	}
	if c.optimality_check == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'optimality_check must be set')
	}
}

struct FlowCsrEdge {
	to       int
	rev      int
	sink_idx int = -1
mut:
	res f64
}

struct FlowSinkSpec {
	sub_node    int
	slot_index  int
	tranche_idx int
	cap         f64
	cost        f64
}

fn sift_down_u64(mut a []u64, start int, limit int) {
	mut root := start
	for {
		left := root * 2 + 1
		if left >= limit {
			break
		}
		mut sw := root
		if a[sw] < a[left] {
			sw = left
		}
		right := left + 1
		if right < limit && a[sw] < a[right] {
			sw = right
		}
		if sw == root {
			break
		}
		tmp := a[root]
		a[root] = a[sw]
		a[sw] = tmp
		root = sw
	}
}

fn sort_u64_asc(mut a []u64) {
	n := a.len
	if n <= 1 {
		return
	}
	mut start := (n - 2) / 2
	for {
		sift_down_u64(mut a, start, n)
		if start == 0 {
			break
		}
		start--
	}
	mut end := n - 1
	for end > 0 {
		tmp := a[end]
		a[end] = a[0]
		a[0] = tmp
		sift_down_u64(mut a, 0, end)
		end--
	}
}

fn sink_spec_less(a FlowSinkSpec, b FlowSinkSpec) bool {
	if a.cost != b.cost {
		return a.cost < b.cost
	}
	if a.sub_node != b.sub_node {
		return a.sub_node < b.sub_node
	}
	return a.tranche_idx < b.tranche_idx
}

fn sift_down_sink_spec(mut a []FlowSinkSpec, start int, limit int) {
	mut root := start
	for {
		left := root * 2 + 1
		if left >= limit {
			break
		}
		mut sw := root
		if sink_spec_less(a[sw], a[left]) {
			sw = left
		}
		right := left + 1
		if right < limit && sink_spec_less(a[sw], a[right]) {
			sw = right
		}
		if sw == root {
			break
		}
		tmp := a[root]
		a[root] = a[sw]
		a[sw] = tmp
		root = sw
	}
}

fn sort_sink_specs_asc(mut a []FlowSinkSpec) {
	n := a.len
	if n <= 1 {
		return
	}
	mut start := (n - 2) / 2
	for {
		sift_down_sink_spec(mut a, start, n)
		if start == 0 {
			break
		}
		start--
	}
	mut end := n - 1
	for end > 0 {
		tmp := a[end]
		a[end] = a[0]
		a[0] = tmp
		sift_down_sink_spec(mut a, 0, end)
		end--
	}
}

// NeumaierSum maintains a 3-word error-free floating-point expansion (159-bit
// significand via Knuth TwoSum) plus a rigorous upper bound `err_bound` on any
// residual beyond the third word so capacity/conservation checks fail closed at
// arbitrary IEEE-754 dynamic ranges.
struct NeumaierSum {
mut:
	sum       f64
	comp      f64
	comp2     f64
	err_bound f64
}

fn two_sum(a f64, b f64) (f64, f64) {
	s := a + b
	if !math.is_finite(s) {
		return s, 0.0
	}
	v := s - a
	e := (a - (s - v)) + (b - v)
	return s, e
}

fn (mut ns NeumaierSum) add(x f64) {
	s1, e1 := two_sum(ns.sum, x)
	s2, e2 := two_sum(ns.comp, e1)
	s3, e3 := two_sum(ns.comp2, e2)
	ns.sum = s1
	ns.comp = s2
	ns.comp2 = s3
	if e3 != 0.0 {
		ns.err_bound += math.abs(e3)
	}
}

fn (ns NeumaierSum) diff_from(target f64) f64 {
	d1, e1 := two_sum(ns.sum, -target)
	d2, e2 := two_sum(d1, ns.comp)
	return d2 + (ns.comp2 + e1 + e2)
}

fn (a NeumaierSum) diff_from_sum(b NeumaierSum) f64 {
	d1, e1 := two_sum(a.sum, -b.sum)
	d2, e2 := two_sum(d1, a.comp - b.comp)
	return d2 + ((a.comp2 - b.comp2) + e1 + e2)
}

fn (ns NeumaierSum) max_abs_error() f64 {
	return ns.err_bound * 1.0001
}

fn (ns NeumaierSum) value() f64 {
	return ns.sum + (ns.comp + ns.comp2)
}

fn f64_mantissa_exp(x f64) (u64, int) {
	bits := math.f64_bits(x)
	raw_exp := int((bits >> u64(52)) & u64(0x7ff))
	frac := bits & u64(0x000f_ffff_ffff_ffff)
	if raw_exp == 0 {
		return frac, -1074
	}
	return (u64(1) << u64(52)) | frac, raw_exp - 1075
}

fn mul_u64_128(a u64, b u64) (u64, u64) {
	mask32 := u64(0xffffffff)
	a0 := a & mask32
	a1 := a >> u64(32)
	b0 := b & mask32
	b1 := b >> u64(32)
	p00 := a0 * b0
	p01 := a0 * b1
	p10 := a1 * b0
	p11 := a1 * b1
	mid := (p00 >> u64(32)) + (p01 & mask32) + (p10 & mask32)
	lo := (p00 & mask32) | (mid << u64(32))
	hi := p11 + (p01 >> u64(32)) + (p10 >> u64(32)) + (mid >> u64(32))
	return hi, lo
}

fn msb_u64(x u64) int {
	mut v := x
	mut r := 0
	if v >= (u64(1) << u64(32)) {
		v >>= u64(32)
		r += 32
	}
	if v >= (u64(1) << u64(16)) {
		v >>= u64(16)
		r += 16
	}
	if v >= (u64(1) << u64(8)) {
		v >>= u64(8)
		r += 8
	}
	if v >= (u64(1) << u64(4)) {
		v >>= u64(4)
		r += 4
	}
	if v >= (u64(1) << u64(2)) {
		v >>= u64(2)
		r += 2
	}
	if v >= (u64(1) << u64(1)) {
		r += 1
	}
	return r
}

fn msb_128(hi u64, lo u64) int {
	if hi != 0 {
		return 64 + msb_u64(hi)
	}
	return msb_u64(lo)
}

fn shl_128(hi u64, lo u64, shift int) (u64, u64) {
	if shift <= 0 {
		return hi, lo
	}
	if shift >= 128 {
		return u64(0), u64(0)
	}
	if shift >= 64 {
		return lo << u64(shift - 64), u64(0)
	}
	s := u64(shift)
	return (hi << s) | (lo >> (u64(64) - s)), lo << s
}

fn shr_128(hi u64, lo u64, shift int) (u64, u64) {
	if shift <= 0 {
		return hi, lo
	}
	if shift >= 128 {
		return u64(0), u64(0)
	}
	if shift >= 64 {
		return u64(0), hi >> u64(shift - 64)
	}
	s := u64(shift)
	return hi >> s, (lo >> s) | (hi << (u64(64) - s))
}

// cmp_cap_exact returns the exact mathematical sign of (cap_kw * dt_sec) / 3600 - cap_kwh
// (+1 if C_exact > cap_kwh, 0 if equal, -1 if C_exact < cap_kwh) using exact 128-bit integer
// arithmetic across all positive finite f64 inputs (including subnormals) and all u64 dt_sec.
fn cmp_cap_exact(cap_kw f64, dt_sec u64, cap_kwh f64) int {
	if cap_kw <= 0.0 || dt_sec == 0 {
		return if cap_kwh > 0.0 { -1 } else { 0 }
	}
	if cap_kwh <= 0.0 {
		return 1
	}
	m_a, e_a := f64_mantissa_exp(cap_kw)
	m_c, e_c := f64_mantissa_exp(cap_kwh)
	p1_hi, p1_lo := mul_u64_128(m_a, dt_sec)
	p2_lo := m_c * u64(225)
	msb1 := msb_128(p1_hi, p1_lo)
	msb2 := msb_u64(p2_lo)
	log1 := e_a + msb1
	log2 := e_c + 4 + msb2
	if log1 != log2 {
		return if log1 > log2 { 1 } else { -1 }
	}
	a_hi, a_lo := shl_128(p1_hi, p1_lo, 127 - msb1)
	b_hi, b_lo := shl_128(u64(0), p2_lo, 127 - msb2)
	if a_hi != b_hi {
		return if a_hi > b_hi { 1 } else { -1 }
	}
	if a_lo != b_lo {
		return if a_lo > b_lo { 1 } else { -1 }
	}
	return 0
}

// sub_cap_signed_slack returns (signed_slack, exact) where signed_slack = C_exact - cap_kwh
// = (cap_kw * dt_sec - cap_kwh * 3600) / 3600 using exact 128-bit integer arithmetic across
// the full finite f64 range (including subnormals) and all u64 dt_sec (including > 2^53).
// When the true non-zero residual underflows below 2^-1074 or overflows max_f64, exact is false
// and signed_slack preserves the exact sign at +-min_subnormal or +-max_f64.
fn sub_cap_signed_slack(cap_kw f64, dt_sec u64, cap_kwh f64) (f64, bool) {
	if cap_kw <= 0.0 || dt_sec == 0 || !math.is_finite(cap_kwh) {
		return 0.0, true
	}
	if cap_kwh <= 0.0 {
		tiny := math.nextafter(0.0, 1.0)
		if cmp_cap_exact(cap_kw, dt_sec, tiny) < 0 {
			return tiny, false
		}
		if cmp_cap_exact(cap_kw, dt_sec, math.max_f64) > 0 {
			return math.max_f64, false
		}
		return sub_cap_kwh_floor(cap_kw, dt_sec), true
	}
	m_a, e_a := f64_mantissa_exp(cap_kw)
	m_c, e_c := f64_mantissa_exp(cap_kwh)
	p1_hi, p1_lo := mul_u64_128(m_a, dt_sec)
	p2_lo := m_c * u64(225)
	msb1 := msb_128(p1_hi, p1_lo)
	msb2 := msb_u64(p2_lo)
	log1 := e_a + msb1
	log2 := e_c + 4 + msb2
	a_hi, a_lo := shl_128(p1_hi, p1_lo, 127 - msb1)
	b_hi, b_lo := shl_128(u64(0), p2_lo, 127 - msb2)
	mut cmp := 0
	if log1 != log2 {
		cmp = if log1 > log2 { 1 } else { -1 }
	} else if a_hi != b_hi {
		cmp = if a_hi > b_hi { 1 } else { -1 }
	} else if a_lo != b_lo {
		cmp = if a_lo > b_lo { 1 } else { -1 }
	}
	if cmp == 0 {
		return 0.0, true
	}
	big_log := if cmp > 0 { log1 } else { log2 }
	sml_log := if cmp > 0 { log2 } else { log1 }
	big_hi := if cmp > 0 { a_hi } else { b_hi }
	big_lo := if cmp > 0 { a_lo } else { b_lo }
	sml_hi := if cmp > 0 { b_hi } else { a_hi }
	sml_lo := if cmp > 0 { b_lo } else { a_lo }
	shift := big_log - sml_log
	s_hi, s_lo := shr_128(sml_hi, sml_lo, shift)
	borrow := if big_lo < s_lo { u64(1) } else { u64(0) }
	d_lo := big_lo - s_lo
	d_hi := big_hi - s_hi - borrow
	d_msb := msb_128(d_hi, d_lo)
	n_hi, _ := shl_128(d_hi, d_lo, 127 - d_msb)
	diff_log := big_log - 127 + d_msb
	// Detect |C_exact - cap_kwh| < 2^-1074 before rounding so residuals in (0.5*m, m)
	// such as 5m * 1200s floored to m (residual 2m/3) report exact=false rather than (m, true).
	if diff_log < -1063 || (diff_log == -1063 && n_hi < (u64(225) << u64(56))) {
		tiny := math.nextafter(0.0, 1.0)
		return if cmp < 0 { -tiny } else { tiny }, false
	}
	res := math.ldexp(f64(n_hi) / 225.0, big_log + d_msb - 194)
	if !math.is_finite(res) {
		return if cmp < 0 { -math.max_f64 } else { math.max_f64 }, false
	}
	if res == 0.0 {
		tiny := math.nextafter(0.0, 1.0)
		return if cmp < 0 { -tiny } else { tiny }, false
	}
	return if cmp < 0 { -res } else { res }, true
}

// sub_cap_kwh_floor computes the exact largest representable f64 <= (cap_kw * dt_sec) / 3600
// (or +Inf if true capacity strictly exceeds max_f64) by refining in both directions against
// the exact 128-bit integer comparator cmp_cap_exact. Guarantees every sub-interval, tranche,
// and per-job variable capacity satisfies cand <= C_exact < nextafter(cand, +Inf).
fn sub_cap_kwh_floor(cap_kw f64, dt_sec u64) f64 {
	if !math.is_finite(cap_kw) || cap_kw <= 0.0 || dt_sec == 0 {
		return cap_kw * (f64(dt_sec) / 3600.0)
	}
	if cmp_cap_exact(cap_kw, dt_sec, math.max_f64) > 0 {
		return math.inf(1)
	}
	mut cand := cap_kw * (f64(dt_sec) / 3600.0)
	if !math.is_finite(cand) {
		cand = math.max_f64
	} else if cand <= 0.0 {
		min_sub := math.nextafter(0.0, 1.0)
		if cmp_cap_exact(cap_kw, dt_sec, min_sub) < 0 {
			return 0.0
		}
		cand = min_sub
	}
	for _ in 0 .. 16 {
		if cand <= 0.0 || cmp_cap_exact(cap_kw, dt_sec, cand) >= 0 {
			break
		}
		cand = math.nextafter(cand, 0.0)
	}
	for _ in 0 .. 16 {
		if cand >= math.max_f64 {
			break
		}
		nxt := math.nextafter(cand, math.max_f64)
		if cmp_cap_exact(cap_kw, dt_sec, nxt) >= 0 {
			cand = nxt
		} else {
			break
		}
	}
	if cand > 0.0 && cmp_cap_exact(cap_kw, dt_sec, cand) < 0 {
		return math.nan()
	}
	return cand
}

fn sub_cap_error_bound(cap_kw f64, dt_sec u64, cap_kwh f64) f64 {
	slack, exact := sub_cap_signed_slack(cap_kw, dt_sec, cap_kwh)
	if slack <= 0.0 {
		return 0.0
	}
	if !exact || slack >= math.max_f64 {
		return slack
	}
	// f64(n_hi) / 225.0 can round down by up to 1.5 ULPs (u64->f64, /225, and n_lo truncation);
	// stepping up 2 ULPs guarantees a strictly conservative upper bound >= C_exact - cap_kwh.
	u1 := math.nextafter(slack, math.max_f64)
	return if u1 < math.max_f64 { math.nextafter(u1, math.max_f64) } else { u1 }
}

// neumaier_conservative_rem derives a strictly conservative f64 remainder <= (cap - used)
// directly from the original capacity minus the 159-bit cumulative usage expansion,
// avoiding compounding downward rounding across sequential pushes.
fn neumaier_conservative_rem(cap f64, used NeumaierSum) f64 {
	s1, e1 := two_sum(cap, -used.sum)
	s2, e2 := two_sum(s1, -used.comp)
	t1, te1 := two_sum(e1, e2)
	tail, te2 := two_sum(t1, -used.comp2)
	rem, r_err := two_sum(s2, tail)
	if rem <= 0.0 {
		return 0.0
	}
	err_sum := r_err + te1 + te2
	if err_sum < used.max_abs_error() {
		floored := math.nextafter(rem, 0.0)
		return if floored > 0.0 { floored } else { 0.0 }
	}
	return rem
}

// apply_flow_push updates a forward/reverse residual edge pair and fails closed if
// IEEE-754 rounding drops a material push (> push_loss_tol) without advancing residuals.
// For sink arcs (edges[ei].sink_idx >= 0), cumulative flow is maintained in a 159-bit
// NeumaierSum and the forward remainder is derived conservatively from original capacity.
fn apply_flow_push(mut edges []FlowCsrEdge, ei int, ri int, sink_specs []FlowSinkSpec, mut sink_used []NeumaierSum, push f64, push_loss_tol f64) ! {
	ti := edges[ei].sink_idx
	if ti >= 0 {
		sink_used[ti].add(push)
		new_fwd := neumaier_conservative_rem(sink_specs[ti].cap, sink_used[ti])
		new_rev := sink_used[ti].value()
		if new_fwd < 0.0 || !math.is_finite(new_fwd) || !math.is_finite(new_rev) {
			return errors.new_literal(err_solver_failed, .internal, 'batch flow invalid sink residual update')
		}
		if sink_used[ti].max_abs_error() > push_loss_tol {
			return errors.new_literal(err_solver_failed, .internal, 'batch flow sink precision exhausted during residual update')
		}
		edges[ei].res = new_fwd
		edges[ri].res = new_rev
		return
	}
	old_fwd := edges[ei].res
	old_rev := edges[ri].res
	new_fwd := old_fwd - push
	new_rev := old_rev + push
	if new_fwd < 0.0 || !math.is_finite(new_fwd) || !math.is_finite(new_rev) {
		return errors.new_literal(err_solver_failed, .internal, 'batch flow invalid residual update')
	}
	if (new_fwd == old_fwd || new_rev == old_rev) && push > push_loss_tol {
		return errors.new_literal(err_solver_failed, .internal, 'batch flow numerical precision exhausted during residual update')
	}
	edges[ei].res = new_fwd
	edges[ri].res = new_rev
}

fn flow_dinic_dfs(mut edges []FlowCsrEdge, edge_end []int, u int, snk int, pushed f64, level []int, mut cur []int, sink_specs []FlowSinkSpec, mut sink_used []NeumaierSum, push_loss_tol f64) !f64 {
	if u == snk || pushed <= 0.0 {
		return pushed
	}
	mut committed := NeumaierSum{}
	lim := edge_end[u]
	for cur[u] < lim {
		rem_avail := -committed.diff_from(pushed)
		if rem_avail <= 0.0 {
			return pushed
		}
		ei := cur[u]
		e := edges[ei]
		if e.res > 0.0 && level[e.to] == level[u] + 1 {
			avail := if rem_avail < e.res { rem_avail } else { e.res }
			if avail > 0.0 {
				tr := flow_dinic_dfs(mut edges, edge_end, e.to, snk, avail, level, mut cur,
					sink_specs, mut sink_used, push_loss_tol)!
				if tr > 0.0 {
					apply_flow_push(mut edges, ei, e.rev, sink_specs, mut sink_used, tr,
						push_loss_tol)!
					committed.add(tr)
					if -committed.diff_from(pushed) <= 0.0 {
						return pushed
					}
				}
			}
		}
		cur[u]++
	}
	cs := committed.value()
	out := if cs <= pushed { cs } else { pushed }
	if math.abs(committed.diff_from(out)) > push_loss_tol {
		return errors.new_literal(err_solver_failed, .internal, 'batch flow dfs committed child flow lost progress')
	}
	return out
}

fn remaining_job_demand(edges []FlowCsrEdge, src_off int, n_jobs int) f64 {
	mut rem := NeumaierSum{}
	for j := 0; j < n_jobs; j++ {
		rem.add(edges[src_off + j].res)
	}
	return rem.value()
}

fn make_slot_allocation(job FlexibleJob, slot ForecastSlot, slot_index int, eff_deadline i64, energy_kwh f64) !SlotAllocation {
	ov_start := if slot.start_sec > job.earliest_start_sec {
		slot.start_sec
	} else {
		job.earliest_start_sec
	}
	ov_end := if slot.end_sec < eff_deadline { slot.end_sec } else { eff_deadline }
	if ov_end <= ov_start {
		return errors.new_literal(err_solver_failed, .internal, 'invalid zero-duration allocation overlap')
	}
	ov_h := f64(u64(ov_end) - u64(ov_start)) / 3600.0
	if !math.is_finite(ov_h) || ov_h <= 0.0 {
		return errors.new_literal(err_solver_failed, .internal, 'invalid non-finite allocation overlap duration')
	}
	power_kw := energy_kwh / ov_h
	if !math.is_finite(power_kw) || power_kw < 0.0 || power_kw > job.power_kw * (1.0 + 1e-9) {
		return errors.new_literal(err_solver_failed, .internal, 'non-finite or out-of-bounds allocation power_kw')
	}
	return SlotAllocation{
		job_id:     job.job_id
		slot_index: slot_index
		energy_kwh: energy_kwh
		power_kw:   power_kw
	}
}

// plan_batch_flow solves a multi-job divisible energy allocation problem using a
// specialized bipartite min-cost flow network (jobs -> breakpoint sub-intervals -> sink)
// over linear slot tariffs. Preserves plan_batch_lp semantics while scaling beyond the
// dense LP tableau bounds (max_lp_variables / max_lp_constraints).
pub fn plan_batch_flow(ctx &bctx.Context, planner Planner, jobs []FlexibleJob, forecast &Forecast, as_of clock.Timestamp, cfg BatchFlowConfig) !BatchSchedule {
	return plan_batch_flow_internal(ctx, planner, jobs, forecast, as_of, []TariffTranche{}, cfg)
}

// plan_batch_flow_piecewise solves a multi-job divisible energy allocation problem
// using the bipartite min-cost flow solver with explicit convex piecewise-linear
// marginal TariffTranches for one or more forecast slots. Slots without tranches
// fall back to their linear ForecastSlot price_per_kwh.
pub fn plan_batch_flow_piecewise(ctx &bctx.Context, planner Planner, jobs []FlexibleJob, forecast &Forecast, as_of clock.Timestamp, tranches []TariffTranche, cfg BatchFlowConfig) !BatchSchedule {
	if tranches.len == 0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'tranches must not be empty for plan_batch_flow_piecewise')
	}
	return plan_batch_flow_internal(ctx, planner, jobs, forecast, as_of, tranches, cfg)
}

fn plan_batch_flow_internal(ctx &bctx.Context, planner Planner, jobs []FlexibleJob, forecast &Forecast, as_of clock.Timestamp, tranches []TariffTranche, cfg BatchFlowConfig) !BatchSchedule {
	if !planner.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized planner')
	}
	cfg.validate()!
	check_schedule_ctx(ctx)!
	if forecast == unsafe { nil } || !forecast.is_valid() {
		return errors.new_literal(err_invalid_input, .invalid_input, 'invalid forecast')
	}
	if jobs.len == 0 {
		return errors.new_literal(err_invalid_input, .invalid_input, 'jobs must not be empty')
	}
	if jobs.len > cfg.max_jobs {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'jobs count exceeds cfg.max_jobs')
	}
	if forecast.slot_count() > planner.policy.max_slots {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'forecast slot_count exceeds max_slots')
	}
	fresh := forecast.is_fresh(as_of)!
	if !fresh {
		return errors.new_literal(err_stale_forecast, .unavailable, 'forecast is stale for batch flow')
	}

	n_jobs := jobs.len
	n_slots := forecast.slots.len

	mut job_ids := []u64{cap: n_jobs}
	unsafe { job_ids.flags.set(.noslices) }
	defer {
		unsafe { job_ids.free() }
	}
	for i := 0; i < n_jobs; i++ {
		jobs[i].validate()!
		if jobs[i].flexibility != .interruptible_slots {
			return errors.new_literal(err_invalid_input, .invalid_input, 'plan_batch_flow requires .interruptible_slots jobs')
		}
		job_ids << jobs[i].job_id
	}
	sort_u64_asc(mut job_ids)
	for i := 1; i < n_jobs; i++ {
		if job_ids[i] == job_ids[i - 1] {
			return errors.new_literal(err_invalid_input, .invalid_input, 'duplicate job_id in batch')
		}
	}

	// Validate convex piecewise-linear tariff tranches per slot when supplied.
	mut slot_tranche_cnt := []int{len: n_slots, init: 0}
	unsafe { slot_tranche_cnt.flags.set(.noslices) }
	defer {
		unsafe { slot_tranche_cnt.free() }
	}
	mut slot_tranche_cap := []f64{len: n_slots, init: 0.0}
	unsafe { slot_tranche_cap.flags.set(.noslices) }
	defer {
		unsafe { slot_tranche_cap.free() }
	}
	mut slot_tranche_sum := []NeumaierSum{len: n_slots, init: NeumaierSum{}}
	unsafe { slot_tranche_sum.flags.set(.noslices) }
	defer {
		unsafe { slot_tranche_sum.free() }
	}
	mut slot_last_price := []f64{len: n_slots, init: -1.0}
	unsafe { slot_last_price.flags.set(.noslices) }
	defer {
		unsafe { slot_last_price.free() }
	}
	validate_flow_tariffs(forecast, tranches, mut slot_tranche_cnt, mut slot_tranche_cap,
		mut slot_tranche_sum, mut slot_last_price)!

	// Build CSR index over tranches per slot for O(1) lookup per sub-interval.
	mut tr_off := []int{len: n_slots + 1, init: 0}
	unsafe { tr_off.flags.set(.noslices) }
	defer {
		unsafe { tr_off.free() }
	}
	for s := 0; s < n_slots; s++ {
		tr_off[s + 1] = tr_off[s] + slot_tranche_cnt[s]
	}
	mut tr_cursor := []int{len: n_slots, init: 0}
	unsafe { tr_cursor.flags.set(.noslices) }
	defer {
		unsafe { tr_cursor.free() }
	}
	for s := 0; s < n_slots; s++ {
		tr_cursor[s] = tr_off[s]
	}
	mut tr_sorted := []TariffTranche{len: tranches.len, init: TariffTranche{}}
	unsafe { tr_sorted.flags.set(.noslices) }
	defer {
		unsafe { tr_sorted.free() }
	}
	for t in tranches {
		pos := tr_cursor[t.slot_index]
		tr_sorted[pos] = t
		tr_cursor[t.slot_index] = pos + 1
	}

	tariffs := FlowTariffs{
		slot_tranche_cnt: slot_tranche_cnt
		slot_tranche_cap: slot_tranche_cap
		tr_off:           tr_off
		tr_sorted:        tr_sorted
	}
	return plan_batch_flow_intervals(ctx, planner, jobs, forecast, tariffs, cfg)
}

fn solve_batch_flow_csr(ctx &bctx.Context, planner Planner, jobs []FlexibleJob, eff_deadlines []i64, forecast &Forecast, input FlowCsrInput, tariffs FlowTariffs, cfg BatchFlowConfig) !BatchSchedule {
	n_jobs := jobs.len
	layout := FlowCsrLayout{
		n_jobs:  n_jobs
		n_nodes: 2 + n_jobs + input.n_active
		src:     0
		snk:     1 + n_jobs + input.n_active
	}
	n_nodes := layout.n_nodes
	mut deg := []int{len: n_nodes, init: 0}
	unsafe { deg.flags.set(.noslices) }
	defer {
		unsafe { deg.free() }
	}
	count_flow_csr_degrees(jobs, eff_deadlines, forecast, input, tariffs, layout, mut deg)
	mut off := []int{len: n_nodes + 1, init: 0}
	unsafe { off.flags.set(.noslices) }
	defer {
		unsafe { off.free() }
	}
	for v := 0; v < n_nodes; v++ {
		off[v + 1] = off[v] + deg[v]
	}
	total_half := off[n_nodes]

	mut edges := []FlowCsrEdge{len: total_half, init: FlowCsrEdge{}}
	unsafe { edges.flags.set(.noslices) }
	defer {
		unsafe { edges.free() }
	}
	mut edge_end := []int{len: n_nodes, init: 0}
	unsafe { edge_end.flags.set(.noslices) }
	defer {
		unsafe { edge_end.free() }
	}
	for v := 0; v < n_nodes; v++ {
		edge_end[v] = off[v]
	}

	add_flow_source_arcs(jobs, layout.src, mut edges, mut edge_end)
	mut js_edges := []int{cap: input.n_js}
	unsafe { js_edges.flags.set(.noslices) }
	defer {
		unsafe { js_edges.free() }
	}
	mut js_job := []int{cap: input.n_js}
	unsafe { js_job.flags.set(.noslices) }
	defer {
		unsafe { js_job.free() }
	}
	mut js_slot := []int{cap: input.n_js}
	unsafe { js_slot.flags.set(.noslices) }
	defer {
		unsafe { js_slot.free() }
	}
	mut js_cap := []f64{cap: input.n_js}
	unsafe { js_cap.flags.set(.noslices) }
	defer {
		unsafe { js_cap.free() }
	}
	add_flow_job_arcs(jobs, eff_deadlines, forecast, input, tariffs, mut edges, mut edge_end,
		mut js_edges, mut js_job, mut js_slot, mut js_cap)!
	// Snapshot the end of job<->sub edges on every sub node before adding any sink arcs.
	mut sub_js_end := []int{len: input.n_active, init: 0}
	unsafe { sub_js_end.flags.set(.noslices) }
	defer {
		unsafe { sub_js_end.free() }
	}
	for aid := 0; aid < input.n_active; aid++ {
		sub_js_end[aid] = edge_end[1 + n_jobs + aid]
	}
	job_arcs := FlowJobArcs{
		js_edges: js_edges
		js_job:   js_job
		js_slot:  js_slot
		js_cap:   js_cap
		n_js:     input.n_js
	}
	return solve_flow_sink_network(ctx, planner, jobs, eff_deadlines, forecast, input, tariffs,
		cfg, layout, job_arcs, off, sub_js_end, mut edges, mut edge_end)
}

fn verify_flow_dual_optimality(edges []FlowCsrEdge, off []int, edge_end []int, sink_specs []FlowSinkSpec, sink_fwd_ei []int, s_idx int, n_nodes int, snk int, mut queue []int) ! {
	mut visited := []bool{len: n_nodes, init: false}
	unsafe { visited.flags.set(.noslices) }
	defer {
		unsafe { visited.free() }
	}
	mut pi := []f64{len: n_nodes, init: 0.0}
	unsafe { pi.flags.set(.noslices) }
	defer {
		unsafe { pi.free() }
	}

	visited[snk] = true
	pi[snk] = 0.0
	for ti := s_idx - 1; ti >= 0; ti-- {
		ei := sink_fwd_ei[ti]
		if ei < 0 {
			continue
		}
		if edges[edges[ei].rev].res <= 0.0 {
			continue
		}
		start_node := sink_specs[ti].sub_node
		if visited[start_node] {
			continue
		}
		pot := -sink_specs[ti].cost
		visited[start_node] = true
		pi[start_node] = pot
		queue[0] = start_node
		mut qh := 0
		mut qt := 1
		for qh < qt {
			u := queue[qh]
			qh++
			lim := edge_end[u]
			for k := off[u]; k < lim; k++ {
				e := edges[k]
				if e.to != snk && e.res > 0.0 && !visited[e.to] {
					visited[e.to] = true
					pi[e.to] = pot
					queue[qt] = e.to
					qt++
				}
			}
		}
	}

	// Because pi[u] is copied directly as -cost with zero arithmetic accumulation,
	// reduced-cost optimality checks are exact (zero tolerance, scale-invariant).
	for u := 0; u < snk; u++ {
		lim := edge_end[u]
		pu := pi[u]
		for ei := off[u]; ei < lim; ei++ {
			e := edges[ei]
			if e.to != snk && e.res > 0.0 && pu < pi[e.to] {
				return errors.new_literal(err_solver_failed, .internal, 'batch flow dual optimality violated on zero-cost arc')
			}
		}
	}
	for ti := 0; ti < sink_specs.len; ti++ {
		sp := sink_specs[ti]
		ei := sink_fwd_ei[ti]
		if ei >= 0 {
			if edges[ei].res > 0.0 && sp.cost < -pi[sp.sub_node] {
				return errors.new_literal(err_solver_failed, .internal, 'batch flow dual optimality violated on forward sink arc')
			}
			if edges[edges[ei].rev].res > 0.0 && -pi[sp.sub_node] < sp.cost {
				return errors.new_literal(err_solver_failed, .internal, 'batch flow dual optimality violated on reverse sink arc')
			}
		} else if sp.cap > 0.0 && sp.cost < -pi[sp.sub_node] {
			return errors.new_literal(err_solver_failed, .internal, 'batch flow dual optimality violated on unenabled sink arc')
		}
	}
}

// Borrows the prepared per-slot tariff index.
struct FlowTariffs {
	slot_tranche_cnt []int
	slot_tranche_cap []f64
	tr_off           []int
	tr_sorted        []TariffTranche
}

// Borrows the sub-interval and job adjacency inputs from the planner.
struct FlowCsrInput {
	sub_start     []i64
	sub_end       []i64
	sub_slot      []int
	sub_active_id []int
	job_lo        []int
	job_deg       []int
	n_active      int
	n_js          int
	n_sink_arcs   int
}

struct FlowCsrLayout {
	n_jobs  int
	n_nodes int
	src     int
	snk     int
}

// Borrows the job-to-sub-interval arc metadata from the CSR builder.
struct FlowJobArcs {
	js_edges []int
	js_job   []int
	js_slot  []int
	js_cap   []f64
	n_js     int
}

// Borrows the solved sink arc metadata; s_idx is the exclusive end of the enabled prefix.
struct FlowSinkArcs {
	sink_specs  []FlowSinkSpec
	sink_fwd_ei []int
	sink_used   []NeumaierSum
	s_idx       int
}

fn validate_flow_tariffs(forecast &Forecast, tranches []TariffTranche, mut slot_tranche_cnt []int, mut slot_tranche_cap []f64, mut slot_tranche_sum []NeumaierSum, mut slot_last_price []f64) ! {
	n_slots := forecast.slots.len
	for t in tranches {
		t.validate()!
		if t.slot_index >= n_slots {
			return errors.new_literal(err_invalid_input, .invalid_input, 'tariff tranche slot_index out of bounds')
		}
		si := t.slot_index
		slot_tranche_cnt[si]++
		if slot_tranche_cnt[si] > max_tariff_tranches_per_slot {
			return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'slot exceeds max_tariff_tranches_per_slot')
		}
		if slot_last_price[si] >= 0.0 && t.price_per_kwh < slot_last_price[si] {
			return errors.new_literal(err_invalid_input, .invalid_input, 'tariff tranches for a slot must have non-decreasing price_per_kwh')
		}
		slot_last_price[si] = t.price_per_kwh
		slot_avail := forecast.slots[si].available_capacity_kw
		if slot_avail <= 0.0 {
			return errors.new_literal(err_invalid_input, .invalid_input, 'tariff tranche targets zero-capacity forecast slot')
		}
		slot_tranche_sum[si].add(t.capacity_kw)
		excess := slot_tranche_sum[si].diff_from(slot_avail)
		cap_val := slot_tranche_sum[si].value()
		err_ub := slot_tranche_sum[si].max_abs_error()
		if !math.is_finite(cap_val) || !math.is_finite(excess) || !math.is_finite(err_ub)
			|| excess + err_ub > 0.0 {
			return errors.new_literal(err_invalid_input, .invalid_input, 'sum of slot tariff tranche capacities exceeds available_capacity_kw')
		}
		slot_tranche_cap[si] = cap_val
	}
}

fn plan_batch_flow_intervals(ctx &bctx.Context, planner Planner, jobs []FlexibleJob, forecast &Forecast, tariffs FlowTariffs, cfg BatchFlowConfig) !BatchSchedule {
	n_jobs := jobs.len
	n_slots := forecast.slots.len
	mut eff_deadlines := []i64{cap: n_jobs}
	unsafe { eff_deadlines.flags.set(.noslices) }
	defer {
		unsafe { eff_deadlines.free() }
	}
	for j := 0; j < n_jobs; j++ {
		eff_deadlines << compute_eff_deadline(jobs[j])
	}

	first_start := forecast.slots[0].start_sec
	last_end := forecast.slots[n_slots - 1].end_sec
	mut bp := []i64{cap: n_slots * 2 + n_jobs * 2}
	unsafe { bp.flags.set(.noslices) }
	defer {
		unsafe { bp.free() }
	}
	for s := 0; s < n_slots; s++ {
		bp << forecast.slots[s].start_sec
		bp << forecast.slots[s].end_sec
	}
	for j := 0; j < n_jobs; j++ {
		es := jobs[j].earliest_start_sec
		if es > first_start && es < last_end {
			bp << es
		}
		ed := eff_deadlines[j]
		if ed > first_start && ed < last_end {
			bp << ed
		}
	}
	sort_i64_asc(mut bp)

	max_subs := if bp.len > 1 { bp.len - 1 } else { 0 }
	mut sub_start := []i64{cap: max_subs}
	unsafe { sub_start.flags.set(.noslices) }
	defer {
		unsafe { sub_start.free() }
	}
	mut sub_end := []i64{cap: max_subs}
	unsafe { sub_end.flags.set(.noslices) }
	defer {
		unsafe { sub_end.free() }
	}
	mut sub_slot := []int{cap: max_subs}
	unsafe { sub_slot.flags.set(.noslices) }
	defer {
		unsafe { sub_slot.free() }
	}
	mut s_cur := 0
	for i := 0; i + 1 < bp.len; i++ {
		a := bp[i]
		b := bp[i + 1]
		if a == b {
			continue
		}
		for s_cur < n_slots && forecast.slots[s_cur].end_sec <= a {
			s_cur++
		}
		if s_cur < n_slots && forecast.slots[s_cur].start_sec <= a
			&& b <= forecast.slots[s_cur].end_sec {
			sub_start << a
			sub_end << b
			sub_slot << s_cur
		}
	}
	return plan_batch_flow_subgraph(ctx, planner, jobs, eff_deadlines, forecast,
		sub_start, sub_end, sub_slot, tariffs, cfg)
}

fn plan_batch_flow_subgraph(ctx &bctx.Context, planner Planner, jobs []FlexibleJob, eff_deadlines []i64, forecast &Forecast, sub_start []i64, sub_end []i64, sub_slot []int, tariffs FlowTariffs, cfg BatchFlowConfig) !BatchSchedule {
	n_jobs := jobs.len
	n_subs := sub_start.len
	mut sub_active_id := []int{len: n_subs, init: -1}
	unsafe { sub_active_id.flags.set(.noslices) }
	defer {
		unsafe { sub_active_id.free() }
	}
	mut job_lo := []int{len: n_jobs, init: 0}
	unsafe { job_lo.flags.set(.noslices) }
	defer {
		unsafe { job_lo.free() }
	}
	mut job_deg := []int{len: n_jobs, init: 0}
	unsafe { job_deg.flags.set(.noslices) }
	defer {
		unsafe { job_deg.free() }
	}
	n_active, n_js, n_sink_arcs := index_batch_flow_subgraph(planner, jobs, eff_deadlines,
		forecast, sub_start, sub_end, sub_slot, tariffs, mut sub_active_id, mut job_lo, mut job_deg)!
	if n_active > cfg.max_subintervals || n_js + n_sink_arcs > cfg.max_edges {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'batch flow graph dimensions exceed cfg bounds')
	}
	input := FlowCsrInput{
		sub_start:     sub_start
		sub_end:       sub_end
		sub_slot:      sub_slot
		sub_active_id: sub_active_id
		job_lo:        job_lo
		job_deg:       job_deg
		n_active:      n_active
		n_js:          n_js
		n_sink_arcs:   n_sink_arcs
	}
	return solve_batch_flow_csr(ctx, planner, jobs, eff_deadlines, forecast, input, tariffs, cfg)
}

fn index_batch_flow_subgraph(planner Planner, jobs []FlexibleJob, eff_deadlines []i64, forecast &Forecast, sub_start []i64, sub_end []i64, sub_slot []int, tariffs FlowTariffs, mut sub_active_id []int, mut job_lo []int, mut job_deg []int) !(int, int, int) {
	n_jobs := jobs.len
	n_subs := sub_start.len
	mut n_active := 0
	mut n_js := 0
	mut n_sink_arcs := 0
	for j := 0; j < n_jobs; j++ {
		job := jobs[j]
		ed := eff_deadlines[j]
		mut lo := 0
		mut hi := n_subs
		for lo < hi {
			mid := lo + (hi - lo) / 2
			if sub_start[mid] < job.earliest_start_sec {
				lo = mid + 1
			} else {
				hi = mid
			}
		}
		job_lo[j] = lo
		mut j_edges := 0
		for k := lo; k < n_subs && sub_end[k] <= ed; k++ {
			si := sub_slot[k]
			slot := forecast.slots[si]
			has_tr := tariffs.slot_tranche_cnt[si] > 0
			if planner.cost.energy_cost_weight > 0.0 && !has_tr && !slot.has_price {
				return errors.new_literal(err_invalid_forecast, .invalid_input, 'forecast slot missing price_per_kwh for positive energy_cost_weight')
			}
			eff_slot_cap := if has_tr {
				tariffs.slot_tranche_cap[si]
			} else {
				slot.available_capacity_kw
			}
			cap_kw := if job.power_kw < eff_slot_cap { job.power_kw } else { eff_slot_cap }
			if cap_kw <= 0.0 {
				continue
			}
			if sub_active_id[k] == -1 {
				sub_active_id[k] = n_active
				n_active++
				n_sink_arcs += if has_tr { tariffs.slot_tranche_cnt[si] } else { 1 }
			}
			j_edges++
			n_js++
		}
		if j_edges == 0 {
			return errors.new_literal(err_infeasible, .conflict, 'job has no eligible forecast slots')
		}
		job_deg[j] = j_edges
	}
	return n_active, n_js, n_sink_arcs
}

fn count_flow_csr_degrees(jobs []FlexibleJob, eff_deadlines []i64, forecast &Forecast, input FlowCsrInput, tariffs FlowTariffs, layout FlowCsrLayout, mut deg []int) {
	n_subs := input.sub_start.len
	deg[layout.src] = layout.n_jobs
	for j := 0; j < layout.n_jobs; j++ {
		deg[1 + j] = 1 + input.job_deg[j]
	}
	for j := 0; j < layout.n_jobs; j++ {
		job := jobs[j]
		ed := eff_deadlines[j]
		for k := input.job_lo[j]; k < n_subs && input.sub_end[k] <= ed; k++ {
			aid := input.sub_active_id[k]
			if aid < 0 {
				continue
			}
			si := input.sub_slot[k]
			eff_slot_cap := if tariffs.slot_tranche_cnt[si] > 0 {
				tariffs.slot_tranche_cap[si]
			} else {
				forecast.slots[si].available_capacity_kw
			}
			if job.power_kw > 0.0 && eff_slot_cap > 0.0 {
				deg[1 + layout.n_jobs + aid]++
			}
		}
	}
	for k := 0; k < n_subs; k++ {
		aid := input.sub_active_id[k]
		if aid < 0 {
			continue
		}
		si := input.sub_slot[k]
		cnt := if tariffs.slot_tranche_cnt[si] > 0 { tariffs.slot_tranche_cnt[si] } else { 1 }
		deg[1 + layout.n_jobs + aid] += cnt
	}
	deg[layout.snk] = input.n_sink_arcs
}

fn add_flow_source_arcs(jobs []FlexibleJob, src int, mut edges []FlowCsrEdge, mut edge_end []int) {
	n_jobs := jobs.len
	for j := 0; j < n_jobs; j++ {
		v := 1 + j
		ei := edge_end[src]
		ri := edge_end[v]
		edge_end[src]++
		edge_end[v]++
		edges[ei] = FlowCsrEdge{
			to:  v
			rev: ri
			res: jobs[j].energy_kwh
		}
		edges[ri] = FlowCsrEdge{
			to:  src
			rev: ei
			res: 0.0
		}
	}
}

fn add_flow_job_arcs(jobs []FlexibleJob, eff_deadlines []i64, forecast &Forecast, input FlowCsrInput, tariffs FlowTariffs, mut edges []FlowCsrEdge, mut edge_end []int, mut js_edges []int, mut js_job []int, mut js_slot []int, mut js_cap []f64) ! {
	n_jobs := jobs.len
	n_subs := input.sub_start.len
	for j := 0; j < n_jobs; j++ {
		job := jobs[j]
		ed := eff_deadlines[j]
		u := 1 + j
		for k := input.job_lo[j]; k < n_subs && input.sub_end[k] <= ed; k++ {
			aid := input.sub_active_id[k]
			if aid < 0 {
				continue
			}
			si := input.sub_slot[k]
			eff_slot_cap := if tariffs.slot_tranche_cnt[si] > 0 {
				tariffs.slot_tranche_cap[si]
			} else {
				forecast.slots[si].available_capacity_kw
			}
			cap_kw := if job.power_kw < eff_slot_cap { job.power_kw } else { eff_slot_cap }
			if cap_kw <= 0.0 {
				continue
			}
			dt_sec := u64(input.sub_end[k]) - u64(input.sub_start[k])
			max_e := sub_cap_kwh_floor(cap_kw, dt_sec)
			if !math.is_finite(max_e) {
				return errors.new_literal(err_solver_failed, .internal, 'non-finite batch flow variable bound')
			}
			v := 1 + n_jobs + aid
			ei := edge_end[u]
			ri := edge_end[v]
			edge_end[u]++
			edge_end[v]++
			edges[ei] = FlowCsrEdge{
				to:  v
				rev: ri
				res: max_e
			}
			edges[ri] = FlowCsrEdge{
				to:  u
				rev: ei
				res: 0.0
			}
			js_edges << ei
			js_job << j
			js_slot << si
			js_cap << max_e
		}
	}
}

fn solve_flow_sink_network(ctx &bctx.Context, planner Planner, jobs []FlexibleJob, eff_deadlines []i64, forecast &Forecast, input FlowCsrInput, tariffs FlowTariffs, cfg BatchFlowConfig, layout FlowCsrLayout, job_arcs FlowJobArcs, off []int, sub_js_end []int, mut edges []FlowCsrEdge, mut edge_end []int) !BatchSchedule {
	mut sink_specs := []FlowSinkSpec{cap: input.n_sink_arcs}
	unsafe { sink_specs.flags.set(.noslices) }
	defer {
		unsafe { sink_specs.free() }
	}
	mut sub_agg_cap := []NeumaierSum{len: input.n_active, init: NeumaierSum{}}
	unsafe { sub_agg_cap.flags.set(.noslices) }
	defer {
		unsafe { sub_agg_cap.free() }
	}
	mut sub_phys_cap := []f64{len: input.n_active, init: 0.0}
	unsafe { sub_phys_cap.flags.set(.noslices) }
	defer {
		unsafe { sub_phys_cap.free() }
	}
	mut sub_cap_err := []f64{len: input.n_active, init: 0.0}
	unsafe { sub_cap_err.flags.set(.noslices) }
	defer {
		unsafe { sub_cap_err.free() }
	}
	build_flow_sink_specs(planner, forecast, input, tariffs, layout.n_jobs,
		mut sink_specs, mut sub_agg_cap, mut sub_phys_cap, mut sub_cap_err)!
	check_flow_aggregate_capacity(jobs, sub_agg_cap, sub_cap_err)!
	return solve_batch_flow_tiers(ctx, jobs, eff_deadlines, forecast, cfg, layout,
		job_arcs, off, sub_js_end, sink_specs, sub_agg_cap, sub_phys_cap,
		mut edges, mut edge_end)
}

fn build_flow_sink_specs(planner Planner, forecast &Forecast, input FlowCsrInput, tariffs FlowTariffs, n_jobs int, mut sink_specs []FlowSinkSpec, mut sub_agg_cap []NeumaierSum, mut sub_phys_cap []f64, mut sub_cap_err []f64) ! {
	n_subs := input.sub_start.len
	for k := 0; k < n_subs; k++ {
		aid := input.sub_active_id[k]
		if aid < 0 {
			continue
		}
		si := input.sub_slot[k]
		slot := forecast.slots[si]
		dt_sec := u64(input.sub_end[k]) - u64(input.sub_start[k])
		phys_cap := sub_cap_kwh_floor(slot.available_capacity_kw, dt_sec)
		if !math.is_finite(phys_cap) {
			return errors.new_literal(err_solver_failed, .internal, 'non-finite batch flow physical capacity bound')
		}
		sub_phys_cap[aid] = phys_cap
		eff_i := effective_intensity(slot, planner.cost.uncertainty_policy)
		sub_node := 1 + n_jobs + aid
		if tariffs.slot_tranche_cnt[si] > 0 {
			mut sum_cap := NeumaierSum{}
			mut err_acc := NeumaierSum{}
			for ti := tariffs.tr_off[si]; ti < tariffs.tr_off[si + 1]; ti++ {
				tr := tariffs.tr_sorted[ti]
				mut t_cap := sub_cap_kwh_floor(tr.capacity_kw, dt_sec)
				ucost := planner.cost.carbon_weight * eff_i +
					planner.cost.energy_cost_weight * tr.price_per_kwh
				if !math.is_finite(t_cap) || !math.is_finite(ucost) {
					return errors.new_literal(err_solver_failed, .internal, 'non-finite batch flow tranche bound or cost')
				}
				// Clamp <= 1 ULP rounding excess against physical slot sub-interval capacity.
				mut probe := sum_cap
				probe.add(t_cap)
				if probe.diff_from(phys_cap) + probe.max_abs_error() > 0.0 {
					t_cap = math.max(0.0, -sum_cap.diff_from(phys_cap) - sum_cap.max_abs_error())
				}
				sum_cap.add(t_cap)
				if dt_sec % u64(225) != 0 {
					err_acc.add(sub_cap_error_bound(tr.capacity_kw, dt_sec, t_cap))
				}
				sink_specs << FlowSinkSpec{
					sub_node:    sub_node
					slot_index:  si
					tranche_idx: ti - tariffs.tr_off[si]
					cap:         t_cap
					cost:        ucost
				}
			}
			sub_agg_cap[aid] = sum_cap
			sub_cap_err[aid] = err_acc.value() + err_acc.max_abs_error() + sum_cap.max_abs_error()
		} else {
			price := if slot.has_price { slot.price_per_kwh } else { 0.0 }
			ucost := planner.cost.carbon_weight * eff_i + planner.cost.energy_cost_weight * price
			if !math.is_finite(ucost) {
				return errors.new_literal(err_solver_failed, .internal, 'non-finite batch flow capacity or cost')
			}
			mut phys_sum := NeumaierSum{}
			phys_sum.add(phys_cap)
			sub_agg_cap[aid] = phys_sum
			sub_cap_err[aid] = if dt_sec % u64(225) != 0 {
				sub_cap_error_bound(slot.available_capacity_kw, dt_sec, phys_cap)
			} else {
				0.0
			}
			sink_specs << FlowSinkSpec{
				sub_node:    sub_node
				slot_index:  si
				tranche_idx: 0
				cap:         phys_cap
				cost:        ucost
			}
		}
	}
	sort_sink_specs_asc(mut sink_specs)
}

fn check_flow_aggregate_capacity(jobs []FlexibleJob, sub_agg_cap []NeumaierSum, sub_cap_err []f64) ! {
	n_jobs := jobs.len
	n_active := sub_agg_cap.len
	// Pre-solve compensated aggregate demand vs capacity check with saturation against f64 overflow.
	mut total_job_demand := NeumaierSum{}
	for j := 0; j < n_jobs; j++ {
		total_job_demand.add(jobs[j].energy_kwh)
	}
	tot_dem_val := total_job_demand.value()
	mut total_sub_cap := NeumaierSum{}
	mut tot_cap_err := NeumaierSum{}
	mut tot_covered := !math.is_finite(tot_dem_val)
	for aid := 0; aid < n_active && !tot_covered; aid++ {
		agg_v := sub_agg_cap[aid].value()
		if agg_v > tot_dem_val && total_job_demand.diff_from_sum(sub_agg_cap[aid]) <= 0.0 {
			tot_covered = true
			break
		}
		total_sub_cap.add(sub_agg_cap[aid].sum)
		total_sub_cap.add(sub_agg_cap[aid].comp)
		total_sub_cap.add(sub_agg_cap[aid].comp2)
		tot_cap_err.add(sub_cap_err[aid])
		if !math.is_finite(total_sub_cap.value())
			|| total_job_demand.diff_from_sum(total_sub_cap) <= 0.0 {
			tot_covered = true
		}
	}
	if !tot_covered {
		tot_err_ub := tot_cap_err.value() + tot_cap_err.max_abs_error()
		tot_shortfall := total_job_demand.diff_from_sum(total_sub_cap) - total_job_demand.max_abs_error() - total_sub_cap.max_abs_error() - tot_err_ub
		if !math.is_finite(tot_shortfall) {
			return errors.new_literal(err_solver_failed, .internal, 'non-finite batch flow aggregate capacity check')
		}
		if tot_shortfall > 0.0 {
			return errors.new_literal(err_infeasible, .conflict, 'batch flow total demand exceeds available slot capacity')
		}
	}
}

fn solve_batch_flow_tiers(ctx &bctx.Context, jobs []FlexibleJob, eff_deadlines []i64, forecast &Forecast, cfg BatchFlowConfig, layout FlowCsrLayout, job_arcs FlowJobArcs, off []int, sub_js_end []int, sink_specs []FlowSinkSpec, sub_agg_cap []NeumaierSum, sub_phys_cap []f64, mut edges []FlowCsrEdge, mut edge_end []int) !BatchSchedule {
	n_nodes := layout.n_nodes
	mut sink_fwd_ei := []int{len: sink_specs.len, init: -1}
	unsafe { sink_fwd_ei.flags.set(.noslices) }
	defer {
		unsafe { sink_fwd_ei.free() }
	}
	mut sink_used := []NeumaierSum{len: sink_specs.len, init: NeumaierSum{}}
	unsafe { sink_used.flags.set(.noslices) }
	defer {
		unsafe { sink_used.free() }
	}

	mut level := []int{len: n_nodes, init: -1}
	unsafe { level.flags.set(.noslices) }
	defer {
		unsafe { level.free() }
	}
	mut queue := []int{len: n_nodes, init: 0}
	unsafe { queue.flags.set(.noslices) }
	defer {
		unsafe { queue.free() }
	}
	mut cur := []int{len: n_nodes, init: 0}
	unsafe { cur.flags.set(.noslices) }
	defer {
		unsafe { cur.free() }
	}
	mut dead_node := []bool{len: n_nodes, init: false}
	unsafe { dead_node.flags.set(.noslices) }
	defer {
		unsafe { dead_node.free() }
	}
	s_idx := run_flow_cost_tiers(ctx, cfg, layout, off, sub_js_end, sink_specs,
		mut edges, mut edge_end, mut sink_fwd_ei, mut sink_used,
		mut level, mut queue, mut cur, mut dead_node)!
	sink_arcs := FlowSinkArcs{
		sink_specs:  sink_specs
		sink_fwd_ei: sink_fwd_ei
		sink_used:   sink_used
		s_idx:       s_idx
	}
	verify_flow_primal_bounds(cfg, layout.n_jobs, edges, job_arcs, sink_arcs,
		sub_agg_cap, sub_phys_cap)!
	return build_batch_flow_schedule(jobs, eff_deadlines, forecast, cfg, layout,
		edges, off, edge_end, job_arcs, sink_arcs, mut queue)
}

fn run_flow_cost_tiers(ctx &bctx.Context, cfg BatchFlowConfig, layout FlowCsrLayout, off []int, sub_js_end []int, sink_specs []FlowSinkSpec, mut edges []FlowCsrEdge, mut edge_end []int, mut sink_fwd_ei []int, mut sink_used []NeumaierSum, mut level []int, mut queue []int, mut cur []int, mut dead_node []bool) !int {
	push_loss_tol := cfg.conservation_tol_kwh * 1e-3
	mut augmentations := 0
	mut s_idx := 0
	for s_idx < sink_specs.len {
		rem_total := remaining_job_demand(edges, off[layout.src], layout.n_jobs)
		if rem_total <= 0.0 {
			break
		}
		check_schedule_ctx(ctx)!

		tier_cost := sink_specs[s_idx].cost
		mut tier_end := s_idx + 1
		for tier_end < sink_specs.len && sink_specs[tier_end].cost == tier_cost {
			tier_end++
		}

		need_dinic, greedy_augmentations := enable_flow_sink_tier(cfg, layout, off,
			sub_js_end, sink_specs, mut edges, mut edge_end, mut sink_fwd_ei,
			mut sink_used, dead_node, s_idx, tier_end, augmentations, push_loss_tol)!
		augmentations = greedy_augmentations
		s_idx = tier_end
		if !need_dinic {
			continue
		}

		augmentations = push_flow_blocking_paths(ctx, cfg, layout, off, edge_end,
			sink_specs, mut edges, mut sink_used, mut level, mut queue, mut cur,
			mut dead_node, augmentations, push_loss_tol)!
	}
	return s_idx
}

fn enable_flow_sink_tier(cfg BatchFlowConfig, layout FlowCsrLayout, off []int, sub_js_end []int, sink_specs []FlowSinkSpec, mut edges []FlowCsrEdge, mut edge_end []int, mut sink_fwd_ei []int, mut sink_used []NeumaierSum, dead_node []bool, s_idx int, tier_end int, initial_augmentations int, push_loss_tol f64) !(bool, int) {
	mut augmentations := initial_augmentations
	mut need_dinic := false
	for ti := s_idx; ti < tier_end; ti++ {
		sp := sink_specs[ti]
		u := sp.sub_node
		aid := u - 1 - layout.n_jobs
		js_end := sub_js_end[aid]
		ei := edge_end[u]
		ri := edge_end[layout.snk]
		edge_end[u]++
		edge_end[layout.snk]++
		edges[ei] = FlowCsrEdge{
			to:       layout.snk
			rev:      ri
			sink_idx: ti
			res:      sp.cap
		}
		edges[ri] = FlowCsrEdge{
			to:  u
			rev: ei
			res: 0.0
		}
		sink_fwd_ei[ti] = ei

		if dead_node[u] {
			continue
		}

		// Direct 3-hop greedy push: SRC -> job -> sub u -> SNK (counts toward max_augmentations).
		mut rem_sub := edges[ei].res
		for rev_ei := off[u]; rev_ei < js_end && rem_sub > 0.0; rev_ei++ {
			j_idx := edges[rev_ei].to - 1
			src_ei := off[layout.src] + j_idx
			rem_job := edges[src_ei].res
			if rem_job <= 0.0 {
				continue
			}
			fwd_js := edges[rev_ei].rev
			rem_js := edges[fwd_js].res
			if rem_js <= 0.0 {
				continue
			}
			mut push := rem_sub
			if rem_job < push {
				push = rem_job
			}
			if rem_js < push {
				push = rem_js
			}
			augmentations++
			if augmentations > cfg.max_augmentations {
				return errors.new_literal(err_solver_failed, .internal, 'batch flow solver exceeded max_augmentations')
			}
			apply_flow_push(mut edges, src_ei, edges[src_ei].rev, sink_specs, mut sink_used,
				push, push_loss_tol)!
			apply_flow_push(mut edges, fwd_js, rev_ei, sink_specs, mut sink_used, push,
				push_loss_tol)!
			apply_flow_push(mut edges, ei, ri, sink_specs, mut sink_used, push, push_loss_tol)!
			rem_sub = edges[ei].res
		}
		if rem_sub > 0.0 {
			need_dinic = true
		}
	}
	return need_dinic, augmentations
}

fn push_flow_blocking_paths(ctx &bctx.Context, cfg BatchFlowConfig, layout FlowCsrLayout, off []int, edge_end []int, sink_specs []FlowSinkSpec, mut edges []FlowCsrEdge, mut sink_used []NeumaierSum, mut level []int, mut queue []int, mut cur []int, mut dead_node []bool, initial_augmentations int, push_loss_tol f64) !int {
	mut augmentations := initial_augmentations
	for {
		rem_now := remaining_job_demand(edges, off[layout.src], layout.n_jobs)
		if rem_now <= 0.0 {
			break
		}
		check_schedule_ctx(ctx)!
		augmentations++
		if augmentations > cfg.max_augmentations {
			return errors.new_literal(err_solver_failed, .internal, 'batch flow solver exceeded max_augmentations')
		}
		for v := 0; v < layout.n_nodes; v++ {
			level[v] = -1
		}
		level[layout.src] = 0
		queue[0] = layout.src
		mut qh := 0
		mut qt := 1
		for qh < qt {
			u := queue[qh]
			qh++
			lim := edge_end[u]
			for ei := off[u]; ei < lim; ei++ {
				e := edges[ei]
				if e.res > 0.0 && level[e.to] == -1 {
					level[e.to] = level[u] + 1
					queue[qt] = e.to
					qt++
				}
			}
		}
		if level[layout.snk] == -1 {
			for v := 0; v < layout.n_nodes; v++ {
				if level[v] == -1 {
					dead_node[v] = true
				}
			}
			break
		}
		for v := 0; v < layout.n_nodes; v++ {
			cur[v] = off[v]
		}
		pushed := flow_dinic_dfs(mut edges, edge_end, layout.src, layout.snk, rem_now, level, mut cur,
			sink_specs, mut sink_used, push_loss_tol)!
		if pushed <= 0.0 {
			break
		}
	}
	return augmentations
}

fn verify_flow_primal_bounds(cfg BatchFlowConfig, n_jobs int, edges []FlowCsrEdge, job_arcs FlowJobArcs, sink_arcs FlowSinkArcs, sub_agg_cap []NeumaierSum, sub_phys_cap []f64) ! {
	n_active := sub_phys_cap.len
	n_js := job_arcs.n_js
	// Verify primal feasibility using exact compensated differences (never rounded .value()):
	// per-arc bounds, physical & tranche sub-interval capacity, and sub-interval flow conservation.
	mut sub_sums := []NeumaierSum{len: n_active, init: NeumaierSum{}}
	unsafe { sub_sums.flags.set(.noslices) }
	defer {
		unsafe { sub_sums.free() }
	}
	mut sub_out_sums := []NeumaierSum{len: n_active, init: NeumaierSum{}}
	unsafe { sub_out_sums.flags.set(.noslices) }
	defer {
		unsafe { sub_out_sums.free() }
	}
	eps_f64 := 2.220446049250313e-16
	for i := 0; i < n_js; i++ {
		e := edges[job_arcs.js_edges[i]]
		flow := edges[e.rev].res
		arc_tol := math.min(cfg.conservation_tol_kwh, math.max(job_arcs.js_cap[i] * 1e-12,
			8.0 * eps_f64 * job_arcs.js_cap[i]))
		if !math.is_finite(flow) || flow < 0.0 || flow - job_arcs.js_cap[i] > arc_tol {
			return errors.new_literal(err_solver_failed, .internal, 'batch flow primal arc bound violated')
		}
		aid := e.to - 1 - n_jobs
		sub_sums[aid].add(flow)
	}
	for ti := 0; ti < sink_arcs.s_idx; ti++ {
		ei := sink_arcs.sink_fwd_ei[ti]
		if ei < 0 {
			continue
		}
		su := sink_arcs.sink_used[ti]
		out_flow := su.value()
		sp_cap := sink_arcs.sink_specs[ti].cap
		sink_tol := math.min(cfg.conservation_tol_kwh, math.max(sp_cap * 1e-12,
			8.0 * eps_f64 * sp_cap))
		if !math.is_finite(out_flow) || out_flow < 0.0
			|| su.diff_from(sp_cap) + su.max_abs_error() > sink_tol {
			return errors.new_literal(err_solver_failed, .internal, 'batch flow sink arc bound violated')
		}
		aid := sink_arcs.sink_specs[ti].sub_node - 1 - n_jobs
		sub_out_sums[aid].add(su.sum)
		sub_out_sums[aid].add(su.comp)
		sub_out_sums[aid].add(su.comp2)
	}
	for aid := 0; aid < n_active; aid++ {
		phys_lim := sub_phys_cap[aid]
		agg_lim := sub_agg_cap[aid]
		err_in := sub_sums[aid].max_abs_error()
		err_out := sub_out_sums[aid].max_abs_error()
		err_agg := agg_lim.max_abs_error()
		excess_in_phys := sub_sums[aid].diff_from(phys_lim)
		excess_out_phys := sub_out_sums[aid].diff_from(phys_lim)
		excess_in_agg := sub_sums[aid].diff_from_sum(agg_lim)
		excess_out_agg := sub_out_sums[aid].diff_from_sum(agg_lim)
		sub_imbalance := math.abs(sub_sums[aid].diff_from_sum(sub_out_sums[aid])) + err_in + err_out
		out_tol := f64(n_jobs + 2) * 4.0 * eps_f64 * phys_lim
		cap_tol := math.min(cfg.conservation_tol_kwh, out_tol)
		agg_val := agg_lim.value()
		agg_out_tol := f64(n_jobs + 2) * 4.0 * eps_f64 * agg_val
		agg_cap_tol := math.min(cfg.conservation_tol_kwh, agg_out_tol)
		imb_tol := math.max(math.min(cfg.conservation_tol_kwh, phys_lim * 1e-12), out_tol)
		if !math.is_finite(excess_in_phys) || !math.is_finite(excess_out_phys)
			|| !math.is_finite(excess_in_agg) || !math.is_finite(excess_out_agg)
			|| !math.is_finite(sub_imbalance)
			|| excess_in_phys + err_in > cap_tol
			|| excess_out_phys + err_out > out_tol
			|| excess_in_agg + err_in + err_agg > agg_cap_tol
			|| excess_out_agg + err_out + err_agg > agg_out_tol {
			return errors.new_literal(err_solver_failed, .internal, 'batch flow sub-interval capacity violated')
		}
		if sub_imbalance > imb_tol {
			return errors.new_literal(err_solver_failed, .internal, 'batch flow sub-interval flow conservation violated')
		}
	}
}

fn build_batch_flow_schedule(jobs []FlexibleJob, eff_deadlines []i64, forecast &Forecast, cfg BatchFlowConfig, layout FlowCsrLayout, edges []FlowCsrEdge, off []int, edge_end []int, job_arcs FlowJobArcs, sink_arcs FlowSinkArcs, mut queue []int) !BatchSchedule {
	n_jobs := layout.n_jobs
	n_js := job_arcs.n_js
	// Aggregate EVERY positive flow into public SlotAllocations per (job_idx ASC, slot_index ASC).
	mut allocs := []SlotAllocation{cap: n_js}
	unsafe { allocs.flags.set(.noslices) }
	mut ok := false
	defer {
		if !ok {
			unsafe { allocs.free() }
		}
	}

	mut alloc_job_sums := []NeumaierSum{len: n_jobs, init: NeumaierSum{}}
	unsafe { alloc_job_sums.flags.set(.noslices) }
	defer {
		unsafe { alloc_job_sums.free() }
	}

	collect_flow_allocations(jobs, eff_deadlines, forecast, edges, job_arcs,
		mut allocs, mut alloc_job_sums)!
	max_res := verify_flow_job_conservation(jobs, cfg, edges, off, layout.src,
		alloc_job_sums)!
	// Optional single-pass O(V+E) exact zero-tolerance reduced-cost dual potential certificate
	// over EVERY strictly positive (> 0.0) residual arc (scale-invariant, zero drift).
	if cfg.optimality_check == .primal_and_dual {
		verify_flow_dual_optimality(edges, off, edge_end, sink_arcs.sink_specs, sink_arcs.sink_fwd_ei, sink_arcs.s_idx,
			layout.n_nodes, layout.snk, mut queue)!
	}
	final_carbon, final_cost := compute_flow_totals(forecast, sink_arcs)!
	ok = true
	return BatchSchedule{
		accounting_method:             forecast.accounting_method
		total_carbon_gco2e:            final_carbon
		total_cost:                    final_cost
		max_conservation_residual_kwh: max_res
		allocations:                   allocs
		valid:                         true
	}
}

fn collect_flow_allocations(jobs []FlexibleJob, eff_deadlines []i64, forecast &Forecast, edges []FlowCsrEdge, job_arcs FlowJobArcs, mut allocs []SlotAllocation, mut alloc_job_sums []NeumaierSum) ! {
	n_js := job_arcs.n_js
	mut cur_job := -1
	mut cur_slot := -1
	mut cur_energy := NeumaierSum{}
	for i := 0; i < n_js; i++ {
		e := edges[job_arcs.js_edges[i]]
		flow := edges[e.rev].res
		vj := job_arcs.js_job[i]
		vs := job_arcs.js_slot[i]
		if vj != cur_job || vs != cur_slot {
			cur_e := cur_energy.value()
			if cur_job >= 0 && cur_e > 0.0 {
				al := make_slot_allocation(jobs[cur_job], forecast.slots[cur_slot], cur_slot,
					eff_deadlines[cur_job], cur_e)!
				allocs << al
				alloc_job_sums[cur_job].add(al.energy_kwh)
			}
			cur_job = vj
			cur_slot = vs
			cur_energy = NeumaierSum{}
		}
		if flow > 0.0 {
			cur_energy.add(flow)
		}
	}
	cur_e_last := cur_energy.value()
	if cur_job >= 0 && cur_e_last > 0.0 {
		al := make_slot_allocation(jobs[cur_job], forecast.slots[cur_slot], cur_slot,
			eff_deadlines[cur_job], cur_e_last)!
		allocs << al
		alloc_job_sums[cur_job].add(al.energy_kwh)
	}
}

fn verify_flow_job_conservation(jobs []FlexibleJob, cfg BatchFlowConfig, edges []FlowCsrEdge, off []int, src int, alloc_job_sums []NeumaierSum) !f64 {
	n_jobs := jobs.len
	// Verify job energy conservation directly from the emitted public allocations via 3-word expansion,
	// enforcing both cfg.conservation_tol_kwh and per-job relative tolerance (1e-9 * energy_kwh) so
	// infeasible small-scale jobs cannot slip under a coarse absolute tolerance.
	mut max_res := 0.0
	mut violated_infeasible := false
	mut violated_conservation := false
	for j := 0; j < n_jobs; j++ {
		res := math.abs(alloc_job_sums[j].diff_from(jobs[j].energy_kwh)) +
			alloc_job_sums[j].max_abs_error()
		if !math.is_finite(res) {
			return errors.new_literal(err_solver_failed, .internal, 'non-finite conservation residual')
		}
		if res > max_res {
			max_res = res
		}
		rel_tol := jobs[j].energy_kwh * 1e-9
		job_tol := if rel_tol < cfg.conservation_tol_kwh {
			rel_tol
		} else {
			cfg.conservation_tol_kwh
		}
		if res > job_tol {
			if edges[off[src] + j].res > job_tol {
				violated_infeasible = true
			} else {
				violated_conservation = true
			}
		}
	}
	if violated_infeasible {
		return errors.new_literal(err_infeasible, .conflict, 'batch flow problem is infeasible')
	}
	if violated_conservation {
		return errors.new_literal(err_solver_failed, .internal, 'batch flow energy conservation residual exceeded tolerance')
	}
	return max_res
}

fn compute_flow_totals(forecast &Forecast, sink_arcs FlowSinkArcs) !(f64, f64) {
	// Sum raw carbon and exact (linear or piecewise-linear) cost over enabled sink arcs.
	mut total_carbon := NeumaierSum{}
	mut total_cost := NeumaierSum{}
	for ti := 0; ti < sink_arcs.s_idx; ti++ {
		ei := sink_arcs.sink_fwd_ei[ti]
		if ei < 0 {
			continue
		}
		su := sink_arcs.sink_used[ti]
		if su.value() > 0.0 {
			sp := sink_arcs.sink_specs[ti]
			slot_g := forecast.slots[sp.slot_index].gco2e_per_kwh
			total_carbon.add(su.sum * slot_g)
			total_carbon.add(su.comp * slot_g)
			total_carbon.add(su.comp2 * slot_g)
			total_cost.add(su.sum * sp.cost)
			total_cost.add(su.comp * sp.cost)
			total_cost.add(su.comp2 * sp.cost)
		}
	}
	final_carbon := total_carbon.value()
	final_cost := total_cost.value()
	if !math.is_finite(final_carbon) || !math.is_finite(final_cost) {
		return errors.new_literal(err_solver_failed, .internal, 'non-finite batch flow carbon or cost total')
	}
	return final_carbon, final_cost
}
