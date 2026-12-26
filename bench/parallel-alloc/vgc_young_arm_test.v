// vgc_young_arm_test.v — https://github.com/cx-home/v/issues/155 slice 2: with no knob in the
// environment a full cycle's end arms the young regime for a server's heap, and for no other (the doc
// at vgc_young_auto in vlib/builtin/vgc_d_vgc.c.v). young/arm_shape.v is that heap: 4 threads that
// answer requests beside 27 that wait.
//
// Run: ./v -gc e -cc cc test bench/parallel-alloc/vgc_young_arm_test.v
module main

import os

fn build(extra string) string {
	src := os.join_path(@DIR, 'young', 'arm_shape.v')
	exe := os.join_path(os.vtmp_dir(),
		'vgc_young_arm_${os.getpid()}${extra.replace(' ', '_').replace('-', '')}')
	r :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -cc cc -enable-globals ${extra} -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, r.output
	return exe
}

struct Row {
	line    string
	bad     int
	minors  int
	missed  int
	mode    int
	arms    int
	disarms int
	tail    int
	hr_arm  int // KB: the headroom at the last arming stop, and what the last disarming stop left
	hr_left int
	peak_kb int
}

fn field(line string, name string) int {
	return line.all_after(' ${name}=').all_before(' ').int()
}

// run runs exe with the VGC_ knobs of env alone, at trace level 1 for the committed peak
fn run(exe string, env string) Row {
	r :=
		os.execute('env -u VGC_YOUNG -u VGC_YOUNG_LIVE_MB -u VGC_YOUNG_MINORS VGC_GCTRACE=1 ${env} ${os.quoted_path(exe)}')
	assert r.exit_code == 0, '${env}: ${r.output#[-2000..]}'
	lines := r.output.split_into_lines()
	done := lines.filter(it.starts_with('done t='))
	assert done.len == 1, '${env}: ${r.output#[-2000..]}'
	mut peak := 0
	for l in lines.filter(it.contains('] marked=')) {
		kb := l.all_after(' goal=').all_before('MB').int() * 1024 +
			l.all_after(' pool=').all_before('KB').int()
		if kb > peak {
			peak = kb
		}
	}
	d := done[0]
	eprintln('ARM ${env}: ${d} goal_and_pool_peak=${peak}KB')
	return Row{
		line:    d
		bad:     field(d, 'bad')
		minors:  field(d, 'minors')
		missed:  field(d, 'missed')
		mode:    field(d, 'mode')
		arms:    field(d, 'arms')
		disarms: field(d, 'disarms')
		tail:    field(d, 'tail_calls')
		hr_arm:  field(d, 'hr_arm')
		hr_left: field(d, 'hr_left')
		peak_kb: peak
	}
}

fn test_a_servers_heap_arms_the_regime_and_other_heaps_do_not() {
	exe := build('')
	defer {
		os.rm(exe) or {}
	}
	off := run(exe, 'VGC_YOUNG=0')
	assert off.mode == 0 && off.minors == 0 && off.arms == 0, off.line
	// four threads and one thread that answer beside a waiting pool: the door at 100 clients and at
	// 1. One allocating thread's headroom is a quarter of the marked set under 32 MB, so its heap
	// takes the shape past that (WARM_MB=48).
	for t in ['T=4', 'T=1 REQS=1500 WARM_MB=48'] {
		on := run(exe, t)
		assert on.bad == 0, on.line
		assert on.arms == 1 && on.disarms == 0 && on.minors >= 8, on.line
	}
	// every live thread allocates: the parallel program's shape stays as built
	busy := run(exe, 'T=8 PARK=0')
	assert busy.bad == 0 && busy.mode == 0 && busy.minors == 0, busy.line
	// one thread's heap under 32 MB: little stands over the marked set
	lean := run(exe, 'T=1 REQS=1500')
	assert lean.bad == 0 && lean.mode == 0 && lean.minors == 0, lean.line
	// under 16 MB marked
	small := run(exe, 'WARM_MB=2 REQS=2000')
	assert small.bad == 0 && small.mode == 0 && small.minors == 0, small.line
}

fn test_the_rule_disarms_when_the_minors_promote_what_they_read() {
	exe := build('')
	defer {
		os.rm(exe) or {}
	}
	r := run(exe, 'T=8 PARK=40 REQS=8000 KEEP_FROM=500')
	assert r.bad == 0, r.line
	assert r.arms >= 1 && r.disarms >= 1, r.line
	// the headroom the minors' stops climbed to goes back with the regime (-d
	// vgc_young_keep_headroom, the teeth build: 8 MB at the arming stop, 128 left)
	assert r.hr_arm > 0 && r.hr_left <= r.hr_arm, r.line
}

// Leaving is free: after the disarm the mode goes off, and the stores of the requests that follow
// call the barrier exactly as often as in a process that never armed. VGC_CM=0: every store under a
// concurrent mark calls it, and how long those marks run is the box's load (as built, 17.3 to 18.4
// million calls), not the regime's. A process that kept the mode reads 4 % fewer, one still armed 0.3 %.
fn test_a_process_that_left_the_regime_pays_no_barrier() {
	exe := build('-d vgc_wb_count')
	defer {
		os.rm(exe) or {}
	}
	env := 'VGC_CM=0 REQS=8000 KEEP_FROM=1000 TAIL=1500'
	built := run(exe, 'VGC_YOUNG=0 ${env}')
	left := run(exe, env)
	assert left.disarms >= 1 && left.mode == 0 && left.bad == 0, left.line
	assert built.tail > 0 && left.tail == built.tail, '${left.line} against ${built.line}'
}

// The births a stop finds in flight: -d vgc_young_born_spin holds each in the alloc-black hook, so
// the arming stops land inside them; VGC_CM=1 makes every full cycle a concurrent one, whose middle
// is where the hook runs. In two stops no minor misses an object.
fn test_no_minor_misses_a_birth_in_flight_across_the_arming_stops() {
	exe := build('-d vgc_cm_verify -d vgc_young_born_spin')
	defer {
		os.rm(exe) or {}
	}
	r := run(exe, 'VGC_CM=1 RING=30000 WARM_MB=12 REQS=600')
	assert r.arms >= 1 && r.minors > 0, r.line
	assert r.missed == 0 && r.bad == 0, r.line
}

// Objects born permanent before the regime was armed (vgc_pborn_alloc makes none under it): a fresh
// leaf is stored into one of them by every request.
fn test_no_minor_misses_what_a_body_born_permanent_before_the_arming_holds() {
	exe := build('-d vgc_cm_verify')
	defer {
		os.rm(exe) or {}
	}
	for env in ['VGC_CM=0', 'VGC_CM=1'] {
		r := run(exe, '${env} PBORN=20000 REQS=1500')
		assert r.arms >= 1 && r.minors > 0, r.line
		assert r.missed == 0 && r.bad == 0, r.line
	}
}
