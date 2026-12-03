// vgc_burst_pace_one_test.v — P5 r4 (iii) (https://github.com/cx-home/cx-core-code/issues/273,
// design-core273f issuecomment-7365362060 S2, ruled 21:10 ET 12-02 on pc273-p5b's regex-redux
// read): ONE allocating thread keeps today's goals. P5's burst goal paces every marked byte at
// gc_percent; on a one-thread program (cx-private#2052's regex-redux, interpreted, fasta 2.5M)
// its burst cycles are ~99 % large pointer-free strings and the goal raised peak RSS +11 %
// (on 171.6-179.1 vs off 158.6 MB, dev1 arm64 x6) for no stop saved. While the pacer reads one
// allocating thread (vgc_paced_one, cx-home/v#62) no cycle takes a burst goal.
//
//   ../../v -gc vgc test bench/parallel-alloc/vgc_burst_pace_one_test.v
module main

const mb = 1024 * 1024
const blk = 2 * mb

fn test_one_thread_adding_200_mb_live_over_200_mb_live_takes_no_burst_goal() {
	mut base := [][]u8{cap: 100}
	for i in 0 .. 100 {
		base << []u8{len: blk, init: u8(i)}
	}
	gc_collect()
	b0 := vgc_burst_cycle_count()
	c0 := gc_cycles()
	mut more := [][]u8{cap: 100}
	for i in 0 .. 100 {
		mut b := []u8{len: blk}
		b[i % blk] = u8(i)
		more << b
	}
	c1 := gc_cycles()
	b1 := vgc_burst_cycle_count()
	r := vgc_pace_rec(0)
	println('vgc_burst_pace_one: cycles=${c1 - c0} burst_cycles=${b1 - b0} last: marked_mb=${r.marked / mb} lns_mb=${r.lns / mb} threads=${r.threads} one=${r.one} burst=${r.burst}')
	assert more.len == 100 && base.len == 100
	assert c1 > c0, 'the burst ran no collection: the test reads nothing'
	// r6b (design-core273h 23:25 ET 12-02): the burst flag moves nothing; one allocating thread's
	// cycles set today's growth term to the byte (the pacer's own one-thread term included)
	k := vgc_pace_knobs()
	m := if c1 - c0 > 16 { u64(16) } else { c1 - c0 }
	for bi in 0 .. int(m) {
		q := vgc_pace_rec(bi)
		if q.ok {
			assert q.extra == today_extra(q, k), 'one thread: cycle ${q.cycle} set ${q.extra}, today\'s is ${today_extra(q, k)}'
		}
	}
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
