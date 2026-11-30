// vgc_large_free_reuse_test.v — a large object freed explicitly gives its span back at the free,
// not at the next collection (https://github.com/cx-home/cx-examples/issues/249, mandelbrot 16000's
// peak memory row).
//
// A large object (one object on a span of its own pages) that the program frees leaves the pacer's
// count at the free (heap_live falls by its size), and its span stayed in use, empty, until the
// next sweep recycled it. Nothing asked for that sweep: the frees themselves held heap_live under
// the goal. A loop that makes a 48 KB buffer and frees it — one buffer live at any time — carved a
// fresh 6-page span for every buffer: 2,000 of them carved 65 MB and held 56 MB resident on
// cx-patches-0.18 663bf432cf (dev2 arm64), where the same loop over 4 KB objects (a size class:
// the freed slot is the thread's next one) stayed at 2.3 MB. cx's interpreter frees a [par] map
// row's 2,000-node list this way on 28 threads, and the row's peak memory moved with how many
// lists were freed between two collections.
//
// The spec: a registered thread's free of a large object under the pool's merge floor (16 pages)
// pools its span at once, hot, under the pool's lock, when no collection is in flight — the next
// large request of that length, on any thread, takes it. Bars:
//   - one thread, 2,000 x 48 KB made and freed: the arenas grow by 1 MB or less;
//   - eight threads, each 2,000 x 48 KB: nine frees in ten or more pool their span (a free that
//     meets a collection in flight leaves its span to that collection's sweep);
//   - made on one thread and freed on another: the same bound, and every buffer reads zeros;
//   - a buffer taken from a freed span keeps its bytes across collections, beside threads that
//     make and free buffers of its length (nothing is pooled twice or handed to two owners).
// VGC_LARGE_FREE_POOL=0 is the head (the span waits for the sweep).
//
// Run: ./v -gc vgc test bench/parallel-alloc/vgc_large_free_reuse_test.v
module main

import os
import runtime

const buf_len = 48000
const rounds = 2000

@[noinline]
fn make_free(n int, k int) int {
	mut bad := 0
	for i in 0 .. k {
		mut b := []u8{len: n}
		// a buffer is zeros when made, whatever its span held before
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
	if os.getenv('VGC_LARGE_FREE_POOL') == '0' {
		eprintln('skip: VGC_LARGE_FREE_POOL=0 (the head)')
		return true
	}
	return false
}

fn test_one_thread_frees_and_takes_its_span_back() {
	if skip() {
		return
	}
	gc_collect()
	assert make_free(buf_len, 16) == 0 // the arena tail the first buffers carve
	c0 := vgc_carved_probe()
	n0, p0 := vgc_large_free_probe()
	bad := make_free(buf_len, rounds)
	grown := (vgc_carved_probe() - c0) / 1024
	n1, p1 := vgc_large_free_probe()
	eprintln('one thread: ${rounds} x ${buf_len} B made and freed, arenas grew ${grown} KB')
	assert bad == 0
	assert grown <= 1024, 'one buffer live at a time carved ${grown} KB (bar 1,024 KB)'
	assert n1 - n0 == u64(rounds) && p1 - p0 == u64(rounds), '${p1 - p0} of ${n1 - n0} frees pooled their span'
}

fn test_eight_threads_free_and_pool_their_spans() {
	if skip() {
		return
	}
	gc_collect()
	n0, p0 := vgc_large_free_probe()
	mut ts := []thread int{}
	for _ in 0 .. 8 {
		ts << spawn make_free(buf_len, rounds)
	}
	mut bad := 0
	for t in ts {
		bad += t.wait()
	}
	n1, p1 := vgc_large_free_probe()
	eprintln('eight threads: ${n1 - n0} large frees, ${p1 - p0} pooled at the free')
	assert bad == 0
	// every free is counted (https://github.com/cx-home/v/issues/97: the count was read from
	// the span after the decrement that emptied it — vgc_free_swept_span_test)
	assert n1 - n0 == u64(8 * rounds), '${n1 - n0} of ${8 * rounds} large frees counted'
	assert (p1 - p0) * 10 >= (n1 - n0) * 9, '${p1 - p0} of ${n1 - n0} frees pooled their span (bar nine in ten)'
}

fn freer(ch chan []u8, n int) int {
	mut seen := 0
	for {
		mut b := <-ch or { break }
		if b.len == n && b[n - 1] == 0x5a {
			seen++
		}
		unsafe { b.free() }
	}
	return seen
}

fn test_a_buffer_freed_on_another_thread_is_taken_back() {
	if skip() {
		return
	}
	gc_collect()
	ch := chan []u8{cap: 4}
	t := spawn freer(ch, buf_len)
	c0 := vgc_carved_probe()
	mut bad := 0
	for i in 0 .. rounds {
		mut b := []u8{len: buf_len}
		if b[0] != 0 || b[buf_len - 1] != 0 {
			bad++
		}
		b[0] = u8(i)
		b[buf_len - 1] = 0x5a
		ch <- b
	}
	ch.close()
	seen := t.wait()
	grown := (vgc_carved_probe() - c0) / 1024
	eprintln('hand-over: ${rounds} x ${buf_len} B made here and freed there, arenas grew ${grown} KB')
	assert bad == 0
	assert seen == rounds
	assert grown <= 4096, 'a buffer freed on another thread carved ${grown} KB (bar 4,096 KB)'
}

fn churn_collect(n int, k int) int {
	mut bad := 0
	for i in 0 .. k {
		bad += make_free(n, 16)
		if i % 8 == 0 {
			gc_collect()
		}
	}
	return bad
}

fn test_a_buffer_on_a_freed_span_keeps_its_bytes() {
	if skip() {
		return
	}
	// buffers of the freed length that stay live, each made right after a free of that length
	mut keep := [][]u8{}
	mut ts := []thread int{}
	for _ in 0 .. 4 {
		ts << spawn churn_collect(buf_len, 100)
	}
	for i in 0 .. 200 {
		mut gone := []u8{len: buf_len}
		gone[0] = 1
		unsafe { gone.free() }
		mut b := []u8{len: buf_len, init: u8(i)}
		keep << b
		if keep.len > 24 {
			keep.delete(0)
		}
		if i % 16 == 0 {
			gc_collect()
		}
		for j, kb in keep {
			want := u8(i - (keep.len - 1 - j))
			assert kb[0] == want && kb[buf_len / 2] == want && kb[buf_len - 1] == want, 'a live buffer lost its bytes at round ${i}'
		}
	}
	mut bad := 0
	for t in ts {
		bad += t.wait()
	}
	assert bad == 0
	assert keep.len == 24
}

// A span of the pool's merge floor (16 pages) or more is not pooled at the free: it waits for the
// sweep. Its free must not hide its bytes from the pacer, or no sweep is ever due — on
// cx-patches-0.18 a1372d7387 (with the 48 KB pool lever) 2,000 x 200 KB made and freed one at a
// time, every page written, carved a span each and held them all resident. The bar: resident
// memory grows by 8 MB or less across the loop (a collection a goal's worth of frees; its sweep
// returns the spans). VGC_LARGE_FREE_ACCT=0 is the head (the free takes the object's bytes out of
// heap_live at once).
const big_len = 200 * 1024

@[noinline]
fn make_touch_free(n int, k int) int {
	mut bad := 0
	for i in 0 .. k {
		mut b := []u8{len: n}
		if b[0] != 0 || b[n - 1] != 0 {
			bad++
		}
		for j := 0; j < n; j += 4096 {
			b[j] = u8(i | 1)
		}
		b[n - 1] = 0x5a
		unsafe { b.free() }
	}
	return bad
}

fn test_a_freed_span_over_the_merge_floor_is_swept_soon() {
	if skip() || os.getenv('VGC_LARGE_FREE_ACCT') == '0' {
		return
	}
	gc_collect()
	assert make_touch_free(big_len, 4) == 0
	r0 := runtime.used_memory() or { 0 }
	bad := make_touch_free(big_len, rounds)
	r1 := runtime.used_memory() or { 0 }
	grown := if r1 > r0 { (r1 - r0) / 1024 } else { u64(0) }
	eprintln('one thread: ${rounds} x ${big_len} B made, written and freed, resident ${r0 / 1024} -> ${r1 / 1024} KB')
	assert r0 > 0 && bad == 0
	assert grown <= 8192, 'a span over the merge floor waited for a sweep nothing asked for: resident grew ${grown} KB (bar 8,192 KB)'
}
