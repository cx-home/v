// vgc_pace_blocked_mutators_test.v — allocating threads that are BLOCKED most of the wall
// do not double the headroom or lift the per-thread floor's cap on an expensive reading
// (https://github.com/cx-home/cx-private/issues/2037, DESIGN-2037 slice M3).
//
// cx's W2 row (64 writers on one store, each waiting on its commit ~90 % of the wall)
// holds a 90-186 MB marked set and the pacer kept 2-4x that on top: footprint 1,315 MB,
// 688 MB with VGC_HEADROOM_PER_THREAD=0 at the same ops. Each stop finds the 64 writers
// blocked (1-3 cores' worth of CPU on 28), the cycle's CPU against the short interval
// between two cycles reads expensive, the headroom doubles and the per-thread floor's cap
// (4 x marked, cx-private#1910) lifts, so the next goal is the per-thread floor x 64 under
// the flat cap's x10 — space that buys nothing: the mutators were not running, so a larger
// interval saves them no stop. cx-home/v#101 kept such a reading from JUMPING to the
// ceiling; it still doubled.
// Bars:
//   - white-box (vgc_pace_blocked_selftest): an expensive reading is set aside when the
//     process kept under a quarter of a core busy per allocating thread over the mutator
//     interval (two or more allocating threads, the process clock read); a busy server
//     (#1910's http-json-echo: ~8 cores' worth over 10 allocating threads) and the
//     #2040 batch (28 busy workers) still read it; VGC_PACE_BLOCKED=0 keeps the head;
//   - a run: 64 threads that each allocate ~48 KB and then sleep, over a ~64 MB live set —
//     every cycle's goal stays <= 2 x marked + 32 MB (VGC_GCTRACE's goal= / marked=).
//
// Run: ./v test bench/parallel-alloc/vgc_pace_blocked_mutators_test.v
module main

import os
import time

const p_live_bytes = 64 * 1024 * 1024
const p_block_bytes = 512
const p_threads = 64
const p_run_ms = 2000

fn blocked_writer(id int, until i64) u64 {
	mut acc := u64(id)
	for time.sys_mono_now() < until {
		// an append's worth of short-lived blocks, then the wait on its commit
		for k in 0 .. 12 {
			b := []u8{len: 4096, init: u8(index + k)}
			acc += u64(b[33])
		}
		time.sleep(time.millisecond)
	}
	return acc
}

fn child() {
	// ~64 MB live in 512-byte blocks: over vgc_headroom_live_floor (32 MB), so the per-thread
	// floor's 8 x marked cap (cx-core-code#297) does not apply and the band's cap alone holds it
	mut live := [][]u64{cap: p_live_bytes / p_block_bytes}
	for i in 0 .. p_live_bytes / p_block_bytes {
		live << []u64{len: p_block_bytes / 8, init: u64(index + i)}
	}
	gc_collect()
	until := time.sys_mono_now() + i64(p_run_ms) * 1_000_000
	mut hs := []thread u64{cap: p_threads}
	for t in 0 .. p_threads {
		hs << spawn blocked_writer(t, until)
	}
	mut acc := u64(0)
	for h in hs {
		acc += h.wait()
	}
	mut kept := u64(0)
	for blk in live {
		kept += blk[1] & 1
	}
	println('CHILD threads=${p_threads} kept=${kept} acc=${acc}')
}

// over the cycles a VGC_GCTRACE=1 run printed with marked >= 48 MB: the largest
// goal - 2 x marked (MB), the largest goal (MB), and their count
fn goal_over(out string) (int, int, int) {
	mut over := -1_000_000
	mut mx := 0
	mut n := 0
	for line in out.split_into_lines() {
		if !line.starts_with('[gc ') {
			continue
		}
		mi := line.index('marked=') or { continue }
		gi := line.index('goal=') or { continue }
		marked := line[mi + 7..].all_before('MB').int()
		goal := line[gi + 5..].all_before('MB').int()
		if marked < 48 {
			continue
		}
		n++
		if goal - 2 * marked > over {
			over = goal - 2 * marked
		}
		if goal > mx {
			mx = goal
		}
	}
	return over, mx, n
}

fn test_a_blocked_expensive_reading_does_not_raise_the_headroom() {
	rc := vgc_pace_blocked_selftest()
	assert rc == 0, 'vgc_pace_blocked_selftest check ${rc}'
}

fn test_64_blocked_writers_keep_the_goal_under_twice_the_live_set_and_32_mb() {
	if os.getenv('VGC_PBM_CHILD') == '1' {
		child()
		return
	}
	exe := os.executable()
	run := 'VGC_PBM_CHILD=1 VGC_GCTRACE=1 ${os.quoted_path(exe)}'
	r := os.execute(run)
	assert r.exit_code == 0, r.output
	over, goal, cycles := goal_over(r.output)
	head := os.execute('VGC_PACE_BLOCKED=0 ' + run)
	assert head.exit_code == 0, head.output
	over_head, goal_head, cycles_head := goal_over(head.output)
	println('GOAL_OVER_2X_MARKED_MB=${over} max_goal=${goal} MB cycles=${cycles} (VGC_PACE_BLOCKED=0: ${over_head} MB over, max goal ${goal_head} MB, ${cycles_head} cycles)')
	assert cycles >= 6, 'only ${cycles} collections over the live set: the run did not exercise the pacer'
	assert over <= 32, 'a goal reached 2 x marked + ${over} MB with 64 writers blocked most of the wall'
}
