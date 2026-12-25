// vgc_pace_small_goal_test.v — two threads that both allocate keep the several-thread base at
// 200 % of the marked set while the goal is under vgc_several_small_goal (4 MB), and drop to
// vgc_several_base_pct (100 %) above it (https://github.com/cx-home/v/issues/95, slice S4:
// https://github.com/cx-home/v/issues/95#issuecomment-8052353056).
//
// cx-platform-xap 58's program at 40,000 acts takes 99.6 % of its collections where the goal is
// under 4 MB (marked set under 2 MB) and sets its peak in the 1 to 5 cycles above it. S3's flat
// 100 % halved the headroom of every one of them: 1.83 x the collections, +5 % user CPU, for a
// peak only the top cycles decide. The goal by the marked set m of a several-thread cycle:
//   m under 1.33 MB   3 x m            (200 %, the rule before S3)
//   1.33 to 2 MB      4 MB             (the cap)
//   2 MB and over     2 x m            (100 %, S3: vgc_pace_small_live_test.v grades it)
// Bars, by the band the cycle's marked set is in (L = 1,050 to 1,300 KB, M = 1,500 to 1,900 KB,
// H = 2,048 KB and over; under 1,024 KB the 1 MB low clamp is the headroom at 100 %):
//   - default: L's median goal is 2.7 x marked or more; M's median goal is 3.9 to 4.3 MB;
//     H's highest goal is at most 2.2 x the highest marked set;
//   - VGC_SEVERAL_SMALL_GOAL_KB=0 (S3 as it landed): L's and M's median goal at most 2.2 x marked;
//   - VGC_SEVERAL_BASE_PCT=200 (the rule before S3): L's and M's median 2.7 x or more (the cap
//     never lowers a base), H's highest goal 2.5 x the highest marked set or more;
//   - one allocating thread over the same saw: the knob changes nothing (the highest goal and the
//     number of cycles with VGC_SEVERAL_SMALL_GOAL_KB=0 are within 3 % of the default's).
//
// Run: ./v test bench/parallel-alloc/vgc_pace_small_goal_test.v
module main

import os

const g_block = 512
const g_low = 512 * 1024 / g_block // the saw's bottom, in blocks: the marked set at the bottom is under band L
const g_top = 3 * 1024 * 1024 / g_block // and its top
const g_saws = 32
const g_garbage = 6 // garbage blocks for each block kept
// rounds of arithmetic a kept block: a collection stays far under 1/50 of an interval, so the
// goal rests at the floor this file grades. -prod runs the rounds several times faster and the
// band then lifts the goal off the floor (S3's rule read 2.48 x marked in L where its floor is
// 2 x): more rounds there keep the interval
const g_work = $if prod { 36000 } $else { 6000 }

fn g_spin(seed u64) u64 {
	mut x := seed | 1
	for _ in 0 .. g_work {
		x ^= x << 13
		x ^= x >> 7
		x ^= x << 17
	}
	return x
}

// g_helper allocates garbage alone, as fast as it computes, until told to stop
fn g_helper(stop chan bool) u64 {
	mut acc := u64(3)
	for {
		select {
			_ := <-stop {
				return acc
			}
			else {}
		}
		for i in 0 .. g_garbage {
			b := []u64{len: g_block / 8, init: acc + u64(index + i)}
			acc += b[3] & 7
		}
		acc += g_spin(acc) & 1
	}
	return acc
}

fn g_child(threads int) {
	stop := chan bool{cap: 1}
	mut hs := []thread u64{}
	if threads > 1 {
		hs << spawn g_helper(stop)
	}
	mut acc := u64(1)
	mut live := [][]u64{cap: g_top}
	for _ in 0 .. g_saws {
		for live.len < g_top {
			live << []u64{len: g_block / 8, init: acc + u64(index)}
			for i in 0 .. g_garbage {
				b := []u64{len: g_block / 8, init: acc + u64(index + i)}
				acc += b[5] & 7
			}
			acc += g_spin(acc) & 1
		}
		for i in g_low .. live.len {
			live[i] = []u64{}
		}
		live.trim(g_low)
	}
	for h in hs {
		stop <- true
		acc += h.wait()
	}
	println('CHILD goal acc=${acc} live=${live.len}')
}

struct Bands {
mut:
	l          []u64 // goal x 100 / marked of each several-thread cycle whose marked set is in L
	m          []u64 // the same in M
	m_goal     []u64 // goal KB of each several-thread cycle in M
	h_lines    int   // cycles that marked 2,048 KB or more
	h_marked   u64   // their highest marked set, KB
	h_goal     u64   // their highest goal, KB
	lines      int   // all cycles
	one        int   // of which paced as one thread
	goal_max   u64   // KB, all cycles
}

fn g_median(a []u64) u64 {
	if a.len == 0 {
		return 0
	}
	mut s := a.clone()
	s.sort()
	return s[s.len / 2]
}

fn g_read(env string, threads int) Bands {
	exe := os.executable()
	r := os.execute('${env} VGC_PSG_CHILD=${threads} VGC_GCTRACE=2 ${os.quoted_path(exe)}')
	assert r.exit_code == 0, r.output
	assert r.output.contains('CHILD goal'), r.output
	mut b := Bands{}
	mut one := false
	for line in r.output.split_into_lines() {
		if !line.starts_with('[gc ') {
			continue
		}
		if line.contains('] pace nt=') {
			one = line.all_after(' one=').int() == 1
		}
		if !line.contains('] mem ') {
			continue
		}
		goal := line.all_after(' goal=').all_before('KB').u64()
		marked := line.all_after(' tmarked=').all_before('KB').u64()
		b.lines++
		if one {
			b.one++
		}
		if goal > b.goal_max {
			b.goal_max = goal
		}
		if marked == 0 || (one && threads > 1) {
			continue
		}
		if marked >= 1050 && marked <= 1300 {
			b.l << goal * 100 / marked
		} else if marked >= 1500 && marked <= 1900 {
			b.m << goal * 100 / marked
			b.m_goal << goal
		} else if marked >= 2048 {
			b.h_lines++
			if marked > b.h_marked {
				b.h_marked = marked
			}
			if goal > b.h_goal {
				b.h_goal = goal
			}
		}
	}
	return b
}

fn test_several_threads_keep_twice_marked_of_headroom_under_the_small_goal() {
	child := os.getenv('VGC_PSG_CHILD')
	if child != '' {
		g_child(child.int())
		return
	}
	d := g_read('', 2)
	z := g_read('VGC_SEVERAL_SMALL_GOAL_KB=0', 2)
	w := g_read('VGC_SEVERAL_BASE_PCT=200', 2)
	println('SMALL_GOAL default: cycles=${d.lines} one1=${d.one} L n=${d.l.len} median=${g_median(d.l)}% M n=${d.m.len} median=${g_median(d.m)}% goal=${g_median(d.m_goal)}KB H n=${d.h_lines} marked_max=${d.h_marked}KB goal_max=${d.h_goal}KB')
	println('SMALL_GOAL knob 0:  cycles=${z.lines} one1=${z.one} L n=${z.l.len} median=${g_median(z.l)}% M n=${z.m.len} median=${g_median(z.m)}% goal=${g_median(z.m_goal)}KB H n=${z.h_lines} marked_max=${z.h_marked}KB goal_max=${z.h_goal}KB')
	println('SMALL_GOAL pct 200: cycles=${w.lines} one1=${w.one} L n=${w.l.len} median=${g_median(w.l)}% M n=${w.m.len} median=${g_median(w.m)}% goal=${g_median(w.m_goal)}KB H n=${w.h_lines} marked_max=${w.h_marked}KB goal_max=${w.h_goal}KB')
	for name, b in {
		'default': d
		'knob 0':  z
		'pct 200': w
	} {
		assert b.l.len >= 8, '${name}: only ${b.l.len} several-thread cycles marked 1,050 to 1,300 KB'
		assert b.m.len >= 8, '${name}: only ${b.m.len} several-thread cycles marked 1,500 to 1,900 KB'
		assert b.h_lines >= 8, '${name}: only ${b.h_lines} several-thread cycles marked 2,048 KB or more'
		assert b.one * 10 <= b.lines, '${name}: ${b.one} of ${b.lines} cycles paced as one thread'
	}
	// the default: 200 % under the small goal, the cap, then 100 %
	assert g_median(d.l) >= 270, 'default: goal ${g_median(d.l)} % of marked at 1,050 to 1,300 KB: under 2.7 x, the small-goal term was not the base'
	assert g_median(d.m_goal) >= 3900 && g_median(d.m_goal) <= 4300, 'default: goal ${g_median(d.m_goal)} KB at 1,500 to 1,900 KB marked: not the 4 MB cap'
	assert d.h_goal * 10 <= d.h_marked * 22, 'default: goal ${d.h_goal} KB over ${d.h_marked} KB marked: more than 2.2 x above the small goal'
	// the knob at 0: S3 as it landed
	assert g_median(z.l) <= 220, 'VGC_SEVERAL_SMALL_GOAL_KB=0: goal ${g_median(z.l)} % of marked at 1,050 to 1,300 KB: over 2.2 x'
	assert g_median(z.m) <= 220, 'VGC_SEVERAL_SMALL_GOAL_KB=0: goal ${g_median(z.m)} % of marked at 1,500 to 1,900 KB: over 2.2 x'
	assert z.h_goal * 10 <= z.h_marked * 22, 'VGC_SEVERAL_SMALL_GOAL_KB=0: goal ${z.h_goal} KB over ${z.h_marked} KB marked: more than 2.2 x'
	// 200 %: the rule before S3, with or without the small-goal term
	assert g_median(w.l) >= 270, 'VGC_SEVERAL_BASE_PCT=200: goal ${g_median(w.l)} % of marked at 1,050 to 1,300 KB: under 2.7 x'
	assert g_median(w.m) >= 270, 'VGC_SEVERAL_BASE_PCT=200: goal ${g_median(w.m)} % of marked at 1,500 to 1,900 KB: under 2.7 x, the cap lowered a 200 % base'
	assert w.h_goal * 10 >= w.h_marked * 25, 'VGC_SEVERAL_BASE_PCT=200: goal ${w.h_goal} KB over ${w.h_marked} KB marked: under 2.5 x'
}

fn test_one_allocating_thread_does_not_read_the_small_goal() {
	if os.getenv('VGC_PSG_CHILD') != '' {
		return
	}
	d := g_read('', 1)
	z := g_read('VGC_SEVERAL_SMALL_GOAL_KB=0', 1)
	println('SMALL_GOAL one thread: default cycles=${d.lines} one1=${d.one} goal_max=${d.goal_max}KB; knob 0 cycles=${z.lines} one1=${z.one} goal_max=${z.goal_max}KB')
	assert d.one * 10 >= d.lines * 9, 'only ${d.one} of ${d.lines} cycles paced as one thread: the one-thread pacer was not graded'
	assert z.one * 10 >= z.lines * 9, 'VGC_SEVERAL_SMALL_GOAL_KB=0: only ${z.one} of ${z.lines} cycles paced as one thread'
	assert d.goal_max * 100 <= z.goal_max * 103 && z.goal_max * 100 <= d.goal_max * 103, 'one thread: highest goal ${d.goal_max} KB at the default against ${z.goal_max} KB with the knob at 0'
	assert d.lines * 100 <= z.lines * 103 && z.lines * 100 <= d.lines * 103, 'one thread: ${d.lines} cycles at the default against ${z.lines} with the knob at 0'
}
