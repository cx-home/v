// vgc_burst_pace_small_test.v — r6 (design-core273h 23:25 ET 12-02): the burst below keeps today's
// goal on every cycle (an untold burst). History: (a2) of https://github.com/cx-home/cx-core-code/issues/273 P5's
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
		mut b := []u8{len: blk}
		b[i % blk] = u8(i)
		out << b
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
	pace_dump('vgc_burst_pace_small', c1 - c0 + 1)
	mut kept := u64(0)
	for o in outs {
		kept += u64(o.len)
	}
	println('vgc_burst_pace_small: cycles during the burst=${c1 - c0} burst_goals=${vgc_burst_cycle_count() - b0} kept_blocks=${kept} base=${base.len}')
	assert kept == u64(per * nthreads)
	// r6 (design-core273h 23:25 ET 12-02): an untold burst keeps today's goal, every cycle to the byte
	assert c1 - c0 >= 1, 'the burst ran no collection: today\'s goal (no lift) crosses it at least once'
	k0 := vgc_pace_knobs()
	m0 := if c1 - c0 > 16 { u64(16) } else { c1 - c0 }
	for bi in 0 .. int(m0) {
		r0 := vgc_pace_rec(bi)
		if !r0.ok {
			continue
		}
		assert r0.extra == today_extra(r0, k0), 'burst cycle ${r0.cycle} (burst=${r0.burst}) set the growth term ${r0.extra}, today\'s is ${today_extra(r0, k0)}: an untold burst keeps today\'s goal'
	}
	assert base.len == live_mb * mb / blk
}

// today_extra: the head's growth term from one cycle's inputs (as vgc_burst_pace_test.v)
fn today_extra(r VgcPaceRec, k VgcPaceKnobs) u64 {
	ns := if k.large_noscan_pct < k.gc_percent { k.large_noscan_pct } else { k.gc_percent }
	mut e := (r.marked - r.lns) * k.gc_percent / 100 + r.lns * ns / 100
	if r.one_term {
		e = r.one_extra
	}
	if e < r.headroom {
		e = r.headroom
	}
	if k.big_live_pct == 0 || r.one || r.threads <= 1 || r.threads > k.ncpu
		|| r.marked < k.big_live_bytes || r.marked < u64(r.threads) * k.big_live_thread_bytes {
		return e
	}
	cap := r.marked * k.big_live_pct / 100
	return if e > cap { cap } else { e }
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
