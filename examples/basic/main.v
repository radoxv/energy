module main

import base.clock
import base.context as bctx
import base.errors
import base.realtime
import base.resources
import bench
import check
import embedded.board
import energy
import energy.budget
import energy.carbon
import energy.embedded_power
import energy.grid
import energy.power
import energy.schedule
import energy.trials
import flow.telemetry
import kernels.units
import observe
import security.capabilities
import tasks.schedule as tsched

struct DemoMeter {
mut:
	ticks   u64
	mono_ns u64
}

fn demo_meter_read(user_data voidptr) !energy.RawCounterSample {
	mut m := unsafe { &DemoMeter(user_data) }
	s := energy.RawCounterSample{
		raw_ticks:       m.ticks
		mono_ns:         m.mono_ns
		clock_domain_id: 1
		quality:         .direct_calibrated
	}
	m.ticks += 1500
	m.mono_ns += 1_000_000_000
	return s
}

fn demo_workload(ctx &bctx.Context, user_data voidptr) !u64 {
	ctx.check()!
	_ = user_data
	return u64(50)
}

fn demo_quality(user_data voidptr) !bench.QualityObservation {
	_ = user_data
	return bench.QualityObservation{
		checked:       true
		passed:        true
		output_digest: u64(0x1234)
		has_digest:    true
		score:         0.99
		has_score:     true
	}
}

struct DemoPowerHw {
mut:
	cap  power.PowerCap
	freq power.FrequencyPolicy
}

fn demo_power_status(user_data voidptr) !power.DeviceStatus {
	hw := unsafe { &DemoPowerHw(user_data) }
	return power.DeviceStatus{
		state:                 .active
		current_cap:           hw.cap
		has_cap:               true
		current_freq:          hw.freq
		has_freq:              true
		thermal:               power.ThermalSensor{
			sensor_id:            1
			temp_celsius:         48.5
			critical_celsius:     95.0
			calibration_offset_c: 0.5
			observed_mono_ns:     1_000_000_000
			clock_domain_id:      1
			quality:              .direct_calibrated
		}
		has_thermal:           true
		observed_mono_ns:      1_000_000_000
		is_simulated_provider: true
	}
}

fn demo_apply_cap(cap power.PowerCap, user_data voidptr) !power.PowerCap {
	mut hw := unsafe { &DemoPowerHw(user_data) }
	hw.cap = cap
	return cap
}

fn demo_apply_freq(pol power.FrequencyPolicy, user_data voidptr) !power.FrequencyPolicy {
	mut hw := unsafe { &DemoPowerHw(user_data) }
	hw.freq = pol
	return pol
}

fn demo_grid_actuate(plan &grid.DispatchPlan, user_data voidptr) !u64 {
	_ = plan
	_ = user_data
	return u64(77)
}

fn demo_sleep_enter(target embedded_power.SleepMode, wake_mask u32, user_data voidptr) !embedded_power.WakeEvent {
	_ = user_data
	_ = wake_mask
	return embedded_power.WakeEvent{
		source:              .rtc_alarm
		sleep_mode:          target
		slept_ns:            500_000_000
		observed_mono_ns:    2_000_000_000
		clock_domain_id:     1
		measured_energy_uj:  120
		has_measured_energy: true
	}
}

fn demo_battery_read(user_data voidptr) !embedded_power.BatteryState {
	_ = user_data
	return embedded_power.BatteryState{
		has_soc:                 true
		soc_percent:             82.5
		soc_uncertainty_percent: 1.5
		voltage_mv:              3910
		current_ma:              -180
		temp_celsius:            28.0
		has_temp:                true
		remaining_wh:            12.4
		has_remaining_wh:        true
		health:                  .good
		quality:                 .direct_calibrated
		observed_mono_ns:        2_000_000_000
		clock_domain_id:         1
	}
}

fn run_demo() ! {
	// 1. Root energy: Meter, measure_delta, MeasureScope
	pkg := energy.new_domain(1, .package, 0, false)!
	dram := energy.new_domain(2, .dram, 0, false)!
	domains := [pkg, dram]
	defer {
		unsafe { domains.free() }
	}
	mut scope := energy.new_measure_scope(domains)!
	defer {
		scope.destroy()
	}
	mut dm := DemoMeter{
		ticks:   1000
		mono_ns: 1_000_000_000
	}
	mut meter := energy.new_meter(energy.MeterConfig{
		domain:                      pkg
		counter:                     energy.CounterSpec{
			width_bits:             32
			max_raw:                u64(0xffffffff)
			joules_per_tick:        0.01
			wrap_policy:            .single_wrap_modulo
			max_sample_interval_ns: 60_000_000_000
		}
		read_fn:                     demo_meter_read
		user_data:                   voidptr(&dm)
		clock_domain_id:             1
		calibration_uncertainty_rel: 0.01
	})!
	r0 := meter.read()!
	r1 := meter.read()!
	idle := energy.new_power_watts(2.0)!
	sample := energy.measure_delta(r0, r1, idle, 0.01, .net_subtract_idle_clamped)!
	_ = sample.average_power()!

	// 2. energy.trials (V6 energy.bench P1) — Student-t uses unset Seed{} & resamples == 0
	ctx := bctx.background()
	trial_name := bench.new_label('demo_op')!
	unit := bench.new_functional_unit(50, 'ops')!
	mut report := trials.run_trial(&ctx, mut meter, trials.TrialConfig{
		name:                 trial_name
		scope_domain:         pkg
		unit:                 unit
		warmup_runs:          1
		measured_runs:        3
		idle_policy:          .explicit_idle_watts
		explicit_idle_watts:  2.0
		idle_runs:            0
		idle_uncertainty_rel: 0.01
		meter_quality_policy: .require_direct
		ci_level:             0.95
		ci_method:            .student_t
		ci_estimator:         .mean
		ci_seed:              check.Seed{}
		ci_resamples:         0
		workload_fn:          demo_workload
		quality_fn:           demo_quality
		user_data:            unsafe { nil }
	})!
	defer {
		report.destroy()
	}
	mut pareto_cand := trials.ParetoCandidate{}
	trials.pareto_candidate_from_report_into(&report, mut pareto_cand, .net, .mean_ns_per_unit)!
	mut pareto_cands := []trials.ParetoCandidate{cap: 1}
	unsafe { pareto_cands.flags.set(.noslices) }
	defer {
		unsafe { pareto_cands.free() }
	}
	pareto_cands << pareto_cand
	mut frontier := trials.pareto_frontier_2d(pareto_cands, trials.ParetoConfig{
		energy_basis:          .net
		energy_estimator:      .mean
		latency_stat:          .mean_ns_per_unit
		unit:                  unit
		domain_match_policy:   .require_same_domain
		required_domain:       pkg
		meter_quality_policy:  .require_direct
		quality_gate_policy:   .require_passed
		quality_filter_action: .exclude_ineligible
		duplicate_policy:      .keep_all
	})!
	defer {
		frontier.destroy()
	}
	assert frontier.len() == 1

	// 3. energy.budget
	mut eb := budget.new_budget(budget.BudgetConfig{
		limit:                   budget.EnergyLimit{
			period_ns:   60_000_000_000
			soft_joules: 50.0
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
		max_active_reservations: 4
		clock_domain_id:         1
		initial_mono_ns:         1_000_000_000
	})!
	defer {
		eb.destroy()
	}
	est := budget.new_estimate(12.0, 15.0, 0.1, 1, resources.CostKind.estimated)!
	mut res := eb.acquire(&ctx, est, 0.99, true, 1_000_000_000)!
	_ = eb.settle(mut res, sample.net_energy, sample.quality, 0.99, true)!

	// 4. energy.carbon
	t0 := clock.new_timestamp(1_700_000_000, 0, 0, .utc_z, 0, .manual)!
	t1 := clock.new_timestamp(1_700_003_600, 0, 0, .utc_z, 0, .manual)!
	region := carbon.Region{
		code:          'EU-IT-NORTH'
		boundary_kind: .grid_zone
	}
	intensity := carbon.new_intensity(carbon.IntensityConfig{
		gco2e_per_kwh:   280.0
		uncertainty_rel: 0.05
		region:          region
		window:          carbon.new_time_window(t0, t1)!
		method:          .location_based
		source_tag:      'demo-grid'
		max_age_sec:     3600
		observed_at:     t0
	})!
	sci := carbon.compute_sci(sample.net_energy, intensity, none, t0, carbon.SciConfig{
		functional_unit_count: 50.0
		functional_unit_label: 'ops'
		freshness_policy:      .require_fresh
	})!

	// 5. energy.power (bound authority, capability-gated write + restore)
	mut mc := clock.new_manual_clock(t0, 1_000_000_000)!
	defer {
		mc.destroy()
	}
	clk := observe.manual_clock_ref(mc)!
	mut cap_reg := capabilities.new_registry(capabilities.RegistryConfig{
		max_capabilities:     8
		max_delegation_depth: 2
		clock:                clk
	})!
	defer {
		cap_reg.destroy()
	}
	write_tok := cap_reg.issue_root(capabilities.CapabilitySpec{
		scope:           '/power/pkg0'
		tenant_id:       'demo'
		rights:          capabilities.right_write
		expires_at_unix: 1_700_003_600
	})!
	mut hw := DemoPowerHw{
		cap:  power.PowerCap{
			domain:      pkg
			limit_watts: 65.0
			window_us:   10_000
			min_watts:   15.0
			max_watts:   125.0
			enforced:    true
		}
		freq: power.FrequencyPolicy{
			governor: .balanced
			min_khz:  800_000
			max_khz:  3_200_000
		}
	}
	mut ctrl := power.new_controller(power.ControllerConfig{
		domain:                  pkg
		access_mode:             .authorized_write
		required_scope:          '/power/pkg0'
		authority:               &cap_reg
		min_cap_watts:           15.0
		max_cap_watts:           125.0
		supported_governor_mask: power.governor_bit(.powersave) | power.governor_bit(.balanced)
		status_fn:               demo_power_status
		apply_cap_fn:            demo_apply_cap
		apply_freq_fn:           demo_apply_freq
		user_data:               voidptr(&hw)
		is_simulated_provider:   true
	})!
	defer {
		ctrl.destroy()
	}
	_ = ctrl.apply_power_cap(mut cap_reg, write_tok, power.PowerCap{
		domain:      pkg
		limit_watts: 45.0
		window_us:   10_000
		min_watts:   15.0
		max_watts:   125.0
		enforced:    true
	})!
	_ = ctrl.restore_power_cap(mut cap_reg, write_tok)!

	// 6. energy.schedule (carrying carbon.Region and carbon.AccountingMethod)
	slots := [
		schedule.ForecastSlot{
			start_sec:             1_700_000_000
			end_sec:               1_700_003_600
			gco2e_per_kwh:         420.0
			uncertainty_rel:       0.05
			price_per_kwh:         0.20
			has_price:             true
			available_capacity_kw: 20.0
		},
		schedule.ForecastSlot{
			start_sec:             1_700_003_600
			end_sec:               1_700_007_200
			gco2e_per_kwh:         110.0
			uncertainty_rel:       0.05
			price_per_kwh:         0.10
			has_price:             true
			available_capacity_kw: 20.0
		},
	]
	defer {
		unsafe { slots.free() }
	}
	mut fc := schedule.new_forecast(schedule.ForecastConfig{
		region:            region
		accounting_method: .location_based
		source_tag:        'demo-fc'
		issued_at:         t0
		max_age_sec:       3600
		timezone:          tsched.TimezoneSpec{
			offset_minutes: 0
			dst_policy:     .fixed_offset
		}
		slots:             slots
	})!
	defer {
		fc.destroy()
	}
	planner := schedule.new_planner(schedule.CostModel{
		carbon_weight:             1.0
		energy_cost_weight:        0.0
		deferral_penalty_per_hour: 0.0
		quality_penalty_weight:    0.0
		uncertainty_policy:        .upper_confidence_robust
	}, schedule.SchedulePolicy{
		stale_policy:      .fail_closed
		max_slots:         16
		min_savings_ratio: 0.05
		max_lp_iterations: 256
	})!
	dec := planner.choose(&ctx, schedule.FlexibleJob{
		job_id:                 1
		flexibility:            .deferrable_window
		earliest_start_sec:     1_700_000_000
		deadline_sec:           1_700_007_200
		duration_sec:           3600
		energy_kwh:             5.0
		power_kw:               5.0
		min_quality_score:      0.9
		baseline_quality_score: 0.99
		max_deferral_sec:       3600
	}, &fc, t0)!
	mut batch_jobs := []schedule.FlexibleJob{cap: 1}
	unsafe { batch_jobs.flags.set(.noslices) }
	defer {
		unsafe { batch_jobs.free() }
	}
	batch_jobs << schedule.FlexibleJob{
		job_id:                 2
		flexibility:            .interruptible_slots
		earliest_start_sec:     1_700_000_000
		deadline_sec:           1_700_007_200
		duration_sec:           3600
		energy_kwh:             5.0
		power_kw:               5.0
		min_quality_score:      0.9
		baseline_quality_score: 0.99
		max_deferral_sec:       3600
	}
	mut flow_sched := schedule.plan_batch_flow(&ctx, planner, batch_jobs, &fc, t0, schedule.BatchFlowConfig{
		max_jobs:             16
		max_subintervals:     64
		max_edges:            512
		max_augmentations:    1000
		conservation_tol_kwh: 1e-6
		optimality_check:     .primal_and_dual
	})!
	defer {
		flow_sched.destroy()
	}
	assert flow_sched.allocation_count() >= 1

	// 7. energy.grid (simulated LP dispatch + separated authorize_dispatch / run_dispatch)
	ts_sample := telemetry.new_sample(1, 1, 1, t0, units.new_quantity(2500.0, units.unit_watt())!,
		.good)!
	_ = grid.new_meter_reading(ts_sample, .positive_import_from_grid, 0.01, .good_only)!
	l_min := [5.0, 5.0]
	l_max := [5.0, 5.0]
	defer {
		unsafe {
			l_min.free()
			l_max.free()
		}
	}
	mut load0 := grid.new_load(grid.LoadConfig{
		id:           1
		kind:         .inflexible_base
		min_kw:       l_min
		max_kw:       l_max
		required_kwh: 10.0
		interval_sec: 3600
	})!
	defer {
		load0.destroy()
	}
	imp_p := [0.10, 0.40]
	exp_p := [0.05, 0.05]
	defer {
		unsafe {
			imp_p.free()
			exp_p.free()
		}
	}
	mut tariff := grid.new_tariff(grid.TariffConfig{
		version:              1
		interval_sec:         3600
		import_price_per_kwh: imp_p
		export_price_per_kwh: exp_p
	})!
	defer {
		tariff.destroy()
	}
	gen := [0.0, 0.0]
	gen_u := [0.0, 0.0]
	carb := [200.0, 200.0]
	defer {
		unsafe {
			gen.free()
			gen_u.free()
			carb.free()
		}
	}
	mut gfc := grid.new_grid_forecast(grid.GridForecastConfig{
		region:                     region
		accounting_method:          .location_based
		source_tag:                 'demo-grid-fc'
		horizon_start:              t0
		interval_sec:               3600
		generation_kw:              gen
		generation_uncertainty_rel: gen_u
		carbon_gco2e_per_kwh:       carb
		issued_at:                  t0
		max_age_sec:                3600
	})!
	defer {
		gfc.destroy()
	}
	load_refs := [&load0]
	defer {
		unsafe { load_refs.free() }
	}
	mut plan := grid.plan_dispatch(&ctx, load_refs, grid.StorageState{
		capacity_kwh:         10.0
		soc_kwh:              2.0
		min_soc_kwh:          1.0
		max_soc_kwh:          9.0
		max_charge_kw:        5.0
		max_discharge_kw:     5.0
		charge_efficiency:    0.95
		discharge_efficiency: 0.95
		soc_uncertainty_kwh:  0.1
	}, &tariff, &gfc, grid.GridConstraints{
		site_scope:                  '/grid/site0'
		max_import_kw:               20.0
		max_export_kw:               10.0
		terminal_soc_min_kwh:        2.0
		sign_convention:             .positive_import_from_grid
		carbon_price_per_kg:         0.0
		max_lp_iterations:           256
		use_conservative_generation: false
	}, t0)!
	defer {
		plan.destroy()
	}
	exec_tok := cap_reg.issue_root(capabilities.CapabilitySpec{
		scope:           '/grid/site0'
		tenant_id:       'demo'
		rights:          capabilities.right_exec
		expires_at_unix: 1_700_003_600
	})!
	mut auth := grid.new_dispatch_authority(grid.DispatchAuthorityConfig{
		site_scope:       '/grid/site0'
		authority:        &cap_reg
		max_plan_age_sec: 3600
		actuate_fn:       demo_grid_actuate
		user_data:        unsafe { nil }
	})!
	defer {
		auth.destroy()
	}
	permit := grid.authorize_dispatch(&auth, &plan, mut cap_reg, exec_tok, t0)!
	_ = grid.run_dispatch(mut auth, &plan, permit, mut cap_reg, t0)!

	// 8. energy.embedded_power (with energy.power.ThermalSensor bridge)
	mut rt_prof := realtime.new_profile('cortex-m4-sim', 'freertos-sim', .gc_none, .soft_deadline)!
	defer {
		rt_prof.destroy()
	}
	bcaps := [
		board.Capability{
			kind:  .low_power_sleep
			state: .supported
		},
		board.Capability{
			kind:  .rtc
			state: .supported
		},
	]
	defer {
		unsafe { bcaps.free() }
	}
	mut brd := board.new_board(board.BoardConfig{
		id:           'node-m4'
		revision:     'rev-a'
		arch:         'armv7e-m'
		profile:      &rt_prof
		capabilities: bcaps
	})!
	defer {
		brd.destroy()
	}
	rules := [
		embedded_power.SleepTransitionRule{
			from:                .active
			to:                  .deep_sleep
			required_capability: .rtc
			wake_sources_mask:   embedded_power.wake_source_bit(.rtc_alarm)
			entry_latency_us:    200
			exit_latency_us:     400
			typical_power_uw:    250
		},
	]
	defer {
		unsafe { rules.free() }
	}
	mut dp := embedded_power.new_device_power(embedded_power.DevicePowerConfig{
		board_ref:             &brd
		initial_mode:          .active
		transitions:           rules
		battery_available:     true
		sleep_fn:              demo_sleep_enter
		battery_fn:            demo_battery_read
		user_data:             unsafe { nil }
		clock_domain_id:       1
		is_simulated_provider: true
	})!
	defer {
		dp.destroy()
	}
	ev := dp.enter_sleep(.deep_sleep, embedded_power.wake_source_bit(.rtc_alarm))!
	bat := dp.battery()!
	_ = embedded_power.battery_thermal_sensor(bat, 1, 60.0)!

	summary := 'energy=${energy.version} sci=${sci.sci_gco2e_per_unit:.6f} chosen=${dec.chosen_start_sec} plan_cost=${plan.total_cost:.2f} wake_uj=${ev.measured_energy_uj} soc=${bat.soc_percent:.1f}'
	defer {
		unsafe { summary.free() }
	}
	println(summary)
}

fn main() {
	run_demo() or {
		errors.destroy_error(err)
		eprintln('energy basic example failed')
		exit(1)
	}
}
