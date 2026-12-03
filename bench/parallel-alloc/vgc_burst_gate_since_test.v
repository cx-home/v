// vgc_burst_gate_since_test.v — P5 r3 term (b) (https://github.com/cx-home/cx-core-code/issues/273,
// design-core273f issuecomment-7364932159 cause C): a grow-gate deferral that comes when less
// than a quarter of the last cycle's marked bytes were allocated since that cycle carves
// instead of collecting. pbm1-pc273p5r's q21 gc 11 was forced by the gate 0.6 ms after gc 10
// with 0.4 MB allocated since (the live bytes over marked were allocated during gc 10's mark):
// a 0.41 ms stop of 16 threads that could reclaim nothing.
//
// A cycle, then a span request with nothing allocated since -> the gate does not defer (no
// second cycle); 90 MB allocated since -> it defers as today; VGC_BURST_PACE=0 -> today's terms.
// The selftest drives vgc_grow_gate_defers on a synthetic heap reading under the heap lock.
// P5 r5 (design-core273h, issuecomment-7367398388): the FRAG gate keeps today's terms — with
// nothing allocated since and a pool that covers the request it still defers, its collection
// defragments (cx-home/v#12; check 9), while the grow gate carves (check 6).
//
//   ../../v -gc vgc test bench/parallel-alloc/vgc_burst_gate_since_test.v
module main

fn test_a_gate_deferral_with_nothing_allocated_since_the_cycle_carves() {
	mut keep := [][]u8{}
	for _ in 0 .. 64 {
		keep << []u8{len: 64 * 1024, init: 1}
	}
	// 128 MB of transients: the selftest's control case (90 MB since the cycle) needs them counted
	mut sink := u64(0)
	for i in 0 .. 128 {
		t := []u8{len: 1024 * 1024, init: u8(i)}
		sink += t[i]
	}
	gc_collect()
	rc := vgc_gate_since_selftest()
	assert keep.len == 64 && sink > 0
	assert rc == 0, 'vgc_gate_since_selftest check ${rc}'
}
