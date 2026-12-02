// vgc_burst_pace_dropped_test.v — (d) of https://github.com/cx-home/cx-core-code/issues/273 P5's
// red/green (design-core273d, issuecomment-7358147333; design-core273e's r2 review): a stream of
// large pointer-free blocks that are dropped (cx-private#2052's convert shape) is never a burst of
// live data: every cycle frees what was allocated since the one before, so no goal is a burst goal.
//
//   ../../v -gc vgc test bench/parallel-alloc/vgc_burst_pace_dropped_test.v
module main

const mb = 1024 * 1024
const live_mb = 100
const blk = 2 * mb
const nthreads = 4
const stream_mb = 2048

fn churn(n int) u64 {
	mut sum := u64(0)
	for i in 0 .. n {
		b := []u8{len: blk, init: u8(i)}
		sum += b[i % blk]
	}
	return sum
}

fn test_a_dropped_stream_of_large_pointer_free_blocks_is_never_a_burst() {
	mut base := [][]u8{cap: live_mb * mb / blk}
	for i in 0 .. live_mb * mb / blk {
		base << []u8{len: blk, init: u8(i)}
	}
	gc_collect()
	c0 := gc_cycles()
	b0 := vgc_burst_cycle_count()
	per := stream_mb * mb / blk / nthreads
	mut ths := []thread u64{}
	for _ in 0 .. nthreads {
		ths << spawn churn(per)
	}
	sums := ths.wait()
	c1 := gc_cycles()
	pace_dump('vgc_burst_pace_dropped', c1 - c0 + 1)
	b1 := vgc_burst_cycle_count()
	println('vgc_burst_pace_dropped: cycles=${c1 - c0} burst_goals=${b1 - b0} sums=${sums.len} base=${base.len}')
	assert c1 - c0 > 0, 'a ${stream_mb} MB stream ran no collection'
	assert b1 - b0 == 0, 'a dropped stream of large pointer-free blocks set ${b1 - b0} burst goals (want 0)'
	assert base.len == live_mb * mb / blk
}

// pace_dump prints the pacer's records of the last n cycles, oldest first (vgc_pace_rec)
fn pace_dump(tag string, n u64) {
	m := if n > 16 { u64(16) } else { n }
	for b := int(m) - 1; b >= 0; b-- {
		r := vgc_pace_rec(b)
		if !r.ok {
			continue
		}
		println('${tag}: cycle ${r.cycle} marked_mb=${r.marked / (1024 * 1024)} lns_mb=${r.lns / (1024 * 1024)} prev_mb=${r.prev / (1024 * 1024)} since_mb=${r.since / (1024 * 1024)} pause_us=${r.pause / 1000} interval_us=${r.interval / 1000} threads=${r.threads} one=${r.one} forced=${r.forced} burst=${r.burst} extra_mb=${r.extra / (1024 * 1024)}')
	}
}
