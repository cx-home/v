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
// garbage after each 256 KB batch. Red on dd6f9536d0: a stop-the-world full
// after the first concurrent one (a `backoff cm=` line before it); green: every
// full after the first concurrent one is concurrent, x5.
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
	for line in lines {
		id := gc_id(line)
		if id < 0 {
			continue
		}
		if line.contains('] marked=') {
			cycles << id
			pause[id] = line.all_after(' marked=').all_before(' goal=') + ' ' +
				line.all_after(' pause=').all_before(' ')
		} else if line.contains('] cm stop1=') {
			cm << id
		} else if line.contains('] backoff cm=') {
			backoff << line
		}
	}
	assert cm.len >= 1, 'no concurrent cycle ran\n${r.output}'
	first := cm[0]
	mut stw := []string{}
	for id in cycles {
		if id > first && id !in cm {
			stw << 'gc ${id} (${pause[id] or { '?' }})'
		}
	}
	println('vgc_cm_grow_ref: cycles=${cycles.len} cm=${cm.len} first_cm=${first} stw_after=${stw} backoff=${backoff.len} ${done[0]}')
	assert stw.len == 0, 'stop-the-world fulls after the first concurrent cycle (gc ${first}): ${stw}; back-offs: ${backoff}\n${r.output}'
}
