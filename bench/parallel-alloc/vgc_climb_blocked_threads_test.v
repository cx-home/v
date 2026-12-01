// vgc_climb_blocked_threads_test.v — allocating threads past the core count that are
// ASLEEP do not take the headroom to its ceiling on one expensive reading
// (https://github.com/cx-home/v/issues/101).
//
// Past the core count an expensive cycle lifts the headroom straight to the cycle's
// ceiling (https://github.com/cx-home/cx-private/issues/2040, vgc_headroom_climb_test.v):
// the stops of threads that queue for a core are the wall there. cx's journal row at 64
// writers (https://github.com/cx-home/cx-private/issues/2037 W1) has 64 allocating
// threads on 28 cores that each wait on a device flush — 1-3 cores' worth of CPU — and
// one burst on one thread (two collections 12 ms apart) took its headroom 8 -> 86 MB over
// a 10 MB marked set; the threads carved into it and peak RSS went 89-118 -> 128-229 MB.
// Bars:
//   - white-box (vgc_climb_selftest): the jump needs the program to have kept at least a
//     quarter of the cores busy over the mutator interval the reading covers; an unread process
//     clock or VGC_CLIMB_BUSY=0 leaves the thread count alone to decide, as before;
//   - a run: 2 x cores + 8 threads that sleep between small allocations, one thread that
//     allocates in bursts over a ~10 MB live set — the headroom stays within two doublings
//     of its 8 MB floor (VGC_GCTRACE's headroom=), where the same run under VGC_CLIMB_BUSY=0
//     reads the ceiling (8 x the marked set).
//
// Run: ./v test bench/parallel-alloc/vgc_climb_blocked_threads_test.v
module main

import os
import runtime
import time

const b_live_bytes = 10 * 1024 * 1024
const b_block_bytes = 512
const b_run_ms = 1600

fn sleeper(id int, until i64) u64 {
	mut acc := u64(id)
	for time.sys_mono_now() < until {
		// a few KB a wake-up, as a writer's append
		for k in 0 .. 4 {
			b := []u8{len: 1024, init: u8(index + k)}
			acc += u64(b[17])
		}
		time.sleep(2 * time.millisecond)
	}
	return acc
}

fn burst(bytes int) u64 {
	mut acc := u64(0)
	mut perm := []int{len: 12, init: index}
	for i in 0 .. bytes / 96 {
		mut next := perm.clone()
		k := i % 11 + 1
		t := next[0]
		next[0] = next[k]
		next[k] = t
		acc += u64(next[0] ^ next[11])
		perm = unsafe { next }
	}
	return acc
}

fn child() {
	// ~10 MB live in 512-byte blocks: a marked set a collection walks in about a millisecond
	mut live := [][]u64{cap: b_live_bytes / b_block_bytes}
	for i in 0 .. b_live_bytes / b_block_bytes {
		live << []u64{len: b_block_bytes / 8, init: u64(index + i)}
	}
	gc_collect()
	mut threads := 2 * runtime.nr_cpus() + 8
	if threads > 128 {
		threads = 128
	}
	until := time.sys_mono_now() + i64(b_run_ms) * 1_000_000
	mut hs := []thread u64{cap: threads}
	for t in 0 .. threads {
		hs << spawn sleeper(t, until)
	}
	mut acc := u64(0)
	for time.sys_mono_now() < until {
		// a burst: two or three collections a few ms apart, then quiet
		acc += burst(20 * 1024 * 1024)
		time.sleep(150 * time.millisecond)
	}
	for h in hs {
		acc += h.wait()
	}
	mut kept := u64(0)
	for blk in live {
		kept += blk[1] & 1
	}
	println('CHILD threads=${threads} kept=${kept} acc=${acc}')
}

// the largest headroom= a VGC_GCTRACE=1 run printed, in KB, and its cycle count
fn max_headroom_kb(out string) (int, int) {
	mut mx := 0
	mut n := 0
	for line in out.split_into_lines() {
		i := line.index('headroom=') or { continue }
		if !line.contains('[gc ') {
			continue
		}
		v := line[i + 9..].all_before('KB').int()
		n++
		if v > mx {
			mx = v
		}
	}
	return mx, n
}

fn test_the_jump_asks_that_the_program_kept_a_quarter_of_the_cores_busy() {
	rc := vgc_climb_selftest()
	assert rc == 0, 'vgc_climb_selftest check ${rc}'
}

fn test_sleeping_threads_past_the_core_count_do_not_jump_to_the_ceiling() {
	if os.getenv('VGC_CBT_CHILD') == '1' {
		child()
		return
	}
	if runtime.nr_cpus() < 4 {
		eprintln('under four cores the jump never applies: nothing to read')
		return
	}
	exe := os.executable()
	run := 'VGC_CBT_CHILD=1 VGC_GCTRACE=1 ${os.quoted_path(exe)}'
	r := os.execute(run)
	assert r.exit_code == 0, r.output
	hr, cycles := max_headroom_kb(r.output)
	head := os.execute('VGC_CLIMB_BUSY=0 ' + run)
	assert head.exit_code == 0, head.output
	hr_head, cycles_head := max_headroom_kb(head.output)
	println('MAX_HEADROOM_KB=${hr} cycles=${cycles} (VGC_CLIMB_BUSY=0: ${hr_head} KB, ${cycles_head} cycles)')
	assert cycles >= 6, 'only ${cycles} collections: the run did not exercise the pacer'
	// two doublings of the 8 MB floor, and room for the trace's rounding
	assert hr <= 33 * 1024, 'the headroom reached ${hr} KB over a ~10 MB live set with the threads past the core count asleep'
}
