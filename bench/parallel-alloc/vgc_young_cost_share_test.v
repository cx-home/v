// https://github.com/cx-home/v/issues/121 S2: under VGC_YOUNG=1 a run's share
// of the full cycle's headroom follows what its cycles cost (the doc at
// vgc_young_cost_share in vlib/builtin/vgc_d_vgc.c.v). young/page_loop.v keeps
// a 1.6 MB page live and drops an 80 KB answer a call: with the shares as
// before (VGC_YOUNG_COST_SHARE=0) a minor comes after each share and every
// run closes with a full; with the rule the minors wait for the full cycle's
// goal, so the loop collects less often, no trigger passes that goal
// (https://github.com/cx-home/v/issues/118's bound) and the heap's peak is the
// regime-off peak. A program whose minors are cheap against its own work
// keeps the shares it had.
module main

import os

fn build(name string) string {
	src := os.join_path(@DIR, name)
	exe := os.join_path(os.vtmp_dir(),
		'vgc_cost_share_${os.getpid()}_${os.file_name(name).all_before('.')}')
	r :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -cc cc -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, r.output
	return exe
}

fn done_line(out string) string {
	lines := out.split_into_lines().filter(it.starts_with('done calls='))
	assert lines.len == 1, out
	return lines[0]
}

fn num(line string, key string) u64 {
	return line.all_after(key).all_before(' ').all_before('KB').u64()
}

struct Read {
	cycles  int
	minors  int
	peak_kb u64
	runs    []string
}

fn read(exe string, env string) Read {
	r := os.execute('${env} VGC_GCTRACE=2 ${os.quoted_path(exe)}')
	assert r.exit_code == 0, r.output
	d := done_line(r.output)
	assert d.contains(' bad=0 '), r.output
	lines := r.output.split_into_lines()
	return Read{
		cycles:  lines.filter(it.starts_with('[gc ') && it.contains('] marked=')).len
		minors:  lines.filter(it.contains('] minor n=')).len
		peak_kb: num(d, 'peak_kb=')
		runs:    lines.filter(it.contains('] run full_marked='))
	}
}

fn test_the_step_rule() {
	assert vgc_minor_share_selftest() == 0
}

fn test_a_costly_run_waits_for_the_full_cycles_goal() {
	exe := build('young/page_loop.v')
	defer {
		os.rm(exe) or {}
	}
	old := read(exe, 'VGC_YOUNG=1 VGC_YOUNG_COST_SHARE=0')
	new := read(exe, 'VGC_YOUNG=1')
	off := read(exe, 'VGC_YOUNG=0')
	println('page_loop 3200 x 400: shares as before cycles=${old.cycles} minors=${old.minors} peak_kb=${old.peak_kb}; cost share cycles=${new.cycles} minors=${new.minors} peak_kb=${new.peak_kb}; regime off cycles=${off.cycles} peak_kb=${off.peak_kb}')
	assert old.minors > 0 && new.minors > 0
	// the red: the shares as before never widen
	assert old.runs.all(it.all_after('shift=').int() == 0), old.runs.join('\n')
	// the rule widened the share, and a cycle at the goal stayed a minor
	assert new.runs.any(it.all_after('shift=').int() > 0), new.runs.join('\n')
	assert new.runs.any(num(it, 'next=') == num(it, 'full_goal=') && it.contains('close=0 ')), new.runs.join('\n')
	// fewer collections: at most 7 for 10 of the shares as before
	assert new.cycles * 10 <= old.cycles * 7, 'cycles ${new.cycles} against ${old.cycles}'
	// no trigger of a run past the full cycle's goal, unless it is the full that closes it
	for l in new.runs {
		assert num(l, 'next=') <= num(l, 'full_goal=') || l.contains('close=1 '), l
	}
	// the peak is the regime-off peak (one answer and one span of slack)
	assert new.peak_kb <= off.peak_kb + off.peak_kb / 8 + 256, 'peak ${new.peak_kb} KB against ${off.peak_kb} KB with the regime off'
}

fn test_a_cheap_run_keeps_its_shares() {
	exe := build('young/page_loop.v')
	defer {
		os.rm(exe) or {}
	}
	// 200 ms of the program's own time a call: a cycle is under 1/80 of it (2.5 ms) and
	// far under 1/20 (10 ms) on a loaded box too
	slow := read(exe, 'VGC_YOUNG=1 CALLS=24 SLEEP_US=200000')
	base := read(exe, 'VGC_YOUNG=1 VGC_YOUNG_COST_SHARE=0 CALLS=24 SLEEP_US=200000')
	assert slow.minors > 0
	// the page's build before the first collection is the program's start-up, not its
	// loop: the first lines may read costly and widen the share; the loop halves it back
	// and it stays the old one
	assert slow.runs.len > 12, slow.runs.join('\n')
	assert slow.runs[slow.runs.len - 4..].all(it.all_after('shift=').int() == 0), slow.runs.join('\n')
	assert slow.cycles + 4 >= base.cycles, 'cycles ${slow.cycles} against ${base.cycles}'
}

// DESIGN-121 (5) addendum 1's red for the closing rule: a program whose every minor
// leaves garbage in the old part (young/old_grow.v: the last 4 answers stay alive, so
// about 320 KB turns over into the old part between two cycles) still gets its full
// cycles under the widened shares, and its heap does not grow with the number of
// minors: the peak at N, 4 N and 16 N calls is one peak.
fn test_an_old_part_that_grows_a_minor_still_gets_its_full() {
	exe := build('young/old_grow.v')
	defer {
		os.rm(exe) or {}
	}
	mut peaks := []u64{}
	for calls in [100, 400, 1600] {
		r := read(exe, 'VGC_YOUNG=1 HOLD=4 CALLS=${calls}')
		fulls := r.cycles - r.minors
		println('old_grow 3200 x ${calls} hold 4: cycles=${r.cycles} minors=${r.minors} fulls=${fulls} peak_kb=${r.peak_kb}')
		assert r.minors > 0
		// the rule was at work: a widened share
		assert r.runs.any(it.all_after('shift=').int() > 0), r.runs.join('\n')
		// the fulls follow the calls: at least one for every 16 calls (1.3 MB of answers,
		// 5 times the full cycle's headroom)
		assert fulls * 16 >= calls, 'fulls ${fulls} in ${calls} calls'
		// no trigger of a run past the full cycle's goal, unless it is the full that closes it
		for l in r.runs {
			assert num(l, 'next=') <= num(l, 'full_goal=') || l.contains('close=1 '), l
		}
		peaks << r.peak_kb
	}
	off := read(exe, 'VGC_YOUNG=0 HOLD=4 CALLS=1600')
	// one peak: 16 times the minors add at most one answer and one span of slack
	assert peaks[2] <= peaks[0] + 256, 'peak ${peaks[0]} KB at 100 calls, ${peaks[2]} KB at 1600'
	assert peaks[1] <= peaks[0] + 256, 'peak ${peaks[0]} KB at 100 calls, ${peaks[1]} KB at 400'
	// and it is the regime-off peak
	assert peaks[2] <= off.peak_kb + off.peak_kb / 8 + 256, 'peak ${peaks[2]} KB against ${off.peak_kb} KB with the regime off'
}

// one run's `run` lines: a run opens at the line a full cycle wrote (marked == full_marked)
fn runs_of(lines []string) [][]string {
	mut out := [][]string{}
	for l in lines {
		if out.len == 0 || num(l, ' marked=') == num(l, 'full_marked=') {
			out << []string{}
		}
		out[out.len - 1] << l
	}
	return out
}

// https://github.com/cx-home/v/issues/121 S2b: inside a run the full cycle's goal follows the
// pacer (the doc at vgc_young_run_goal). The full that opens a run of young/page_loop.v
// records its goal while the pacer's headroom is still small (256, then 512 KB); with the
// recorded goal held for the whole run (VGC_YOUNG_RUN_GOAL=0) the minors come closer and
// closer and the run closes after two or three; with the goal following the pacer the run
// has the room a full would have at that cycle, so its first runs hold more minors before
// the full that closes them, and the peak stays the regime-off peak.
fn test_a_runs_goal_follows_the_pacers_headroom() {
	exe := build('young/page_loop.v')
	defer {
		os.rm(exe) or {}
	}
	held := read(exe, 'VGC_YOUNG=1 VGC_YOUNG_RUN_GOAL=0')
	new := read(exe, 'VGC_YOUNG=1')
	off := read(exe, 'VGC_YOUNG=0')
	println('page_loop 3200 x 400: goal held cycles=${held.cycles} minors=${held.minors} peak_kb=${held.peak_kb}; goal follows cycles=${new.cycles} minors=${new.minors} peak_kb=${new.peak_kb}; regime off cycles=${off.cycles} peak_kb=${off.peak_kb}')
	// the red: every run holds one full goal
	for r in runs_of(held.runs) {
		assert r.all(num(it, 'full_goal=') == num(r[0], 'full_goal=')), r.join('\n')
	}
	// the goal rose inside a run, never fell, and never left the cost rule's 2 MB of headroom
	mut rose := 0
	for r in runs_of(new.runs) {
		for k in 1 .. r.len {
			assert num(r[k], 'full_goal=') >= num(r[k - 1], 'full_goal='), r.join('\n')
			if num(r[k], 'full_goal=') > num(r[0], 'full_goal=') {
				rose++
			}
		}
		last := r[r.len - 1]
		assert num(last, 'full_goal=') - num(last, 'full_marked=') <= 2048, last
	}
	assert rose > 0, new.runs.join('\n')
	// no trigger of a run past the full cycle's goal of that cycle, unless it closes the run
	for l in new.runs {
		assert num(l, 'next=') <= num(l, 'full_goal=') || l.contains('close=1 '), l
	}
	// the runs that open while the pacer's headroom still rises (the first three) hold more
	// cycles: a run closes when its sticky marked set has taken half of the headroom, and
	// the headroom is now the pacer's of that cycle
	hr := runs_of(held.runs)
	nr := runs_of(new.runs)
	assert hr.len >= 3 && nr.len >= 3
	held3 := hr[0].len + hr[1].len + hr[2].len
	new3 := nr[0].len + nr[1].len + nr[2].len
	assert new3 > held3, 'first three runs: ${new3} cycles against ${held3} with the goal held'
	// and the peak is the regime-off peak
	assert new.peak_kb <= off.peak_kb + off.peak_kb / 8 + 256, 'peak ${new.peak_kb} KB against ${off.peak_kb} KB with the regime off'
}

fn test_the_run_goal_rule() {
	assert vgc_run_goal_selftest() == 0
}

// https://github.com/cx-home/v/issues/121 S2b, the peak's bound (VGC_YOUNG_RUN_GOAL=3, the doc
// at vgc_young_run_goal): inside a run the headroom is at most what the pacer gives a full
// cycle at the full's marked set. At 6,400 rows the page's full cycles mark 1.8 MB, under the
// small-live bound, and a full's headroom is 1,024 KB; the run's minors read a sticky marked
// set past 2 MB, where the pacer's lifted floor is 2,048 KB. With 2 the run carries that
// room and the heap's peak passes the regime-off peak by an answer set; with 3 it does not.
fn test_a_runs_room_is_at_most_a_full_cycles() {
	exe := build('young/page_loop.v')
	defer {
		os.rm(exe) or {}
	}
	wide := read(exe, 'ROWS=6400 VGC_YOUNG=1 VGC_YOUNG_RUN_GOAL=2')
	new := read(exe, 'ROWS=6400 VGC_YOUNG=1 VGC_YOUNG_RUN_GOAL=3')
	off := read(exe, 'ROWS=6400 VGC_YOUNG=0')
	println('page_loop 6400 x 400: room of a minor cycles=${wide.cycles} minors=${wide.minors} peak_kb=${wide.peak_kb}; room of a full cycles=${new.cycles} minors=${new.minors} peak_kb=${new.peak_kb}; regime off cycles=${off.cycles} peak_kb=${off.peak_kb}')
	assert wide.minors > 0 && new.minors > 0
	room := fn (l string) u64 {
		return num(l, 'full_goal=') - num(l, 'full_marked=')
	}
	small := fn (l string) bool {
		return num(l, 'full_marked=') < 2048
	}
	// the red: a run over a full of under 2 MB holds more than a full's 1,024 KB, and the
	// peak is past the regime-off peak
	assert wide.runs.any(small(it) && room(it) > 1024), wide.runs.join('\n')
	assert wide.peak_kb > off.peak_kb + off.peak_kb / 8, 'peak ${wide.peak_kb} KB against ${off.peak_kb} KB with the regime off'
	// the bound: no such run, the goal still rises inside a run, and the peak is the
	// regime-off peak
	for l in new.runs {
		assert !small(l) || room(l) <= 1024, l
	}
	assert runs_of(new.runs).any(room(it[it.len - 1]) > room(it[0])), new.runs.join('\n')
	assert new.peak_kb <= off.peak_kb + off.peak_kb / 50, 'peak ${new.peak_kb} KB against ${off.peak_kb} KB with the regime off'
}
