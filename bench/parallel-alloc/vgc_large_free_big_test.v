// vgc_large_free_big_test.v — a large object of the pool's merge floor (16 pages) or more, freed
// explicitly, gives its span back at the free too (https://github.com/cx-home/v/issues/99, open
// point 1 of https://github.com/cx-home/v/issues/96).
//
// vgc_free pooled a freed large object's span at the free only under the merge floor (16 pages =
// 128 KB): a span of 16 pages or more stayed in use and empty until the next sweep, its bytes
// still in heap_live (VGC_LARGE_FREE_ACCT, v#96). A program that makes and frees two 1 MiB texts
// a round read the same peak as one that left them dead (reverse-complement in25m, 199-204 MB
// resident on 831ef890d0, https://github.com/cx-home/cx-private/issues/2052).
//
// The spec: a registered thread's free of a large object of 16 pages or more pools its span at
// once, hot and AS IT IS (no neighbour merge — the merge stays the sweep's), under the pool's
// lock with no collection in flight. Bars:
//   - one thread, 400 rounds of two 1 MiB buffers made, written and freed: every free pools its
//     span, and the arenas grow by 4 MB or less;
//   - the same with 300 KB buffers (a length no size class rounds);
//   - eight threads, each 200 x 1 MiB: a quarter of the frees or more pool their span (0 on the
//     head). A free that meets a collection in flight leaves its span to that collection's sweep.
//     Most runs here take 4-6 collections and pool ~all frees (8.3 MB carved); about one in
//     twelve falls into the pacer's spiral that the head is in on every run (~500 collections,
//     43-123 MB carved): a stop that finds the buffers just freed reads marked 1-3 MB against an
//     8 MiB working set, the goal stays under one buffer, and every allocation collects — then
//     46-55 % pool (dev2 arm64; the pacing is https://github.com/cx-home/v/issues/95's);
//   - a buffer taken from a freed span keeps its bytes across collections, beside threads that
//     make and free buffers of its length.
// VGC_LARGE_FREE_POOL_BIG=0 is the head (the span waits for the sweep).
//
// Run: ./v -gc vgc test bench/parallel-alloc/vgc_large_free_big_test.v
module main

import os

const mib = 1024 * 1024
const odd_len = 300 * 1024

@[noinline]
fn make_two_free(n int, k int) int {
	mut bad := 0
	for i in 0 .. k {
		mut a := []u8{len: n}
		mut b := []u8{len: n}
		if a[0] != 0 || a[n - 1] != 0 || b[0] != 0 || b[n - 1] != 0 {
			bad++
		}
		for j := 0; j < n; j += 4096 {
			a[j] = u8(i | 1)
			b[j] = u8(i | 2)
		}
		a[n - 1] = 0x5a
		b[n - 1] = 0xa5
		unsafe {
			a.free()
			b.free()
		}
	}
	return bad
}

@[noinline]
fn make_one_free(n int, k int) int {
	mut bad := 0
	for i in 0 .. k {
		mut b := []u8{len: n}
		if b[0] != 0 || b[n / 2] != 0 || b[n - 1] != 0 {
			bad++
		}
		b[0] = u8(i)
		b[n / 2] = 0xa5
		b[n - 1] = 0x5a
		unsafe { b.free() }
	}
	return bad
}

fn skip() bool {
	$if !vgc ? {
		eprintln('skip: not a vgc build')
		return true
	}
	if os.getenv('VGC_LARGE_FREE_POOL') == '0' || os.getenv('VGC_LARGE_FREE_POOL_BIG') == '0' {
		eprintln('skip: VGC_LARGE_FREE_POOL(_BIG)=0 (the head)')
		return true
	}
	return false
}

fn two_live(n int, k int) {
	gc_collect()
	assert make_two_free(n, 4) == 0 // the spans the first buffers carve
	c0 := vgc_carved_probe()
	n0, p0 := vgc_large_free_probe()
	bad := make_two_free(n, k)
	grown := (vgc_carved_probe() - c0) / 1024
	n1, p1 := vgc_large_free_probe()
	eprintln('one thread: ${k} rounds of two ${n} B buffers made, written and freed, arenas grew ${grown} KB, ${p1 - p0} of ${n1 - n0} frees pooled')
	assert bad == 0
	assert n1 - n0 == u64(2 * k), '${n1 - n0} of ${2 * k} large frees counted'
	assert p1 - p0 == n1 - n0, '${p1 - p0} of ${n1 - n0} frees pooled their span'
	assert grown <= 4096, 'two buffers live at a time carved ${grown} KB (bar 4,096 KB)'
}

fn test_one_thread_frees_two_mib_buffers_and_takes_their_spans_back() {
	if skip() {
		return
	}
	two_live(mib, 400)
}

fn test_one_thread_frees_two_odd_buffers_and_takes_their_spans_back() {
	if skip() {
		return
	}
	two_live(odd_len, 400)
}

fn test_eight_threads_free_and_pool_their_big_spans() {
	if skip() {
		return
	}
	gc_collect()
	c0 := vgc_carved_probe()
	n0, p0 := vgc_large_free_probe()
	mut ts := []thread int{}
	for _ in 0 .. 8 {
		ts << spawn make_one_free(mib, 200)
	}
	mut bad := 0
	for t in ts {
		bad += t.wait()
	}
	n1, p1 := vgc_large_free_probe()
	grown := (vgc_carved_probe() - c0) / 1024
	eprintln('eight threads: ${n1 - n0} large frees of 1 MiB, ${p1 - p0} pooled at the free, arenas grew ${grown} KB')
	assert bad == 0
	assert n1 - n0 == u64(8 * 200), '${n1 - n0} of ${8 * 200} large frees counted'
	assert (p1 - p0) * 4 >= n1 - n0, '${p1 - p0} of ${n1 - n0} frees pooled their span (bar a quarter)'
}

fn churn_collect(n int, k int) int {
	mut bad := 0
	for i in 0 .. k {
		bad += make_one_free(n, 4)
		if i % 8 == 0 {
			gc_collect()
		}
	}
	return bad
}

fn test_a_buffer_on_a_freed_big_span_keeps_its_bytes() {
	if skip() {
		return
	}
	mut keep := [][]u8{}
	mut ts := []thread int{}
	for _ in 0 .. 4 {
		ts << spawn churn_collect(mib, 50)
	}
	for i in 0 .. 120 {
		mut gone := []u8{len: mib}
		gone[0] = 1
		unsafe { gone.free() }
		mut b := []u8{len: mib, init: u8(i)}
		keep << b
		if keep.len > 8 {
			keep.delete(0)
		}
		if i % 16 == 0 {
			gc_collect()
		}
		for j, kb in keep {
			want := u8(i - (keep.len - 1 - j))
			assert kb[0] == want && kb[mib / 2] == want && kb[mib - 1] == want, 'a live buffer lost its bytes at round ${i}'
		}
	}
	mut bad := 0
	for t in ts {
		bad += t.wait()
	}
	assert bad == 0
	assert keep.len == 8
}
