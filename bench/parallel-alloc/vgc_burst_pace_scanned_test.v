// vgc_burst_pace_scanned_test.v — (c) of https://github.com/cx-home/cx-core-code/issues/273 P5's
// red/green (design-core273d, issuecomment-7358147333; design-core273e's r2 review): the same burst
// made of 64-byte nodes holding a pointer (80 MB live, 4 threads add 320 MB: several cycles over the
// big-live bound of 64 MB and 8 MB a thread) -> the growth term after every cycle equals today's, the
// big-live cap included (cx-examples#249: binary-trees 21 [par] builds a pointer graph over a big
// live set on many threads). The burst lift is for large pointer-free bytes only, so a burst of
// small scanned objects computes the head's term by construction.
//
//   ../../v -gc vgc test bench/parallel-alloc/vgc_burst_pace_scanned_test.v
module main

const mb = 1024 * 1024
const live_mb = 80
const burst_mb = 320
const nthreads = 4

struct Node {
	next &Node = unsafe { nil }
	a    u64
	b    u64
	c    u64
	d    u64
	e    u64
	f    u64
}

const node_bytes = 64

fn build(n int) &Node {
	mut head := &Node(unsafe { nil })
	for i in 0 .. n {
		head = &Node{
			next: head
			a:    u64(i)
		}
	}
	return head
}

fn count(h &Node) int {
	mut n := 0
	mut p := unsafe { h }
	for p != unsafe { nil } {
		n++
		p = p.next
	}
	return n
}

// today_extra: the head's growth term from one cycle's inputs, by hand (vgc_burst_pace_test.v)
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

fn test_a_burst_of_small_scanned_nodes_paces_as_today() {
	base := build(live_mb * mb / node_bytes)
	gc_collect()
	n0 := vgc_pace_count()
	b0 := vgc_burst_cycle_count()
	per := burst_mb * mb / node_bytes / nthreads
	mut ths := []thread &Node{}
	for _ in 0 .. nthreads {
		ths << spawn build(per)
	}
	outs := ths.wait()
	n1 := vgc_pace_count()
	k := vgc_pace_knobs()
	mut seen := 0
	mut capped := 0
	mut bursts := 0
	mut bad := []string{}
	for back in 0 .. 16 {
		if u64(back) >= n1 - n0 {
			break
		}
		r := vgc_pace_rec(back)
		if !r.ok {
			break
		}
		seen++
		want := today_extra(r, k)
		if r.burst {
			bursts++
		}
		if !r.one && r.threads > 1 && r.marked >= k.big_live_bytes
			&& r.marked >= u64(r.threads) * k.big_live_thread_bytes {
			capped++
		}
		println('vgc_burst_pace_scanned: cycle ${r.cycle} marked_mb=${r.marked / mb} lns=${r.lns} prev_mb=${r.prev / mb} since_mb=${r.since / mb} pause_us=${r.pause / 1000} interval_us=${r.interval / 1000} threads=${r.threads} one=${r.one} burst=${r.burst} extra=${r.extra} today=${want}')
		if r.extra != want {
			bad << 'cycle ${r.cycle}: ${r.extra} != ${want} (burst=${r.burst})'
		}
	}
	mut kept := 0
	for o in outs {
		kept += count(o)
	}
	println('vgc_burst_pace_scanned: cycles=${seen} burst_goals=${vgc_burst_cycle_count() - b0} bursts_in_window=${bursts} capped=${capped} kept=${kept} base=${count(base)}')
	assert kept == per * nthreads
	assert seen > 0, 'no collection during a ${burst_mb} MB burst of scanned nodes'
	assert bad.len == 0, 'a burst of small scanned objects changed the growth term: ${bad}'
}
