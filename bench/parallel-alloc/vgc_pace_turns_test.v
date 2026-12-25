// vgc_pace_turns_test.v — threads that allocate in turns pace as one allocating thread
// (https://github.com/cx-home/cx-platform-agent/issues/117).
//
// cx's agent loop hands each tool call to a standing helper thread and waits for the answer. The
// two never run at the same time, and both pass the 64 KB count between two stops, so the pacer
// read two allocating threads and gave a 3 MB live set 12 MB of headroom, 0.8 MB before the
// helper: the gate's AI program peaked at 51.4 to 51.9 MB against 42.3 to 46.9.
// Bars:
//   - two threads that hand turns of 192 KB and 200 us to each other over channels: at least nine pace lines
//     in ten after the first two collections read one=1. With VGC_ACCT_PARKED=1, the count as
//     it was, at most half do, so the run exercises the rule;
//   - the same with one turn in four run at the same time (a server that finishes its answer's
//     bookkeeping while its client reads it): at least nine lines in ten after the first twenty
//     collections read one=1. One stop in several that finds both awake is a sample, not a rate;
//   - the same two threads running side by side still read as several (one=0) on nine pace lines
//     in ten over the middle of their run.
// The pure rule is graded by vgc_acct_awake_selftest.
//
// Run: ./v test bench/parallel-alloc/vgc_pace_turns_test.v
module main

import os
import time

const t_live_bytes = 3 * 1024 * 1024
const t_block_bytes = 512
const t_churn_bytes = 4096
const t_turn_allocs = 48 // 48 x 4 KB = 192 KB a turn, each side
const t_turn_us = 200 // and this much computing: a turn outlasts a channel's spin, so the other side parks
const t_turns = 3000 // ~1.1 GB of churn in all
const t_side_mb = 600 // each thread's churn when both run

struct PaceLine {
	cycle int
	acct  int
	one   int
}

fn pace_lines(out string) []PaceLine {
	mut r := []PaceLine{}
	for line in out.split_into_lines() {
		if !line.starts_with('[gc ') || !line.contains('] pace nt=') {
			continue
		}
		r << PaceLine{
			cycle: line[4..].all_before(']').int()
			acct:  line.all_after(' acct=').all_before(' ').int()
			one:   line.all_after(' one=').all_before(' ').int()
		}
	}
	return r
}

fn live_set() [][]u64 {
	mut live := [][]u64{cap: t_live_bytes / t_block_bytes}
	for i in 0 .. t_live_bytes / t_block_bytes {
		live << []u64{len: t_block_bytes / 8, init: u64(index + i)}
	}
	return live
}

fn churn(n int, seed int) u64 {
	mut acc := u64(seed)
	mut ring := [][]u8{len: 8}
	for i in 0 .. n {
		b := []u8{len: t_churn_bytes, init: u8(index + i)}
		acc += b[5]
		ring[i & 7] = b
	}
	return acc + u64(ring.len)
}

// turn: one side's part, its garbage and its computing
fn turn(seed int) u64 {
	mut acc := churn(t_turn_allocs, seed)
	end := time.sys_mono_now() + u64(t_turn_us) * 1000
	for time.sys_mono_now() < end {
		acc += acc >> 3
	}
	return acc
}

fn helper(ask chan int, answer chan int) u64 {
	mut acc := u64(0)
	for {
		v := <-ask or { break }
		if v < 0 {
			break
		}
		acc += turn(v)
		answer <- 1
	}
	return acc
}

fn kept_of(live [][]u64) u64 {
	mut kept := u64(0)
	for blk in live {
		kept += blk[1] & 1
	}
	return kept
}

fn child_turns(mode string, overlap int) {
	live := live_set()
	ask := chan int{cap: 1}
	answer := chan int{cap: 1}
	h := spawn helper(ask, answer)
	println('START')
	mut acc := u64(0)
	for t in 0 .. t_turns {
		if overlap > 0 && t % overlap == 0 {
			ask <- t
			acc += turn(t)
		} else {
			acc += turn(t)
			ask <- t
		}
		_ := <-answer
	}
	ask <- -1
	acc += h.wait()
	println('CHILD ${mode} kept=${kept_of(live)} acc=${acc}')
}

fn child_side() {
	live := live_set()
	println('START')
	n := t_side_mb * 1024 * 1024 / t_churn_bytes
	h := spawn churn(n, 1)
	mut acc := churn(n, 2)
	acc += h.wait()
	println('CHILD side kept=${kept_of(live)} acc=${acc}')
}

fn run_child(mode string, env string) []PaceLine {
	exe := os.executable()
	r := os.execute('${env} VGC_PT_CHILD=${mode} VGC_GCTRACE=2 ${os.quoted_path(exe)}')
	assert r.exit_code == 0, r.output
	assert r.output.contains('CHILD ${mode}'), r.output
	return pace_lines(r.output.all_after('START'))
}

fn ones(lines []PaceLine) int {
	mut n := 0
	for p in lines {
		if p.one == 1 {
			n++
		}
	}
	return n
}

fn test_the_rule() {
	if os.getenv('VGC_PT_CHILD') != '' {
		return
	}
	rc := vgc_acct_awake_selftest()
	assert rc == 0, 'vgc_acct_awake_selftest check ${rc}'
}

fn test_threads_that_take_turns_pace_as_one() {
	if os.getenv('VGC_PT_CHILD') == 'turns' {
		child_turns('turns', 0)
		return
	}
	if os.getenv('VGC_PT_CHILD') != '' {
		return
	}
	lines := run_child('turns', '')
	assert lines.len >= 40, 'only ${lines.len} pace lines: the run did not exercise the pacer'
	mid := lines[2..]
	one := ones(mid)
	before := run_child('turns', 'VGC_ACCT_PARKED=1')
	bmid := before[2..]
	bone := ones(bmid)
	println('TURNS pace_lines=${mid.len} one1=${one} (VGC_ACCT_PARKED=1: ${bmid.len} lines, one1=${bone})')
	assert one * 10 >= mid.len * 9, '${one} of ${mid.len} pace lines read one thread: two that take turns took the several-thread headroom'
	assert bone * 2 <= bmid.len, 'VGC_ACCT_PARKED=1 read one thread on ${bone} of ${bmid.len} lines: the run does not exercise the rule'
}

fn test_a_turn_in_four_run_together_still_paces_as_one() {
	if os.getenv('VGC_PT_CHILD') == 'laps' {
		child_turns('laps', 4)
		return
	}
	if os.getenv('VGC_PT_CHILD') != '' {
		return
	}
	lines := run_child('laps', '')
	assert lines.len >= 60, 'only ${lines.len} pace lines: the run did not exercise the pacer'
	mid := lines[20..]
	one := ones(mid)
	mut both := 0
	for p in mid {
		if p.acct > 1 {
			both++
		}
	}
	println('LAPS pace_lines=${mid.len} one1=${one} counted_two=${both}')
	assert one * 10 >= mid.len * 9, '${one} of ${mid.len} pace lines read one thread: a stop that finds both awake now and then took the several-thread headroom'
}

fn test_two_threads_side_by_side_still_read_as_several() {
	if os.getenv('VGC_PT_CHILD') == 'side' {
		child_side()
		return
	}
	if os.getenv('VGC_PT_CHILD') != '' {
		return
	}
	lines := run_child('side', '')
	mut n := 0
	mut several := 0
	for i, p in lines {
		if i < 4 || i * 4 >= lines.len * 3 {
			continue
		}
		n++
		if p.one == 0 {
			several++
		}
	}
	println('SIDE pace_lines=${n} one0=${several} of ${lines.len}')
	assert n >= 20, 'only ${n} pace lines in the middle of the run'
	assert several * 10 >= n * 9, '${several} of ${n} pace lines read two threads that run together as several'
}
