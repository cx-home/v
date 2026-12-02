// vgc_burst_pace_small_test.v — (a2) of https://github.com/cx-home/cx-core-code/issues/273 P5's
// red/green (design-core273d, issuecomment-7358147333; design-core273e's r2 review): 100 MB live in
// large pointer-free blocks, then 4 threads add 100 MB that stays live in one burst -> at most one
// collection during the burst. A smaller burst on fewer threads than vgc_burst_pace_test.v.
//
//   ../../v -gc vgc test bench/parallel-alloc/vgc_burst_pace_small_test.v
module main

const mb = 1024 * 1024
const live_mb = 100
const burst_mb = 100
const blk = 2 * mb
const nthreads = 4

fn add_live(n int) [][]u8 {
	mut out := [][]u8{cap: n}
	for i in 0 .. n {
		out << []u8{len: blk, init: u8(i)}
	}
	return out
}

fn test_four_threads_adding_100_mb_live_over_100_mb_live_collect_at_most_once() {
	mut base := [][]u8{cap: live_mb * mb / blk}
	for i in 0 .. live_mb * mb / blk {
		base << []u8{len: blk, init: u8(i)}
	}
	gc_collect()
	c0 := gc_cycles()
	b0 := vgc_burst_cycle_count()
	per := burst_mb * mb / blk / nthreads
	mut ths := []thread [][]u8{}
	for _ in 0 .. nthreads {
		ths << spawn add_live(per)
	}
	outs := ths.wait()
	c1 := gc_cycles()
	mut kept := u64(0)
	for o in outs {
		kept += u64(o.len)
	}
	println('vgc_burst_pace_small: cycles during the burst=${c1 - c0} burst_goals=${vgc_burst_cycle_count() - b0} kept_blocks=${kept} base=${base.len}')
	assert kept == u64(per * nthreads)
	assert c1 - c0 <= 1, 'a burst of ${burst_mb} MB of live large pointer-free data over ${live_mb} MB live on ${nthreads} threads ran ${c1 - c0} collections (at most 1)'
	assert base.len == live_mb * mb / blk
}
