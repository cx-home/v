// vgc_pool_excess_trim_test.v — after a sweep the pool keeps what the next cycle can allocate
// ((goal - marked) + goal / 8) and returns the excess to the OS in that sweep
// (https://github.com/cx-home/cx-private/issues/2037, DESIGN-2037 M3 step 2).
//
// The pooled spans still committed sit ON TOP of the goal: cx's W2 row with M2 (pbm1-ce37hv,
// 12-02, 52 s) held marked 77 MB, goal 205, pool 283 MB, footprint 517 MB — footprint = goal +
// pool within 5 %. vgc_pool_trim returns a span only after 2 idle cycles and at most 128 a
// cycle (~4.6 MB a cycle on that run, 51,046 spans). The working set a cycle re-pops is inside
// (goal - marked), so returning only what is over (goal - marked) + goal / 8 cannot bring back
// cx-private#360's per-pool madvise churn.
// Bars:
//   - white-box (vgc_pool_keep_selftest): the keep is (goal - marked) + goal / 8;
//   - a run: 64 threads allocate a burst (the pool reaches >= 4 x the goal), then a steady
//     load — within 3 cycles of the first cycle whose pool is >= 4 x its goal, a cycle reads
//     pool <= (goal - marked) + goal / 8 + 2 MB (VGC_GCTRACE's marked= / goal= / pool=, MB
//     rounding).
//
// Run: ./v test bench/parallel-alloc/vgc_pool_excess_trim_test.v
module main

import os
import time

const e_live_bytes = 16 * 1024 * 1024
const e_threads = 64
const e_burst_bytes = 4 * 1024 * 1024
const e_steady_ms = 1500

fn burst_then_steady(id int, until i64) u64 {
	mut acc := u64(id)
	// the burst: 4 MB held at once, then dropped
	mut held := [][]u8{cap: e_burst_bytes / 4096}
	for i in 0 .. e_burst_bytes / 4096 {
		held << []u8{len: 4096, init: u8(index + i)}
	}
	for b in held {
		acc += u64(b[7])
	}
	held = [][]u8{}
	// the steady load: a few KB, then a wait
	for time.sys_mono_now() < until {
		for k in 0 .. 4 {
			b := []u8{len: 2048, init: u8(index + k)}
			acc += u64(b[9])
		}
		time.sleep(time.millisecond)
	}
	return acc
}

fn child() {
	mut live := [][]u64{cap: e_live_bytes / 512}
	for i in 0 .. e_live_bytes / 512 {
		live << []u64{len: 64, init: u64(index + i)}
	}
	gc_collect()
	until := time.sys_mono_now() + i64(e_steady_ms) * 1_000_000
	mut hs := []thread u64{cap: e_threads}
	for t in 0 .. e_threads {
		hs << spawn burst_then_steady(t, until)
	}
	mut acc := u64(0)
	for h in hs {
		acc += h.wait()
	}
	mut kept := u64(0)
	for blk in live {
		kept += blk[1] & 1
	}
	println('CHILD threads=${e_threads} kept=${kept} acc=${acc}')
}

struct Cyc {
	marked int
	goal   int
	pool   int
}

fn cycles_of(out string) []Cyc {
	mut cs := []Cyc{}
	for line in out.split_into_lines() {
		if !line.starts_with('[gc ') {
			continue
		}
		mi := line.index('marked=') or { continue }
		gi := line.index('goal=') or { continue }
		pi := line.index(' pool=') or { continue }
		cs << Cyc{
			marked: line[mi + 7..].all_before('MB').int()
			goal:   line[gi + 5..].all_before('MB').int()
			pool:   line[pi + 6..].all_before('KB').int() / 1024
		}
	}
	return cs
}

// (the first cycle with pool >= 4 x goal, the first cycle within 3 after it whose pool is under
// the keep + 2 MB, or -1; the pool at that first cycle)
fn excess_drop(cs []Cyc) (int, int, int) {
	for i, c in cs {
		if c.goal > 0 && c.pool >= 4 * c.goal {
			for j in i + 1 .. i + 4 {
				if j >= cs.len {
					break
				}
				d := cs[j]
				if d.pool <= (d.goal - d.marked) + d.goal / 8 + 2 {
					return i, j, c.pool
				}
			}
			return i, -1, c.pool
		}
	}
	return -1, -1, 0
}

fn test_the_keep_is_what_the_next_cycle_can_allocate_and_an_eighth() {
	rc := vgc_pool_keep_selftest()
	assert rc == 0, 'vgc_pool_keep_selftest check ${rc}'
}

fn test_a_burst_pool_is_returned_within_three_cycles() {
	if os.getenv('VGC_PET_CHILD') == '1' {
		child()
		return
	}
	exe := os.executable()
	run := 'VGC_PET_CHILD=1 VGC_GCTRACE=1 ${os.quoted_path(exe)}'
	r := os.execute(run)
	assert r.exit_code == 0, r.output
	cs := cycles_of(r.output)
	at, drop, pool := excess_drop(cs)
	head := os.execute('VGC_POOL_KEEP=0 ' + run)
	assert head.exit_code == 0, head.output
	hat, hdrop, hpool := excess_drop(cycles_of(head.output))
	println('POOL_EXCESS at=${at} pool=${pool} MB dropped_at=${drop} cycles=${cs.len} (VGC_POOL_KEEP=0: at=${hat} pool=${hpool} MB dropped_at=${hdrop})')
	assert at >= 0, 'no cycle read a pool >= 4 x its goal: the burst did not exercise the trim'
	assert drop >= 0 && drop - at <= 3, 'the pool stayed over (goal - marked) + goal / 8 for more than 3 cycles after the burst'
}
