module main

import base.clock
import base.errors
import drift_v
import energy
import energy.carbon
import x.json2

fn make_carbon_ts(sec i64, nsec int) !clock.Timestamp {
	return clock.new_timestamp(sec, nsec, 0, .utc_z, 9, .manual)
}

fn make_carbon_intensity(gco2e f64, reg string, method carbon.AccountingMethod, obs_sec i64, obs_nsec int, max_age i64) !carbon.Intensity {
	t0 := make_carbon_ts(1700000000, 0)!
	t1 := make_carbon_ts(1700003600, 0)!
	win := carbon.new_time_window(t0, t1)!
	obs := make_carbon_ts(obs_sec, obs_nsec)!
	return carbon.new_intensity(carbon.IntensityConfig{
		gco2e_per_kwh:   gco2e
		uncertainty_rel: 0.1
		region:          carbon.Region{
			code:          reg
			boundary_kind: .grid_zone
		}
		window:          win
		method:          method
		source_tag:      'drift-grid'
		max_age_sec:     max_age
		observed_at:     obs
	})
}

fn run_carbon_case(mut ctx drift_v.DriftContext, case_id string) ! {
	op := ctx.when_str(case_id, 'operation')!
	mut ok := true
	mut err_code := ''
	mut category := ''
	mut status := ''
	mut int_out := i64(0)
	mut int_sec := i64(0)
	mut float_out := 0.0
	mut float_sec := 0.0
	mut bool_out := false
	mut bool_sec := false
	mut text_out := ''
	observed_writes := []string{}

	match op {
		'carbon_unset_method' {
			t0 := make_carbon_ts(1700000000, 0)!
			t1 := make_carbon_ts(1700003600, 0)!
			win := carbon.new_time_window(t0, t1)!
			if _ := carbon.new_intensity(carbon.IntensityConfig{
				gco2e_per_kwh:   250.0
				uncertainty_rel: 0.05
				region:          carbon.Region{
					code:          'US-CAL'
					boundary_kind: .grid_zone
				}
				window:          win
				method:          .unset
				source_tag:      'drift-grid'
				max_age_sec:     300
				observed_at:     t0
			}) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'carbon_operational_basic' {
			kwh_val := ctx.when_any(case_id, 'float_input')!.f64()
			inten_val := ctx.when_any(case_id, 'float_secondary')!.f64()
			usage := energy.energy_from_kwh(kwh_val)!
			inten := make_carbon_intensity(inten_val, 'US-CAL', .location_based, 1700000000,
				0, 600)!
			as_of := make_carbon_ts(1700000100, 0)!
			res := carbon.compute_operational(usage, inten, as_of, .require_fresh)!
			float_out = res.gco2e
			bool_out = res.lower_gco2e <= res.gco2e && res.gco2e <= res.upper_gco2e
				&& res.method == .location_based
		}
		'carbon_operational_stale' {
			usage := energy.energy_from_kwh(2.0)!
			inten := make_carbon_intensity(300.0, 'US-CAL', .location_based, 1700000000,
				0, 60)!
			as_of := make_carbon_ts(1700000060, 1)!
			if _ := carbon.compute_operational(usage, inten, as_of, .require_fresh) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'carbon_operational_future' {
			usage := energy.energy_from_kwh(2.0)!
			inten := make_carbon_intensity(300.0, 'US-CAL', .location_based, 1700000100,
				0, 60)!
			as_of := make_carbon_ts(1700000099, 999_999_999)!
			if _ := carbon.compute_operational(usage, inten, as_of, .allow_stale) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'carbon_embodied_separate_methods' {
			a_ts := carbon.compute_embodied(carbon.EmbodiedSpec{
				total_embodied_gco2e:    100000.0
				expected_lifespan_sec:   1000.0
				active_duration_sec:     5.0
				reserved_resource_share: 1.0
				method:                  .time_share
				assumptions_tag:         'ts-only'
			})!
			a_rs := carbon.compute_embodied(carbon.EmbodiedSpec{
				total_embodied_gco2e:    100000.0
				expected_lifespan_sec:   0.0
				active_duration_sec:     0.0
				reserved_resource_share: 0.25
				method:                  .resource_share
				assumptions_tag:         'rs-only'
			})!
			float_out = a_ts.gco2e
			float_sec = a_rs.gco2e
		}
		'carbon_embodied_combined' {
			te := ctx.when_any(case_id, 'float_input')!.f64()
			a := carbon.compute_embodied(carbon.EmbodiedSpec{
				total_embodied_gco2e:    te
				expected_lifespan_sec:   1000.0
				active_duration_sec:     5.0
				reserved_resource_share: 0.5
				method:                  .time_and_resource_share
				assumptions_tag:         'combined'
			})!
			float_out = a.gco2e
		}
		'carbon_embodied_over_lifespan' {
			if _ := carbon.compute_embodied(carbon.EmbodiedSpec{
				total_embodied_gco2e:    100000.0
				expected_lifespan_sec:   1000.0
				active_duration_sec:     1001.0
				reserved_resource_share: 1.0
				method:                  .time_share
				assumptions_tag:         'over-el'
			}) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'carbon_sci_combined' {
			usage := energy.energy_from_kwh(2.0)!
			inten := make_carbon_intensity(300.0, 'US-CAL', .location_based, 1700000000,
				0, 600)!
			as_of := make_carbon_ts(1700000100, 0)!
			emb := carbon.EmbodiedSpec{
				total_embodied_gco2e:    100000.0
				expected_lifespan_sec:   1000.0
				active_duration_sec:     5.0
				reserved_resource_share: 0.5
				method:                  .time_and_resource_share
				assumptions_tag:         'sci-node'
			}
			cfg := carbon.SciConfig{
				functional_unit_count: 100.0
				functional_unit_label: 'requests'
				freshness_policy:      .require_fresh
			}
			rep := carbon.compute_sci(usage, inten, emb, as_of, cfg)!
			float_out = rep.sci_gco2e_per_unit
			bool_out = rep.is_audited_ghg_inventory
		}
		'carbon_sci_zero_denominator' {
			fu := ctx.when_any(case_id, 'float_input')!.f64()
			usage := energy.energy_from_kwh(2.0)!
			inten := make_carbon_intensity(300.0, 'US-CAL', .location_based, 1700000000,
				0, 600)!
			as_of := make_carbon_ts(1700000100, 0)!
			cfg := carbon.SciConfig{
				functional_unit_count: fu
				functional_unit_label: 'requests'
				freshness_policy:      .require_fresh
			}
			if _ := carbon.compute_sci(usage, inten, none, as_of, cfg) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'carbon_window_inverted' {
			t0 := make_carbon_ts(1700003600, 0)!
			t1 := make_carbon_ts(1700000000, 0)!
			if _ := carbon.new_time_window(t0, t1) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'carbon_aggregate_same_region' {
			s1 := make_carbon_intensity(100.0, 'DE', .location_based, 1700000000, 0, 300)!
			s2 := make_carbon_intensity(200.0, 'DE', .location_based, 1700000100, 0, 300)!
			s3 := make_carbon_intensity(300.0, 'DE', .location_based, 1700000200, 0, 300)!
			mut samples := []carbon.Intensity{cap: 3}
			unsafe { samples.flags.set(.noslices) }
			defer {
				unsafe { samples.free() }
			}
			samples << s1
			samples << s2
			samples << s3
			st := carbon.aggregate_intensities(samples)!
			int_out = i64(st.count)
			float_out = st.mean_gco2e_per_kwh
		}
		'carbon_aggregate_region_mismatch' {
			s1 := make_carbon_intensity(100.0, 'DE', .location_based, 1700000000, 0, 300)!
			s2 := make_carbon_intensity(200.0, 'FR', .location_based, 1700000100, 0, 300)!
			mut samples := []carbon.Intensity{cap: 2}
			unsafe { samples.flags.set(.noslices) }
			defer {
				unsafe { samples.free() }
			}
			samples << s1
			samples << s2
			if _ := carbon.aggregate_intensities(samples) {
				ok = true
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		else {
			return error('unsupported operation: ${op}')
		}
	}

	mut obs_map := map[string]json2.Any{}
	obs_map['ok'] = json2.Any(ok)
	obs_map['error_code'] = json2.Any(err_code)
	obs_map['category'] = json2.Any(category)
	obs_map['status'] = json2.Any(status)
	obs_map['int_output'] = json2.Any(int_out)
	obs_map['int_secondary'] = json2.Any(int_sec)
	obs_map['float_output'] = json2.Any(float_out)
	obs_map['float_secondary'] = json2.Any(float_sec)
	obs_map['bool_output'] = json2.Any(bool_out)
	obs_map['bool_secondary'] = json2.Any(bool_sec)
	obs_map['text_output'] = json2.Any(text_out)
	obs := json2.Any(obs_map).json_str()
	defer {
		unsafe {
			obs.free()
			if err_code != '' {
				err_code.free()
			}
			if text_out != '' {
				text_out.free()
			}
		}
	}
	ctx.check_projection(case_id, obs)!
	if !ctx.in_mutation {
		payload := json2.decode[json2.Any](obs)!
		ctx.record_observation_with_writes(case_id, payload, observed_writes)
	}
}

fn test_energy_carbon_contract() ! {
	cases := [
		'carbon-unset-accounting-method-fails-closed',
		'operational-emissions-kwh-times-intensity',
		'operational-stale-intensity-rejected',
		'operational-future-dated-intensity-rejected',
		'embodied-time-share-and-resource-share-methods',
		'embodied-time-and-resource-share-allocation',
		'embodied-duration-exceeding-lifespan-rejected',
		'sci-report-combines-operational-and-embodied',
		'sci-zero-functional-unit-rejected',
		'time-window-inverted-or-invalid-rejected',
		'intensity-aggregate-moments-same-region',
		'intensity-aggregate-region-mismatch-rejected',
	]
	outcome := drift_v.run_drift_case(drift_v.RunOptions{
		contract: 'energy-carbon'
		test:     'tools.drift.tests.energy_carbon_drift_test#test_energy_carbon_contract'
		cases:    cases
	}, fn (mut ctx drift_v.DriftContext) ! {
		for cid in ctx.cases {
			run_carbon_case(mut ctx, cid)!
		}
	})!
	assert outcome == 'passed'
}
