// vgc_pool_compensate_unlocked_test.v — the carve compensation's decommits run after the pool
// lock, not under it (https://github.com/cx-home/v/issues/100).
//
// https://github.com/cx-home/cx-core-code/issues/309's 16 fused workers queued on the pool lock
// (free_spans_lock) under vgc_alloc_large: q01 471 of 730 large-allocation thread-samples
// waiting, 7-9 % of the window's thread time on five queries (pbm1 arm64). The lock probe
// (vgc_large_lock_probe) on the workload below — 16 threads, each making 400 buffers of
// 100 KB-1 MB and keeping the last 4 — read on dev2 arm64 (V 56af9c221d + the probe):
//   - 6,400 pool takes a run, 2,100-2,600 of them found the lock held, 93-96 % of those with no
//     collection in flight: mutator against mutator, not the cycle's hold;
//   - the large requests held the lock 5-7 ms in all (~1 us a take), yet the waits summed to
//     870-1,600 ms: 40-55 % of the 16 threads' time;
//   - vgc_pool_compensate ran ~950 times a run (after every carve or cold pop of 16 pages or
//     more) and held the lock 22-26 ms in all: each run's decommit is an mmap(MAP_FIXED) of the
//     run, made under the lock. With it skipped (an experiment) the waits fell to 280-360 ms and
//     the wall 95-120 -> 73-95 ms, at 15-25 MB more peak.
//   - a spin before the kernel wait (10-100 us) cut the waits to 400 ms but not the wall, at
//     +0.1 s user CPU: the length of the holds is the cause, not the hand-off.
//
// The spec: vgc_pool_compensate detaches each run it chooses from the pool under the lock (the
// spans are then in flight: not pooled, not in use, on no list — the state a stashed span or a
// popped one is in, which the sweep and the coalescer pass over), releases the lock, decommits
// the runs, and takes the lock once more to file them cold. A hardware page a run shares with a
// cold pooled neighbour (16 KB pages, 8 KB vgc pages) is decommitted at that second take, as
// vgc_pool_decommit_pages widens it. Bars, on this workload:
//   - the compensation ran and decommitted runs (the path is exercised);
//   - no run decommit was made holding the pool lock (the head: every one);
//   - every buffer reads back its own bytes when it is dropped, beside threads whose
//     compensation decommits pooled runs (a run decommitted after the lock is never live).
// The walk that finds the runs (vgc_pool_compensate_arena, a page-map scan from the cycle's
// cursor) ran under the lock too: in #309's q01 profile 40 of the compensation's 47 samples under
// the lock are the walk, 7 its mmap. The walk now runs without the lock — page_span slots are read
// atomically and a descriptor is never unmapped (a retired one is zeroed and recycled) — and each
// run it found is checked again under the lock (every span still a hot pooled head of the run)
// before it is detached. Bars (test_compensate_walks_without_the_pool_lock): the walk visited
// slots, none holding the lock (the head: every one), and the runs dropped at the check are under
// a quarter of those found.
// VGC_POOL_COMP_UNLOCKED=0 is the head (walk and decommits under the lock); 1 walks under the
// lock and decommits after it.
//
// Run: ./v -gc vgc test bench/parallel-alloc/vgc_pool_compensate_unlocked_test.v
module main

import time

const nthreads = 16
const rounds = 400

@[noinline]
fn worker(id int, k int) int {
	mut keep := [][]u8{}
	mut bad := 0
	for i in 0 .. k {
		n := 100 * 1024 + ((i * 7 + id * 13) % 10) * 92 * 1024
		mut b := []u8{len: n}
		tag := u8((i * 31 + id) | 1)
		for j := 0; j < n; j += 4096 {
			b[j] = tag
		}
		b[n - 1] = tag
		keep << b
		if keep.len > 4 {
			old := keep[0]
			otag := old[0]
			for j := 0; j < old.len; j += 4096 {
				if old[j] != otag {
					bad++
					break
				}
			}
			if old[old.len - 1] != otag {
				bad++
			}
			keep.delete(0)
		}
	}
	return bad
}

fn test_compensate_decommits_after_the_pool_lock() {
	gc_collect()
	l0 := vgc_large_lock_probe()
	t0 := time.now()
	mut ts := []thread int{}
	for t in 0 .. nthreads {
		ts << spawn worker(t, rounds)
	}
	mut bad := 0
	for t in ts {
		bad += t.wait()
	}
	el := time.since(t0).milliseconds()
	l1 := vgc_large_lock_probe()
	mut d := []u64{}
	for i in 0 .. l1.len {
		d << l1[i] - l0[i]
	}
	share := if el > 0 { f64(d[6]) / 1e6 / f64(el * nthreads) * 100 } else { 0.0 }
	println('wall ${el} ms | pool takes ${d[0]} waits ${d[1]} + ${d[2]} in a collection, waited ${d[6] / 1000000} ms (${share:.0f} % of the threads), held ${d[7] / 1000000} ms | compensate ${d[11]} runs, held ${d[12] / 1000000} ms, run decommits under the lock ${d[13]} after it ${d[14]}, edges ${d[15]} | bad ${bad}')
	assert d[11] > 0, 'the compensation did not run: the workload no longer reaches it'
	assert d[14] > 0, 'no run was decommitted after the pool lock'
	assert d[13] == 0, '${d[13]} run decommits made holding the pool lock'
	assert bad == 0, '${bad} buffers lost their bytes'
}

fn test_compensate_walks_without_the_pool_lock() {
	gc_collect()
	mut live := [][]u8{}
	for i in 0 .. 8000 {
		mut x := []u8{len: 4000}
		x[0] = u8(i)
		live << x
	}
	l0 := vgc_large_lock_probe()
	mut ts := []thread int{}
	for t in 0 .. nthreads {
		ts << spawn worker(t, rounds)
	}
	mut bad := 0
	for t in ts {
		bad += t.wait()
	}
	l1 := vgc_large_lock_probe()
	mut d := []u64{}
	for i in 0 .. l1.len {
		d << l1[i] - l0[i]
	}
	for i, x in live {
		if x[0] != u8(i) {
			bad++
		}
	}
	found := d[13] + d[14] + d[18]
	println('compensate ${d[11]} runs | walk slots under the lock ${d[16]}, without it ${d[17]} | runs found ${found}, dropped at the lock ${d[18]} | run decommits under the lock ${d[13]} after it ${d[14]} | bad ${bad}')
	assert d[11] > 0, 'the compensation did not run'
	assert d[17] > 0, 'the walk visited no slot without the pool lock'
	assert d[16] == 0, 'the walk visited ${d[16]} slots holding the pool lock'
	assert d[18] * 4 < found, '${d[18]} of ${found} runs were no longer hot pooled at the lock'
	assert bad == 0, '${bad} buffers lost their bytes'
}
