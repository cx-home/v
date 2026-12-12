// vgc_small_heap_pace_test.v — https://github.com/cx-home/cx-core-code/issues/368 C2, RULING
// (DISPATCHER, DECIDE-1) 08:12 ET 12-08 (1): a lifted one-thread program's headroom is 100 % of its
// marked set while marked is under 32 MB, rising linearly to RULING 94-CARVE (b)'s 200 % at 64 MB.
// A connector walk (~14 MB marked, one allocating thread, every collection over a tenth of its
// time) rested at 2 x marked = 28 MB of headroom — 68 MB peak against Python's whole job on the
// same row — and with 1 x marked read ~14 MB less. RULING (DISPATCHER, DECIDE-1) 14:45 ET 12-08 (1),
// cx-core-code#368 / #392: the base under 32 MB is 50 % of marked, before and after an epoch
// (pcore368-w3's policy read, issuecomment-7528669440: with K1 the 50 % base puts the walker rows
// at Python's peak; 100 % read +1.1-3 MB). VGC_ONE_LIFT_BASE_PCT=100 is the base before the ruling.
// cx-core-code#368 S2'' (design-core368d, issuecomment-7542840741): the base is 25 % of marked
// before and after an epoch, with a 2 MB low clamp (vgc_headroom_floor_lo): on today's kit the
// a-std walk by name reads walker 35.31 / default 35.89 MB against Python's 36.44 at 1.08x / 1.06x
// instructions (pbm1 x5); 50 % read 38.50 / 39.14 MB.
//
// Shape (vgc_one_thread_cost_test's child): one thread holds LIVE bytes of 48-byte linked nodes and
// allocates CHURN MB of 48-byte transients with no work between them (its collections cost far
// over a tenth of its time, so the lift engages). Its collections come from VGC_GCTRACE=1.
// Bars:
//   (g) 14 MB live (under the ramp): no collection paces past max(0.25 x the live set, the 2 MB
//       low clamp) + 15 %, and the goal stays <= 1.25 x marked + 15 % — where the 200 % lift
//       paced 2 x live (28 MB), the 100 % base 1 x live (14 MB) and the 50 % base 0.5 x (7 MB).
//   (h) 14 MB live: the program still leaves the quarter (the lift engages): at most
//       churn / (0.25 x live) x 1.25 + 8 collections.
//   https://github.com/cx-home/v/issues/124 (DECIDE-1 of its judge, 04:23 ET 12-12): the shipped
//   lift's bound is the whole marked set (vgc_one_lift_half; RULING (OPERATOR) 08:02 ET 12-12 (A),
//   was half); (g) and (h) are read with
//   VGC_ONE_LIFT_HALF=0 (the #368 S2'' pacing pinned under the switch), and
//   (g') shipped: no collection past 1.0 x live + 15 %, the goal <= 2 x marked + 15 %, at most
//       churn / live x 1.25 + 8 collections.
//   (i) VGC_ONE_LIFT_PCT=200 in the environment keeps the flat 200 % (the A/B arm): the same run
//       paces past 1.5 x the live set.
//   (j) VGC_ONE_LIFT_BASE_PCT=100 (the base before RULING 14:45 (1); the A/B arm) paces past
//       0.75 x the live set and at most 1 x + 15 %.
//
// Run: ./v test bench/parallel-alloc/vgc_small_heap_pace_test.v
module main

import os

struct Node {
mut:
	next &Node = unsafe { nil }
	pad  [4]u64
}

const live_bytes = 14 * 1024 * 1024
const node_bytes = 48
const churn_mb = 1024

fn child(mb int, live int) {
	mut head := &Node(unsafe { nil })
	for i in 0 .. live / node_bytes {
		mut n := &Node{
			next: head
		}
		n.pad[0] = u64(i)
		head = n
	}
	mut sink := u64(0)
	// the transients escape through a small ring, so each is a heap allocation (a node that does
	// not escape is placed on the stack and never reaches the collector)
	mut ring := []&Node{len: 64, init: unsafe { nil }}
	for i in 0 .. i64(mb) * 1024 * 1024 / node_bytes {
		mut t := &Node{}
		t.pad[1] = u64(i)
		ring[i & 63] = t
		if ring[(i + 1) & 63] != unsafe { nil } {
			sink++
		}
	}
	mut kept := 0
	for n := head; n != unsafe { nil }; n = n.next {
		kept++
	}
	println('DONE sink=${sink} kept=${kept}')
}

struct Run {
	cycles   int
	max_kb   u64
	tail_kb  u64
	max_goal u64
	marked_m u64
}

fn run(mb int, live int, env string) Run {
	r := os.execute('VGC_SHP_CHILD=1 VGC_SHP_MB=${mb} VGC_SHP_LIVE=${live} VGC_GCTRACE=1 ${env} ${os.quoted_path(os.executable())}')
	assert r.exit_code == 0, r.output
	mut hs := []u64{}
	mut ms := []u64{}
	mut gs := []u64{}
	for l in r.output.split_into_lines() {
		if l.starts_with('[gc ') && l.contains(' headroom=') {
			hs << l.all_after(' headroom=').all_before('KB').u64()
			ms << l.all_after(' marked=').all_before('MB').u64()
			gs << l.all_after(' goal=').all_before('MB').u64()
		}
	}
	assert hs.len >= 4, 'too few collections (${hs.len}): ${r.output#[-400..]}'
	// the steady state: once marked has reached the live set (the climb's first cycles pace
	// over a smaller marked set)
	live_m := u64(live / (1024 * 1024))
	mut mx := u64(0)
	mut mg := u64(0)
	for i, h in hs {
		if ms[i] + 1 < live_m {
			continue
		}
		if h > mx {
			mx = h
		}
		if gs[i] > mg {
			mg = gs[i]
		}
	}
	mut tail := u64(0)
	for h in hs#[hs.len - (hs.len + 3) / 4..] {
		if h > tail {
			tail = h
		}
	}
	return Run{
		cycles:   hs.len
		max_kb:   mx
		tail_kb:  tail
		max_goal: mg
		marked_m: ms[ms.len - 1]
	}
}

fn test_a_small_one_thread_heap_paces_to_its_live_set() {
	if os.getenv('VGC_SHP_CHILD') != '' {
		child(os.getenv('VGC_SHP_MB').int(), os.getenv('VGC_SHP_LIVE').int())
		return
	}
	// https://github.com/cx-home/v/issues/124 (DECIDE-1 of its judge): the shipped lift's bound is
	// the whole marked set (vgc_one_lift_half; RULING (OPERATOR) 08:02 ET 12-12 (A), was half); (g) and
	// (h) read the #368 S2'' quarter with it off, (g') reads the shipped whole
	r := run(churn_mb, live_bytes, 'VGC_ONE_LIFT_HALF=0')
	live_kb := u64(live_bytes / 1024)
	mut allow_kb := live_kb / 4
	if allow_kb < 2048 {
		allow_kb = 2048
	}
	bound_g := u64(f64(allow_kb) * 1.15)
	bound_goal := u64(f64(live_bytes / (1024 * 1024)) * 1.25 * 1.15)
	bound_h := f64(churn_mb) / (f64(allow_kb) / 1024.0) * 1.25 + 8
	println('vgc_small_heap_pace: ${live_kb} KB live, ${churn_mb} MB churn: ${r.cycles} cycles, steady max headroom ${r.max_kb} KB, last quarter max ${r.tail_kb} KB, max goal ${r.max_goal} MB, marked ${r.marked_m} MB (bars: (g) <= ${bound_g} KB, goal <= ${bound_goal} MB; (h) <= ${bound_h:.0f} cycles)')
	assert r.max_kb <= bound_g, '(g) a one-thread program over ${live_kb} KB live paced ${r.max_kb} KB of headroom (bar max(0.25 x live, 2 MB) + 15 %: ${bound_g} KB)'
	assert r.max_goal <= bound_goal, '(g) its goal reached ${r.max_goal} MB (bar 1.25 x marked + 15 %: ${bound_goal} MB)'
	assert f64(r.cycles) <= bound_h, '(h) it stayed at the quarter: ${r.cycles} cycles (bar ${bound_h:.0f})'
}

// (g') https://github.com/cx-home/v/issues/124: shipped, the lifted walker shape paces at most its
// live set (+ 15 %) and its goal stays <= 2 x marked + 15 %; it leaves the quarter (at most
// churn / live x 1.25 + 8 collections).
fn test_the_shipped_lift_paces_at_most_the_live_set() {
	if os.getenv('VGC_SHP_CHILD') != '' {
		return
	}
	r := run(churn_mb, live_bytes, '')
	live_kb := u64(live_bytes / 1024)
	allow_kb := live_kb
	bound_kb := u64(f64(allow_kb) * 1.15)
	bound_goal := u64(f64(live_bytes / (1024 * 1024)) * 2.0 * 1.15)
	bound_c := f64(churn_mb) / (f64(allow_kb) / 1024.0) * 1.25 + 8
	println("vgc_small_heap_pace (g'): shipped: ${r.cycles} cycles, steady max headroom ${r.max_kb} KB, max goal ${r.max_goal} MB (bars <= ${bound_kb} KB, goal <= ${bound_goal} MB, <= ${bound_c:.0f} cycles)")
	assert r.max_kb <= bound_kb, "(g') the shipped lift paced ${r.max_kb} KB over ${live_kb} KB live (bar 1.0 x live + 15 %: ${bound_kb} KB)"
	assert r.max_goal <= bound_goal, "(g') its goal reached ${r.max_goal} MB (bar 2 x marked + 15 %: ${bound_goal} MB)"
	assert f64(r.cycles) <= bound_c, "(g') it did not take the lift: ${r.cycles} cycles (bar ${bound_c:.0f})"
}

fn test_the_flat_lift_knob_keeps_200() {
	if os.getenv('VGC_SHP_CHILD') != '' {
		return
	}
	r := run(churn_mb / 2, live_bytes, 'VGC_ONE_LIFT_PCT=200')
	live_kb := u64(live_bytes / 1024)
	println('vgc_small_heap_pace (i): VGC_ONE_LIFT_PCT=200: steady max headroom ${r.max_kb} KB over ${live_kb} KB live')
	assert r.max_kb > live_kb * 3 / 2, '(i) VGC_ONE_LIFT_PCT=200 did not keep the flat 200 % lift: ${r.max_kb} KB over ${live_kb} KB live'
}

fn test_the_base_knob_keeps_100() {
	if os.getenv('VGC_SHP_CHILD') != '' {
		return
	}
	r := run(churn_mb / 2, live_bytes, 'VGC_ONE_LIFT_BASE_PCT=100')
	live_kb := u64(live_bytes / 1024)
	println('vgc_small_heap_pace (j): VGC_ONE_LIFT_BASE_PCT=100: steady max headroom ${r.max_kb} KB over ${live_kb} KB live')
	assert r.max_kb > live_kb * 3 / 4, '(j) VGC_ONE_LIFT_BASE_PCT=100 did not keep the 100 % base: ${r.max_kb} KB over ${live_kb} KB live'
	assert r.max_kb <= u64(f64(live_kb) * 1.15), '(j) VGC_ONE_LIFT_BASE_PCT=100 paced past 1 x live + 15 %: ${r.max_kb} KB over ${live_kb} KB live'
}
