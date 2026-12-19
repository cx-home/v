// vgc_cm_bg_trigger_test.v — https://github.com/cx-home/v/issues/141 S2: the thread that
// triggers a concurrent cycle does not run its middle. Before S2, vgc_gc_start_concurrent ran
// stop 1, the middle (vgc_cm_drain joins the marker pool and waits) and stop 2 on the thread
// that won the phase CAS, so that thread's allocation call lasted the whole cycle: 6-15 ms
// at 80-120 MB marked on pbm1 (cx-platform-store#222's commits over 8.6 ms, 17 of 21). The
// middle now runs on the collector's driver thread; the triggering thread pays stop 1 and,
// at its next poll, stop 2 — as any other mutator. The driver is opt-in (VGC_CM_BG=1 or
// gc_set_cm_bg(true)); VGC_CM_BG=0 is the default.
// concurrent_barrier/cm_bg_trigger.v grows a 100 MB linked list on one thread under VGC_CM=1
// and times every allocation call; WORK=200 computes between two allocations, so the middle's
// births stay under the born bound (a bare allocation loop reaches it and waits at
// vgc_cm_throttle, as any mutator: printed, not asserted). Asserted: the longest call is under
// half the longest middle, the driver ran the cycles, and the list is whole — the grow gate's
// collections included (S2b: they ran inline as forced cycles). The VGC_CM_BG=0 run (the
// inline form) is printed beside it: its longest call holds a whole middle.
//
// Run: ./v -gc e -cc cc test bench/parallel-alloc/vgc_cm_bg_trigger_test.v
module main

import os

fn build() string {
	src := os.join_path(@DIR, 'concurrent_barrier', 'cm_bg_trigger.v')
	exe := os.join_path(os.vtmp_dir(), 'vgc_cm_bg_trigger_${os.getpid()}')
	r :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -cc cc -prod -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, r.output
	return exe
}

fn field(out string, key string) i64 {
	i := out.index(' ${key}=') or { return -1 }
	rest := out[i + key.len + 2..]
	return rest.all_before(' ').trim_space().i64()
}

fn test_the_triggering_thread_does_not_run_the_middle() {
	exe := build()
	defer {
		os.rm(exe) or {}
	}
	bare := os.execute('VGC_CM=1 VGC_CM_BG=1 WORK=0 ${os.quoted_path(exe)}')
	println('WORK=0: ${bare.output.trim_space()}')
	off := os.execute('VGC_CM=1 VGC_CM_BG=0 WORK=200 ${os.quoted_path(exe)}')
	println('VGC_CM_BG=0: ${off.output.trim_space()}')
	assert off.exit_code == 0, off.output
	for k in 0 .. 3 {
		r := os.execute('VGC_CM=1 VGC_CM_BG=1 WORK=200 ${os.quoted_path(exe)}')
		println('run ${k}: ${r.output.trim_space()}')
		assert r.exit_code == 0, r.output
		assert r.output.contains(' sum_ok=true'), r.output
		max_call := field(r.output, 'max_call_us')
		max_mid := field(r.output, 'max_middle_us')
		// a middle long enough to tell the two forms apart
		assert max_mid >= 4000, r.output
		assert max_call * 2 < max_mid, 'the triggering thread held a middle: ${r.output}'
		assert field(r.output, 'bg_cycles') > 0, r.output
	}
}
