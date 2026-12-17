// vgc_many_fast_threads_test.v — https://github.com/cx-home/v/issues/136: 28 threads that
// start after a one-thread phase and each allocate small objects fast must not stay at the
// collector's one-thread headroom (256 KB) and on each class's one shared span.
//
// The three rules of cx-examples#249 (the 4 KB publish for threads no stop counted, the lift
// refused for many uncounted threads, every class on its shared span) read the threads that
// allocated 64 KB between two stops. At 256 KB of headroom 28 threads get ~9 KB each between two
// stops, so none is counted, the headroom cannot rise and every allocation takes one lock:
// cx sql-roundtrips at 28 workers ran 2,667-2,714 collections, every one at 256 KB, 2.9 s where
// a run that escaped took 0.17 s (26 of 88 runs, pbm1 18 cores). The collector now reads such
// threads by the objects they carve from the shared spans a millisecond, or by expensive
// collections in a row (the many-fast state, vgc_many_fast_min doc), and then allows the lift
// and gives the threads their own spans.
//
// many_fast/fast.v runs the shape. Graded from its VGC_GCTRACE=1 lines after the workers start:
//   - at most 24 collections at the 256 KB headroom (the head: 500 or more);
//   - the 28 threads' CPU cycles per allocation at most 2.1x one thread's (THREADS=1, the same
//     fixture; 28 cpus or more).
// Built without -prod, so it runs where a -prod test build is not allowed.
// VGC_MANY_FAST_MIN=0 is the head: the same run reads the stall again.
module main

import os
import runtime

const threads = 28
const allocs = 1000000

fn build() string {
	src := os.join_path(@DIR, 'many_fast', 'fast.v')
	exe := os.join_path(os.vtmp_dir(), 'vgc_many_fast_${os.getpid()}')
	r :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -cc cc -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, r.output
	return exe
}

fn field(line string, key string) f64 {
	return line.all_after(' ${key}=').all_before(' ').f64()
}

// the collections after the workers' start, and those of them at the one-thread headroom
fn at_clamp(out string) (int, int) {
	mut after := false
	mut n := 0
	mut low := 0
	for line in out.split_into_lines() {
		if line.starts_with('fast: workers start') {
			after = true
			continue
		}
		if !after || !line.starts_with('[gc ') || !line.contains(' headroom=') {
			continue
		}
		n++
		if line.all_after(' headroom=').all_before('KB').int() <= 257 {
			low++
		}
	}
	return n, low
}

fn run(exe string, env string, k int) (int, int, f64) {
	r :=
		os.execute('${env} VGC_GCTRACE=1 THREADS=${k} ALLOCS=${allocs} ${os.quoted_path(exe)} 2>&1')
	assert r.exit_code == 0, r.output
	n, low := at_clamp(r.output)
	res := r.output.split_into_lines().filter(it.starts_with('fast threads='))
	assert res.len == 1, r.output
	println('${env} collections after the start ${n}, at 256 KB ${low}: ${res[0]}')
	return n, low, field(res[0], 'cyc/alloc')
}

fn test_many_fast_threads_leave_the_one_thread_headroom() {
	exe := build()
	defer {
		os.rm(exe) or {}
	}
	if runtime.nr_cpus() < 8 {
		println('${runtime.nr_cpus()} cpus < 8: the rules under test need eight running threads; the run is checked, not the counts')
		run(exe, '', threads)
		return
	}
	mut worst := 0
	mut ratios := []f64{}
	for _ in 0 .. 5 {
		_, _, t1 := run(exe, '', 1)
		_, low, tk := run(exe, '', threads)
		if low > worst {
			worst = low
		}
		if t1 > 0 {
			ratios << tk / t1
		}
	}
	assert worst <= 24, 'collections at the 256 KB headroom after 28 threads start: ${worst} in the worst of 5 runs (bar 24)'
	if ratios.len == 5 && runtime.nr_cpus() >= threads {
		ratios.sort()
		println('28 threads / 1 thread, CPU cycles per allocation: median ${ratios[2]:.2f}, worst ${ratios[4]:.2f} (bar 2.1)')
		assert ratios[4] <= 2.1
	} else {
		println('${runtime.nr_cpus()} cpus < ${threads} or no cycle counter: the counts are graded, not the CPU ratio')
	}
}

fn test_the_switch_restores_the_head() {
	// the head's rule under the switch: the stall is the control that the first test reads it.
	// The head does not stall alike in every run (pbm1, 18 cores: 2,047-2,050 collections at
	// 256 KB in 6 of 6; dev2, 28 cores: 183 / 27 / 89), so the worst of five is read against
	// twice the first test's bar
	if runtime.nr_cpus() < 8 {
		return
	}
	exe := build()
	defer {
		os.rm(exe) or {}
	}
	mut low := 0
	for _ in 0 .. 5 {
		_, l, _ := run(exe, 'VGC_MANY_FAST_MIN=0', threads)
		if l > low {
			low = l
		}
	}
	assert low >= 48, 'with VGC_MANY_FAST_MIN=0 the run was expected at the 256 KB headroom (the head): ${low} collections there in the worst of five runs'
}
