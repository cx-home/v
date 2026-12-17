// vgc_pace_share_test.v — a thread counts as an allocating thread only when its bytes since
// the last stop are at least a tenth of the largest thread's
// (https://github.com/cx-home/cx-core-code/issues/414, DESIGN-414).
//
// The store's pages of 200 (`none` / `full`, 3,072k and 6,144k) read 1.5-2.5 MB over `barrier`:
// a fold, seal or checkpoint beside the one writer allocates 64 KB or more between two stops,
// the pacer counts two allocating threads and leaves the one-thread headroom for the
// several-thread one, though the second thread's share is a few percent of the interval.
// Bars:
//   - one thread allocating, a second allocating at most ~5 % of the bytes in bursts (256 KB
//     each, so over the 64 KB count and under the ~1 MB stamp), over 40 collections or more:
//     every VGC_GCTRACE=2 pace line after the first two collections reads one=1, and its
//     acct= is 1 (VGC_ACCT_SHARE_DIV=0, the count as it was, reads one=0 on some line, so
//     the run exercises the rule);
//   - eight threads with equal shares still read as several: over the middle of their run (from
//     the third collection after they start, before the last quarter of the pace lines, while
//     all eight still churn), one=0 and acct= 6 or more on nine pace lines in ten.
// The pure rule is graded by vgc_acct_share_test.v (vgc_acct_share_selftest).
//
// Run: ./v test bench/parallel-alloc/vgc_pace_share_test.v
module main

import os

const s_live_bytes = 16 * 1024 * 1024
const s_block_bytes = 512
const s_churn_bytes = 4096
const s_main_mb = 1600 // the writer's churn: 60+ collections of a 16 MB live set in either regime
const s_burst_every = 8 * 1024 * 1024 // a burst for each 8 MB the writer allocates
const s_burst_allocs = 64 // 64 x 4 KB = 256 KB a burst: ~3 % of the writer's bytes
const s_eight = 8
const s_idle_rounds = 24 // https://github.com/cx-home/v/issues/123: short intervals, each beside a burst
const s_idle_writer = 2 * 1024 * 1024 // the writer's interval before the short one
const s_idle_burst = 24 // 24 x 4 KB = 96 KB: over the 64 KB floor, under a tenth of the 2 MB before
const s_idle_short = 32 // the writer's short interval: 32 x 4 KB = 128 KB (over the floor, under 10 x 96 KB)
const s_eight_mb = 400 // each of the eight threads' churn: ~60 collections

struct PaceLine {
	cycle int
	nt    int
	acct  int
	one   int
}

fn pace_lines(out string) []PaceLine {
	mut r := []PaceLine{}
	for line in out.split_into_lines() {
		if !line.starts_with('[gc ') || !line.contains('] pace nt=') {
			continue
		}
		cycle := line[4..].all_before(']').int()
		nt := line.all_after('pace nt=').all_before(' ').int()
		acct := line.all_after(' acct=').all_before(' ').int()
		one := line.all_after(' one=').all_before(' ').int()
		r << PaceLine{cycle, nt, acct, one}
	}
	return r
}

fn burster(ch chan int) u64 {
	mut acc := u64(0)
	for {
		v := <-ch or { break }
		if v < 0 {
			break
		}
		mut keep := [][]u8{cap: s_burst_allocs}
		for k in 0 .. s_burst_allocs {
			keep << []u8{len: s_churn_bytes, init: u8(index + k)}
		}
		for b in keep {
			acc += b[7]
		}
	}
	return acc
}

fn live_set() [][]u64 {
	mut live := [][]u64{cap: s_live_bytes / s_block_bytes}
	for i in 0 .. s_live_bytes / s_block_bytes {
		live << []u64{len: s_block_bytes / 8, init: u64(index + i)}
	}
	return live
}

fn child_one() {
	live := live_set()
	ch := chan int{cap: 4}
	h := spawn burster(ch)
	mut acc := u64(0)
	mut since := 0
	mut ring := [][]u8{len: 8}
	n := s_main_mb * 1024 * 1024 / s_churn_bytes
	for i in 0 .. n {
		b := []u8{len: s_churn_bytes, init: u8(index + i)}
		acc += b[5]
		ring[i & 7] = b
		since += s_churn_bytes
		if since >= s_burst_every {
			since = 0
			ch <- 1
		}
	}
	ch <- -1
	acc += h.wait()
	mut kept := u64(0)
	for blk in live {
		kept += blk[1] & 1
	}
	println('CHILD one kept=${kept} acc=${acc} ring=${ring.len}')
}

fn churner(id int) u64 {
	mut acc := u64(id)
	mut ring := [][]u8{len: 8}
	for i in 0 .. s_eight_mb * 1024 * 1024 / s_churn_bytes {
		b := []u8{len: s_churn_bytes, init: u8(index + i)}
		acc += b[3]
		ring[i & 7] = b
	}
	return acc + u64(ring.len)
}

fn child_eight() {
	live := live_set()
	gc_collect()
	println('EIGHT-START') // the pace lines before it are the one-thread build of the live set
	mut hs := []thread u64{cap: s_eight}
	for t in 0 .. s_eight {
		hs << spawn churner(t)
	}
	mut acc := u64(0)
	for h in hs {
		acc += h.wait()
	}
	mut kept := u64(0)
	for blk in live {
		kept += blk[1] & 1
	}
	println('CHILD eight kept=${kept} acc=${acc}')
}

fn run_child(mode string, env string) string {
	exe := os.executable()
	r := os.execute('${env} VGC_PSH_CHILD=${mode} VGC_GCTRACE=2 ${os.quoted_path(exe)}')
	assert r.exit_code == 0, r.output
	assert r.output.contains('CHILD ${mode}'), r.output
	return r.output
}

fn test_a_small_second_allocator_keeps_the_one_thread_headroom() {
	if os.getenv('VGC_PSH_CHILD') == 'one' {
		child_one()
		return
	}
	if os.getenv('VGC_PSH_CHILD') != '' {
		return
	}
	lines := pace_lines(run_child('one', ''))
	mut several := 0
	mut acct_over := 0
	mut n := 0
	for p in lines {
		if p.cycle < 2 {
			continue
		}
		n++
		if p.one != 1 {
			several++
		}
		if p.acct > 1 {
			acct_over++
		}
	}
	head := pace_lines(run_child('one', 'VGC_ACCT_SHARE_DIV=0'))
	mut head_several := 0
	for p in head {
		if p.cycle >= 2 && p.one != 1 {
			head_several++
		}
	}
	println('ONE_WRITER_PLUS_BURSTS pace_lines=${n} one0=${several} acct_over1=${acct_over} (VGC_ACCT_SHARE_DIV=0: ${head.len} lines, one0=${head_several})')
	assert several == 0, '${several} of ${n} pace lines read several threads: a ~3 % second allocator took the one-thread headroom'
	assert acct_over == 0, '${acct_over} of ${n} pace lines counted the ~3 % allocator (acct > 1)'
	assert n >= 40, 'only ${n} pace lines after the first two collections: the run did not exercise the pacer'
	assert head_several > 0, 'VGC_ACCT_SHARE_DIV=0 read one=1 on every line: the bursts never reached the 64 KB count'
}

fn test_eight_equal_threads_still_read_as_several() {
	if os.getenv('VGC_PSH_CHILD') == 'eight' {
		child_eight()
		return
	}
	if os.getenv('VGC_PSH_CHILD') != '' {
		return
	}
	// https://github.com/cx-home/v/issues/136: the share rule is read on the count between two stops
	// (VGC_ACCT_WINDOW_MS=0); the window's count stands a window behind at the workers' start
	lines := pace_lines(run_child('eight', 'VGC_ACCT_WINDOW_MS=0').all_after('EIGHT-START'))
	mut n := 0
	mut ok := 0
	mut seen := []string{}
	for i, p in lines {
		if i < 2 || i * 4 >= lines.len * 3 {
			continue
		}
		n++
		if p.one == 0 && p.acct >= 6 {
			ok++
		}
		seen << '${p.cycle}:nt${p.nt}/a${p.acct}/o${p.one}'
	}
	println('EIGHT_EQUAL pace_lines=${n} several_acct6=${ok} of ${lines.len}')
	assert n >= 20, 'only ${n} pace lines in the middle of the run'
	assert ok * 10 >= n * 9, '${ok} of ${n} pace lines read eight equal threads as several (acct >= 6): ${seen}'
}

// https://github.com/cx-home/v/issues/123 (store 158 none at 3,072k, [gc 1105]): the writer
// allocates 2 MB, a stop, then a short interval: the writer allocates 128 KB while a second thread
// bursts 96 KB, then the next stop. Read over that one interval the helper's 96 KB is more than a
// tenth of the writer's 128 KB and the process paces as several (and the exit rule holds it 16 more
// collections); read over the last two intervals the writer's 2 MB stands.
fn idle_burster(gch chan int, done chan int) u64 {
	mut acc := u64(0)
	for {
		v := <-gch or { break }
		if v < 0 {
			break
		}
		mut keep := [][]u8{cap: s_idle_burst}
		for k in 0 .. s_idle_burst {
			keep << []u8{len: s_churn_bytes, init: u8(index + k)}
		}
		for b in keep {
			acc += b[3]
		}
		done <- 1
	}
	return acc
}

fn child_idle() {
	live := live_set()
	gch := chan int{cap: 1}
	done := chan int{cap: 1}
	h := spawn idle_burster(gch, done)
	mut acc := u64(0)
	mut ring := [][]u8{len: 8}
	println('IDLE-START') // the pace lines before it are the one-thread build of the live set
	for r in 0 .. s_idle_rounds {
		gc_collect()
		for i in 0 .. s_idle_writer / s_churn_bytes {
			b := []u8{len: s_churn_bytes, init: u8(index + i + r)}
			acc += b[5]
			ring[i & 7] = b
		}
		gc_collect() // ends the writer's 2 MB interval
		gch <- 1
		_ := <-done
		for i in 0 .. s_idle_short {
			b := []u8{len: s_churn_bytes, init: u8(index + i)}
			acc += b[6]
			ring[i & 7] = b
		}
		gc_collect() // ends the short interval: the writer's 128 KB, the helper's 96 KB
	}
	gch <- -1
	acc += h.wait()
	mut kept := u64(0)
	for blk in live {
		kept += blk[1] & 1
	}
	println('CHILD idle kept=${kept} acc=${acc} ring=${ring.len}')
}

fn test_a_short_interval_beside_a_burst_keeps_the_one_thread_headroom() {
	if os.getenv('VGC_PSH_CHILD') == 'idle' {
		child_idle()
		return
	}
	if os.getenv('VGC_PSH_CHILD') != '' {
		return
	}
	lines := pace_lines(run_child('idle', '').all_after('IDLE-START'))
	mut several := 0
	mut acct_over := 0
	for p in lines {
		if p.one != 1 {
			several++
		}
		if p.acct > 1 {
			acct_over++
		}
	}
	head := pace_lines(run_child('idle', 'VGC_ACCT_SHARE_DIV=0').all_after('IDLE-START'))
	mut head_several := 0
	for p in head {
		if p.one != 1 {
			head_several++
		}
	}
	println('SHORT_INTERVAL_BESIDE_BURST pace_lines=${lines.len} one0=${several} acct_over1=${acct_over} (VGC_ACCT_SHARE_DIV=0: ${head.len} lines, one0=${head_several})')
	assert lines.len >= s_idle_rounds * 3, 'only ${lines.len} pace lines: the explicit collections did not reach the pacer'
	assert several == 0, '${several} of ${lines.len} pace lines read several threads: a short interval beside a 96 KB burst took the one-thread headroom'
	assert acct_over == 0, '${acct_over} of ${lines.len} pace lines counted the burst beside a short interval (acct > 1)'
	assert head_several > 0, 'VGC_ACCT_SHARE_DIV=0 read one=1 on every line: the burst never reached the 64 KB count'
}
