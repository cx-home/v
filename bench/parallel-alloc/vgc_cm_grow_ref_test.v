// vgc_cm_grow_ref_test.v — a concurrent cycle is judged only against a
// stop-the-world pause taken over a comparable marked set
// (https://github.com/cx-home/v/issues/119). The back-off of cx-private#1910
// compares a concurrent cycle's two stops with the last stop-the-world full's
// pause (vgc_stw_last_pause_ns); in a growing heap that full is the program's
// first collection at about 1 MB live (~2.5 ms on ardec-dev3), and a
// concurrent full at 28 MB live (~1.3 ms of stops, doubled 2.5-2.7 ms) "lost"
// to it by microseconds: the next full ran stop-the-world over the whole heap
// (93 ms at 54 MB). young/grow.v under the default regime (VGC_CM 2) and
// VGC_GCTRACE=2 grows the live set from nothing to 48 MB with 1 MB of young
// garbage after each 256 KB batch.
// The claim (ruling https://github.com/cx-home/v/issues/119#issuecomment-7571782933, as judged
// 22:06 ET 12-09):
//   (A) no stale back-off, over every back-off line (one rightly set at 2-3 MB under load
//       holds stop-the-world fulls past 4 MB, so every current one enters (B)): a `backoff cm=` line with ref= and own= is current when
//       ref > stw_last or own <= stw_last; a line without ref= (judged against stw_last
//       itself) is stale when its cycle's own stop1 + middle + stop2 (its `cm` line) is
//       over stw_last — red on main in every run that sets the back-off, wherever it is set;
//   (B) over the fulls at 4 MB marked or more (past the start-up full's set and the 1 ms
//       entry rule), every stop-the-world full after the first concurrent cycle sits inside the cm=<n>
//       cycles of a back-off that passed (A) — a quiet run prints stw_after=[], and a full
//       a load-lengthened stop sent stop-the-world against a current reference is the
//       collector working as designed (right_backoff=);
//   at least one concurrent cycle ran at 4 MB or more.
module main

import os

fn gc_id(line string) int {
	if !line.starts_with('[gc ') {
		return -1
	}
	return line.all_after('[gc ').all_before(']').int()
}

fn test_a_growing_heap_runs_no_stop_the_world_full_after_its_first_concurrent_one() {
	src := os.join_path(@DIR, 'young', 'grow.v')
	exe := os.join_path(os.vtmp_dir(), 'vgc_cm_grow_ref_${os.getpid()}')
	b :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -cc cc -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert b.exit_code == 0, b.output
	defer {
		os.rm(exe) or {}
	}
	// one marker and no birth forecast (VGC_CM_BORN_PCT=0: the forecast reads the
	// box's load): the concurrent test is then the last mark's work and root scan,
	// and the back-off is the only rule that sends a full stop-the-world
	r :=
		os.execute('VGC_CM=2 VGC_GCTRACE=2 VGC_MARK_WORKERS=1 VGC_CM_BORN_PCT=0 ${os.quoted_path(exe)}')
	assert r.exit_code == 0, r.output
	lines := r.output.split_into_lines()
	done := lines.filter(it.starts_with('done bad='))
	assert done.len == 1, r.output
	assert done[0].starts_with('done bad=0 '), r.output
	mut cycles := []int{}
	mut cm := []int{}
	mut backoff := []string{}
	mut pause := map[int]string{}
	mut marked := map[int]int{}
	mut own_cm := map[int]int{} // a concurrent cycle's stop1 + middle + stop2, us
	for line in lines {
		id := gc_id(line)
		if id < 0 {
			continue
		}
		if line.contains('] marked=') {
			cycles << id
			marked[id] = line.all_after(' marked=').all_before('MB').int()
			pause[id] = line.all_after(' marked=').all_before(' goal=') + ' ' +
				line.all_after(' pause=').all_before(' ')
		} else if line.contains('] cm stop1=') {
			cm << id
			own_cm[id] = line.all_after(' stop1=').all_before(' ').int() +
				line.all_after(' middle=').all_before(' ').int() +
				line.all_after(' stop2=').all_before(' ').int()
		} else if line.contains('] backoff cm=') {
			backoff << line
		}
	}
	assert cm.len >= 1, 'no concurrent cycle ran\n${r.output}'
	first := cm[0]
	assert cm.filter((marked[it] or { 0 }) >= 4).len >= 1, 'no concurrent cycle ran at 4 MB or more\n${r.output}'
	// (A)
	mut stale := []string{}
	mut right := []string{}
	mut held := map[int]int{} // a back-off that passed (A): its cycle -> cm=<n>
	for line in backoff {
		id := gc_id(line)
		stw_last := line.all_after(' stw_last=').all_before('us').int()
		mut current := false
		if line.contains(' ref=') && line.contains(' own=') {
			ref := line.all_after(' ref=').all_before('us').int()
			own := line.all_after(' own=').all_before('us').int()
			current = ref > stw_last || own <= stw_last
		} else {
			current = (own_cm[id] or { 0 }) <= stw_last
		}
		if current {
			right << line.all_after('] ')
			held[id] = line.all_after(' backoff cm=').all_before(' ').int()
		} else {
			stale << line.all_after('] ')
		}
	}
	// (B)
	mut stw := []string{}
	for id in cycles {
		if id <= first || id in cm || (marked[id] or { 0 }) < 4 {
			continue
		}
		mut explained := false
		for bid, n in held {
			if bid < id && id - bid <= n {
				explained = true
			}
		}
		if !explained {
			stw << 'gc ${id} (${pause[id] or { '?' }})'
		}
	}
	println('vgc_cm_grow_ref: cycles=${cycles.len} cm=${cm.len} first_cm=${first} stw_after=${stw} stale_backoff=${stale.len} right_backoff=${right} ${done[0]}')
	assert stale.len == 0, '(A) back-offs judged against a stale reference (the last stop-the-world pause over a smaller marked set, under this cycle\'s own stops + mark): ${stale}\n${r.output}'
	assert stw.len == 0, '(B) stop-the-world fulls after the first concurrent cycle (gc ${first}) with no current back-off behind them: ${stw}; back-offs: ${backoff}\n${r.output}'
}
