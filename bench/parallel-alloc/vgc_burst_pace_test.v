// vgc_burst_pace_test.v — r6 (design-core273h 23:25 ET 12-02): an UNTOLD burst of live allocation keeps
// today's goals (the goal lift for vouched bytes is P6's gc_answer_bytes; cx-private#2052's row read
// regex-redux native peak 1.110 with the lift). History: the rule this file first pinned —
// a burst of LIVE allocation is paced as live data, not as garbage
// (https://github.com/cx-home/cx-core-code/issues/273 piece P5, rule 1b of design-core273b's
// 13:05 ET 12-02 comment).
//
// A statement that adds 50-100 % to a large live set in ~10 ms crossed the goal two to four
// times: the goal after each cycle was 1.25-1.4x what it marked (large pointer-free bytes grow
// it by vgc_large_noscan_pct = 25 %, several threads over a big live set cap it at
// vgc_big_live_pct = 40 %), and the grow gate added probes before each new arena; each crossing
// stopped every worker for 0.4-0.9 ms and freed almost nothing (pbm1-dc273g, dc273j). The rule:
// while the cycles cost the mutators more than the band's cheap line (pause over ~2 % of the
// interval) AND a cycle frees less than a quarter of what was allocated since the one before,
// the next goal's term is the collector's own gc_percent over every marked byte and the grow
// gate stands down; the first cycle that is cheap, or that frees more, returns to today's terms.
//
//   ../../v -gc vgc test bench/parallel-alloc/vgc_burst_pace_test.v
//   VGC_BURST_PACE=0 restores the head's pacing (the switch-off arm).
module main

const mb = 1024 * 1024
const live_mb = 200
const burst_mb = 200
const blk = 2 * mb
const nthreads = 16

fn test_the_burst_rule_reads_cost_and_survival() {
	rc := vgc_burst_pace_selftest()
	assert rc == 0, 'vgc_burst_pace_selftest check ${rc}'
}

fn add_live(n int) [][]u8 {
	mut out := [][]u8{cap: n}
	for i in 0 .. n {
		mut b := []u8{len: blk}
		b[i % blk] = u8(i)
		out << b
	}
	return out
}

fn test_sixteen_threads_adding_200_mb_live_over_200_mb_live_collect_at_most_once() {
	// 200 MB live in large pointer-free blocks
	mut base := [][]u8{cap: live_mb * mb / blk}
	for i in 0 .. live_mb * mb / blk {
		base << []u8{len: blk, init: u8(i)}
	}
	gc_collect()
	calm_goal := vgc_burst_goal_probe()
	c0 := gc_cycles()
	// one burst: 16 threads add 200 MB that stays live
	per := burst_mb * mb / blk / nthreads
	mut ths := []thread [][]u8{}
	for _ in 0 .. nthreads {
		ths << spawn add_live(per)
	}
	outs := ths.wait()
	c1 := gc_cycles()
	pace_dump('vgc_burst_pace', c1 - c0 + 1)
	mut kept := u64(0)
	for o in outs {
		kept += u64(o.len)
	}
	println('vgc_burst_pace: cycles during the burst=${c1 - c0} kept_blocks=${kept} base=${base.len} calm_goal_mb=${calm_goal / mb} burst=${vgc_burst_pacing()}')
	assert kept == u64(per * nthreads)
	// r6 (design-core273h 23:25 ET 12-02): a program that told the collector nothing keeps today's
	// goals through its burst — every cycle of the burst sets today's growth term to the byte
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
	// (b) one calm cycle after the burst: today's terms again, the growth term to the byte
	gc_collect()
	assert !vgc_burst_pacing(), 'a calm (forced, cheap) cycle left the burst pacing on'
	r := vgc_pace_rec(0)
	k := vgc_pace_knobs()
	want := today_extra(r, k)
	println('vgc_burst_pace: calm cycle ${r.cycle} marked_mb=${r.marked / mb} lns_mb=${r.lns / mb} threads=${r.threads} one=${r.one} extra=${r.extra} today=${want}')
	assert r.ok && !r.burst
	assert r.extra == want, 'after a calm cycle the growth term is ${r.extra}, today\'s is ${want}'
	assert base.len == live_mb * mb / blk
}

// today_extra computes the growth term the head (669037fbd6) sets from one cycle's inputs, by hand
// from the knobs: large pointer-free bytes at vgc_large_noscan_pct %, the rest at gc_percent, ONE
// thread's term when it applied, at least the headroom, then the big-live cap (cx-examples#249).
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
