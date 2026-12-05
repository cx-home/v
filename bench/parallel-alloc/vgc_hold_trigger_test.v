// vgc_hold_trigger_test.v — a program holds the collector's trigger for a burst of allocation and
// gives it back (gc_hold_trigger_mb / gc_release_trigger,
// https://github.com/cx-home/cx-private/issues/2119 S8): cx's [par] bytes calls hold it while
// their workers run, because a collection inside the call stops every worker (0.3-0.6 ms at 2,000
// mandelbrot rows on 12-20 threads). Unlike gc_pin_headroom_mb / gc_set_goal_floor_mb, which act
// at the next collection's trigger, the hold moves the trigger NOW. Bars:
//   - control: after gc_collect() on a small live set, 6 MB of garbage starts >= 1 collection;
//   - held 32 MB: the same 6 MB starts none, and the hold answers held >= live + 32 MB;
//   - a second hold under the first (4 MB) answers held 0: a higher trigger is left as it is;
//   - released: the trigger is back to the live heap plus the headroom it had, so the next 6 MB
//     starts >= 1 collection again;
//   - gc_hold_trigger_mb(0) holds nothing.
//
// Run: ./v -gc vgc test bench/parallel-alloc/vgc_hold_trigger_test.v (VGC_NEXT_GC_MB unset)
module main

const mb = 1024 * 1024

// churn allocates `n` MB of 4 KB buffers, each written and kept in a 16-slot ring until 16 more
// replace it: a buffer that never escapes is freed by -gc e's front at once and never reaches
// the pacer (the control then reads 0 collections on a self-built compiler)
@[noinline]
fn churn(n int) int {
	mut ring := [][]u8{len: 16}
	mut s := 0
	for _ in 0 .. n * 256 {
		mut b := []u8{len: 4096}
		b[0] = 1
		ring[s % 16] = b
		s += b[0]
	}
	return s
}

fn test_hold_and_release_the_trigger() {
	$if !vgc ? {
		return
	}
	gc_collect()
	c0 := gc_cycles()
	assert churn(6) == 6 * 256
	c1 := gc_cycles()
	println('control: 6 MB of garbage after gc_collect: ${c1 - c0} collections')
	assert c1 > c0, 'control: 6 MB of garbage started no collection — the read has no teeth here'

	gc_collect()
	h := gc_hold_trigger_mb(32)
	assert h.held > 0, 'gc_hold_trigger_mb(32) held nothing (old trigger ${h.old})'
	assert h.held >= h.live + u64(32 * mb)
	assert h.old < h.held
	inner := gc_hold_trigger_mb(4)
	assert inner.held == 0, 'a 4 MB hold under a 32 MB one moved the trigger to ${inner.held}'
	c2 := gc_cycles()
	assert churn(6) == 6 * 256
	c3 := gc_cycles()
	println('held 32 MB: 6 MB of garbage: ${c3 - c2} collections')
	assert c3 == c2, '${c3 - c2} collections with the trigger held 32 MB above ${h.live} live bytes'

	gc_release_trigger(h)
	assert churn(6) == 6 * 256
	c4 := gc_cycles()
	println('released: 6 MB of garbage: ${c4 - c3} collections')
	assert c4 > c3, 'released: 6 MB of garbage started no collection (the trigger stayed held)'

	assert gc_hold_trigger_mb(0).held == 0
	assert gc_hold_trigger_mb(-1).held == 0
}
