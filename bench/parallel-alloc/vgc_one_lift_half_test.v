// vgc_one_lift_half_test.v — the one-thread lift's bound is the WHOLE marked set (RULING (OPERATOR)
// 08:02 ET 12-12 (A), DESIGN design-vgc-e 08:03; it was half the marked set)
// (https://github.com/cx-home/v/issues/124, DECIDE-1 of its judge; the one-thread lift of
// https://github.com/cx-home/cx-core-code/issues/417 with its bound restated).
//
// One allocating thread paces at the quarter (vgc_one_thread_term: 25 % of the marked set). The
// lift that exists (https://github.com/cx-home/v/issues/94: two readings in a row over the band's
// tenth) had a bound of 25 % of marked under 32 MB marked (vgc_one_lift_pct_at's ramp base), the
// quarter it lifts from, so it did nothing there: 124's walk by name (10 MB marked, collections
// 12.6 % of its time at the quarter) ran 38 collections a 500 pages at a 2.7 MB headroom. Its bound
// is now the whole marked set (it was half: the headroom VGC_ONE_THREAD_PCT=50 gives, the walk read 6.1 %),
// shipped on; VGC_ONE_LIFT_HALF=0 is the bound as before. The trigger and the release are the
// lift's own: two readings over a tenth lift, a reading under a fiftieth (or two quarter-equivalent
// readings under a tenth) end it.
//
// Shape (vgc_one_thread_cost_test's child): a 12 MB live set of 48-byte linked nodes (a mark of
// pointers) and churn_mb of 48-byte transients (`work` ms slept a 256 KB of them);
// the headroom and marked set of each collection are read from the VGC_GCTRACE=1 lines.
//   (a) work 0 (its collections cost far over a tenth of its time): the last quarter of its
//       collections paces at the whole marked set — median headroom at least 3/4 of marked (the
//       quarter reads 1/4, the half 1/2) and none over the marked set + 15 %.
//   (b) VGC_ONE_LIFT_HALF=0: the same program stays at the quarter (median at most 5/16).
//   (c) a mutator whose collections cost under a tenth of its time at the whole's
//       quarter-equivalent reading (a 50 ms sleep a 256 KB of churn, one marker) leaves the lift
//       its live-set build took (the build's collections are over a tenth) and paces its last
//       quarter at the quarter: at most 5/16 of marked. One marker (VGC_MARK_WORKERS=1): on
//       several, the pacer reads the mark as the markers' summed time (vgc_pace_one_cost,
//       https://github.com/cx-home/cx-core-code/issues/324) — on dev1 ~400 ms a 12 MB cycle
//       against ~50 ms of the collector's CPU, over a tenth even of a 1.4 s sleeping interval, so
//       that program stays lifted as the lift is written. Under-a-fiftieth's release is case 7
//       of vgc_one_lift_half_selftest.
// Counts and sizes only: an untimed box reads them.
//
// Run: ./v test bench/parallel-alloc/vgc_one_lift_half_test.v
module main

import os
import time

struct HNode {
mut:
	next &HNode = unsafe { nil }
	pad  [4]u64
}

const h_live_bytes = 12 * 1024 * 1024
const h_node_bytes = 48
const h_churn_mb = 512
const h_heavy_work = 50 // ms slept a 256 KB of churn
const h_heavy_churn_mb = 32

fn h_child(work int, mb int) {
	mut head := &HNode(unsafe { nil })
	for i in 0 .. h_live_bytes / h_node_bytes {
		mut n := &HNode{
			next: head
		}
		n.pad[0] = u64(i)
		head = n
	}
	mut sink := u64(0)
	mut x := u64(1)
	for i in 0 .. i64(mb) * 1024 * 1024 / h_node_bytes {
		mut t := &HNode{}
		t.pad[1] = u64(i)
		if work > 0 && i % (256 * 1024 / h_node_bytes) == 0 {
			time.sleep(time.Duration(work) * time.millisecond)
		}
		x = x * 6364136223846793005 + 1442695040888963407
		sink += (t.pad[1] ^ x) & 1
	}
	mut kept := 0
	for n := head; n != unsafe { nil }; n = n.next {
		kept++
	}
	println('DONE sink=${sink} kept=${kept}')
}

struct HRun {
	cycles    int
	tail_med  u64 // KB, the last quarter's median headroom
	tail_max  u64 // KB
	marked_kb u64 // the last quarter's median marked set
}

fn h_run(work int, mb int, env string) HRun {
	r := os.execute('VGC_HALF_CHILD=${work} VGC_HALF_MB=${mb} VGC_GCTRACE=1 ${env} ${os.quoted_path(os.executable())}')
	assert r.exit_code == 0, r.output#[-600..]
	mut hs := []u64{}
	mut ms := []u64{}
	for l in r.output.split_into_lines() {
		if l.starts_with('[gc ') && l.contains(' headroom=') {
			hs << l.all_after(' headroom=').all_before('KB').u64()
			ms << l.all_after(' marked=').all_before('MB').u64() * 1024
		}
	}
	assert hs.len >= 8, 'too few collections (${hs.len}): ${r.output#[-400..]}'
	from := hs.len - (hs.len + 3) / 4
	mut th := hs#[from..]
	mut tm := ms#[from..]
	th.sort()
	tm.sort()
	return HRun{hs.len, th[th.len / 2], th[th.len - 1], tm[tm.len / 2]}
}

fn test_one_lift_half() {
	if c := os.getenv_opt('VGC_HALF_CHILD') {
		h_child(c.int(), os.getenv('VGC_HALF_MB').int())
		return
	}
	on := h_run(0, h_churn_mb, '')
	off := h_run(0, h_churn_mb, 'VGC_ONE_LIFT_HALF=0')
	cheap := h_run(h_heavy_work, h_heavy_churn_mb, 'VGC_MARK_WORKERS=1')
	println('vgc_one_lift_half: work 0 shipped ${on.cycles} cycles, last quarter median headroom ${on.tail_med} KB (max ${on.tail_max} KB) over ${on.marked_kb} KB marked; VGC_ONE_LIFT_HALF=0 ${off.cycles} cycles, median ${off.tail_med} KB over ${off.marked_kb} KB; sleeping ${cheap.cycles} cycles, max ${cheap.tail_max} KB over ${cheap.marked_kb} KB')
	assert on.marked_kb >= 8 * 1024, 'the live set read ${on.marked_kb} KB marked'
	assert on.tail_med * 4 >= on.marked_kb * 3, '(a) a one-thread mutator whose collections cost over a tenth of its time paced at ${on.tail_med} KB over ${on.marked_kb} KB marked: not lifted to the whole marked set'
	assert on.tail_max * 100 <= on.marked_kb * 115, '(a) the lift paced ${on.tail_max} KB over ${on.marked_kb} KB marked: past the marked set + 15 %'
	assert off.tail_med * 16 <= off.marked_kb * 5, '(b) VGC_ONE_LIFT_HALF=0 paced at ${off.tail_med} KB over ${off.marked_kb} KB marked: not the quarter'
	assert cheap.cycles >= 8, 'the cheap program collected only ${cheap.cycles} times'
	assert cheap.tail_max * 16 <= cheap.marked_kb * 5, '(c) a mutator whose collections cost under a tenth at the whole paced at ${cheap.tail_max} KB over ${cheap.marked_kb} KB marked: left the quarter'
}
