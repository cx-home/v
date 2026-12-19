// vgc_large_reuse_197_test.v — https://github.com/cx-home/cx-platform-store/issues/197 B2-4b
// (DESIGN-197 rev 3, issuecomment-7870866782): large transients reuse the collector's pooled
// spans instead of carving the arena again. The 197 row (store build + append-all + close at
// cap 7) grows the arena carve high-water about 4.4 MB while heap_size stays flat, fed by
// transient large objects of 292 K / 147 K / 65 K / 32 K over a small live set.
//
// The program holds a live set of about 1 MB (256 small 4 KB buffers) and makes large
// transients of those four sizes, each kept in a ring of the last 4 (so it escapes and dies
// a few allocations later), for 270 collections the pacer runs on its own. Asserted: the carve
// high-water (gc_memory_use, the bytes the arenas have carved) at its maximum stays within
// 1 MB of what it was after the first 10 collections — once the pool holds a span of each
// transient length, a transient takes one from it instead of a fresh carve.
//
// Run: ./v -gc e test vlib/builtin/vgc_large_reuse_197_test.v (a no-op under any other gc)
module main

const live_bufs = 256
const live_buf_size = 4096
const ring_len = 4
const cycles_warm = u64(10)
const cycles_total = u64(270)
const max_iters = 2_000_000
const slack = usize(1024 * 1024)

// the transient sizes of the 197 row's large objects, each with a small drift
// (the row's are not one size a class: a list grown by a row count, a page of a
// varying number of records)
fn transient_size(i int) int {
	base := match i % 4 {
		0 { 292 * 1024 }
		1 { 147 * 1024 }
		2 { 65 * 1024 }
		else { 32 * 1024 }
	}

	return base + ((i / 4) * 1237) % (base / 8)
}

struct Churn {
mut:
	live  [][]u8
	ring  [][]u8
	at10  usize
	high  usize
	iters int
	sum   u64
}

fn churn() Churn {
	mut c := Churn{
		live: [][]u8{cap: live_bufs}
		ring: [][]u8{len: ring_len}
	}
	for k in 0 .. live_bufs {
		mut b := []u8{len: live_buf_size}
		b[0] = u8(k)
		c.live << b
	}
	start := gc_cycles()
	mut at10_set := false
	for i in 0 .. max_iters {
		n := transient_size(i)
		mut t := []u8{len: n}
		t[0] = u8(i)
		t[n - 1] = u8(i >> 8)
		c.ring[i % ring_len] = t
		c.sum += u64(c.ring[(i + 1) % ring_len].len)
		done := gc_cycles() - start
		use := gc_memory_use()
		if !at10_set && done >= cycles_warm {
			c.at10 = use
			at10_set = true
		}
		if use > c.high {
			c.high = use
		}
		c.iters = i + 1
		if done >= cycles_total {
			break
		}
	}
	for k in 0 .. live_bufs {
		assert c.live[k][0] == u8(k)
	}
	return c
}

fn check_reuse() {
	c := churn()
	println('vgc_large_reuse_197: iters=${c.iters} cycles=${gc_cycles()} at10=${c.at10} high=${c.high} growth=${i64(c.high) - i64(c.at10)} sum=${c.sum}')
	assert c.at10 > 0, 'fewer than ${cycles_warm} collections in ${c.iters} allocations'
	assert c.high <= c.at10 + slack, 'the carve high-water grew ${c.high - c.at10} B after collection ${cycles_warm} (bound ${slack} B): large transients carved the arena instead of reusing pooled spans'
}

fn test_large_transients_reuse_pooled_spans() {
	$if vgc ? {
		check_reuse()
	}
}
