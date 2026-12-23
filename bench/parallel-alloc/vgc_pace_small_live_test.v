// vgc_pace_small_live_test.v — two threads that both allocate over a small live set pace the goal
// at twice the marked set, not three times it (https://github.com/cx-home/v/issues/143, slice S3).
//
// cx-platform-xap 58's program at 40,000 acts: the emitting thread and the journal's follower
// allocate 58 % and 42 % of every interval's bytes (89 stops, the second thread never under 36 %),
// the marked set saws 0.7 -> 2.8 MB with the journal's window, its collections are cheap, and the
// several-thread floor, 2 x marked, carried the goal to 3 x: 8.5 MB at the 2.8 MB top, all of it
// carved and resident.
// Bars, over the cycles that marked 2 MB or more (under it the 1 MB low clamp is the headroom):
//   - every pace line reads several threads (one=0), so the several-thread floor is what is graded;
//   - the highest goal is at most 2.2 x the highest marked set;
//   - VGC_SEVERAL_BASE_PCT=200 (the floor as it was) reads 2.5 x or more, so the run exercises it.
//
// Run: ./v test bench/parallel-alloc/vgc_pace_small_live_test.v
module main

import os

const s_block = 512
const s_low = 1024 * 1024 / s_block // the saw's bottom, in blocks
const s_top = 3 * 1024 * 1024 / s_block // and its top
const s_saws = 24
const s_garbage = 6 // garbage blocks for each block kept
const s_work = 6000 // rounds of arithmetic a kept block: a collection stays far under 1/50 of an interval

fn work(seed u64) u64 {
	mut x := seed | 1
	for _ in 0 .. s_work {
		x ^= x << 13
		x ^= x >> 7
		x ^= x << 17
	}
	return x
}

// helper allocates garbage alone, as fast as it computes, until told to stop
fn helper(stop chan bool) u64 {
	mut acc := u64(3)
	for {
		select {
			_ := <-stop {
				return acc
			}
			else {}
		}
		for i in 0 .. s_garbage {
			b := []u64{len: s_block / 8, init: acc + u64(index + i)}
			acc += b[3] & 7
		}
		acc += work(acc) & 1
	}
	return acc
}

fn child_saw() {
	stop := chan bool{cap: 1}
	h := spawn helper(stop)
	mut acc := u64(1)
	mut live := [][]u64{cap: s_top}
	for _ in 0 .. s_saws {
		for live.len < s_top {
			live << []u64{len: s_block / 8, init: acc + u64(index)}
			for i in 0 .. s_garbage {
				b := []u64{len: s_block / 8, init: acc + u64(index + i)}
				acc += b[5] & 7
			}
			acc += work(acc) & 1
		}
		for i in s_low .. live.len {
			live[i] = []u64{}
		}
		live.trim(s_low)
	}
	stop <- true
	acc += h.wait()
	println('CHILD saw acc=${acc} live=${live.len}')
}

struct Saw {
	marked_max u64 // KB
	goal_max   u64 // KB
	lines      int // cycles that marked 2 MB or more
	one        int // of which paced as one thread
}

fn read_saw(env string) Saw {
	exe := os.executable()
	r := os.execute('${env} VGC_PSL_CHILD=saw VGC_GCTRACE=2 ${os.quoted_path(exe)}')
	assert r.exit_code == 0, r.output
	assert r.output.contains('CHILD saw'), r.output
	mut marked_max := u64(0)
	mut goal_max := u64(0)
	mut n := 0
	mut ones := 0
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
		if marked < 2048 {
			continue
		}
		n++
		if one {
			ones++
		}
		if marked > marked_max {
			marked_max = marked
		}
		if goal > goal_max {
			goal_max = goal
		}
	}
	return Saw{marked_max, goal_max, n, ones}
}

fn test_two_allocating_threads_over_a_small_live_set_pace_at_twice_marked() {
	if os.getenv('VGC_PSL_CHILD') == 'saw' {
		child_saw()
		return
	}
	s := read_saw('')
	w := read_saw('VGC_SEVERAL_BASE_PCT=200')
	println('SMALL_LIVE_TWO_THREADS cycles=${s.lines} one1=${s.one} marked_max=${s.marked_max}KB goal_max=${s.goal_max}KB (VGC_SEVERAL_BASE_PCT=200: cycles=${w.lines} one1=${w.one} marked_max=${w.marked_max}KB goal_max=${w.goal_max}KB)')
	assert s.lines >= 20, 'only ${s.lines} cycles marked 2 MB or more: the run did not exercise the pacer'
	assert s.one * 10 <= s.lines, '${s.one} of ${s.lines} cycles paced as one thread: the several-thread floor was not graded'
	assert s.goal_max * 10 <= s.marked_max * 22, 'goal ${s.goal_max} KB over ${s.marked_max} KB marked: more than 2.2 x'
	assert w.goal_max * 10 >= w.marked_max * 25, 'VGC_SEVERAL_BASE_PCT=200 read ${w.goal_max} KB over ${w.marked_max} KB marked: under 2.5 x, the floor was never the term'
}
