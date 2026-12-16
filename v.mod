Module {
	name: 'energy'
	description: 'Explicit-policy V energy library: normalized joule/watt metering with wrap and non-overlapping domain scopes, quality-equivalent energy benchmarking, cooperative energy budgets, GSF SCI carbon accounting, capability-gated power/DVFS/thermal control, carbon-aware scheduling, LP grid dispatch simulation, and board-capability-gated embedded power management'
	version: '0.3.0'
	license: 'MIT'
	author: 'Lukasz Radkiewicz'
	repo_url: 'https://github.com/radoxv/energy'
	repo_branch: 'main'
	dependencies: [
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
