// vgc_drain_word_test.v — https://github.com/cx-home/v/issues/134 slice V4: a
// pointer word in the mark's drain resolves its span from the address map and
// the arena's page map in line (vgc_find_span's fast path), not through an
// out-of-line arena search with bounds-checked reads of the arena record.
//
// mark/drain_word.v builds 2 MB of objects of 16 words, every word a pointer
// to another object of the set, none of them permanent, so each collection's
// drain reads all 262,144 words. The test reads the instructions of the drain
// (VGC_GCTRACE=2, the instr line's `pmark=`) over the words it read (the
// drain line's `KB=` / 8), the median of the second half of the collections,
// one marker, the stop-the-world collector: at most 40 instructions a pointer
// word. Before the fast path this read 141.
// The set hangs from one global through the objects' own words, and every
// word is compared with the address it was given at the end (bad=0): a word
// the drain did not follow is a freed object the churn overwrites. The
// lookup's self-check (vgc_find_span_selftest: every page of every arena and
// beside the arenas against a plain search of the arena table) runs in each
// arm, also over several arenas that share chunks of the address map
// (ARENAS=4) and an arena larger than 64 MB (BIG=1); under -d vgc_cm_verify
// every perm line reads missed=0.
// The instruction counts are macOS's (vgc_instr_now); elsewhere the counting
// arm is skipped and the correctness arms run.
//
// Run: ./v -gc e -cc cc test bench/parallel-alloc/vgc_drain_word_test.v
module main

import os

fn build(extra string) string {
	src := os.join_path(@DIR, 'mark', 'drain_word.v')
	exe := os.join_path(os.vtmp_dir(),
		'vgc_drain_word_${os.getpid()}${extra.replace(' ', '_').replace('-', '')}')
	r :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -cc cc -enable-globals ${extra} -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, r.output
	return exe
}

struct Run {
	out      string
	per_word f64 // drain instructions a word read, median of the second half
	drain_kb u64 // the least KB a second-half drain read
	missed   bool
}

fn median(mut xs []f64) f64 {
	xs.sort()
	return if xs.len == 0 { 0.0 } else { xs[xs.len / 2] }
}

fn run(exe string, env string) Run {
	r := os.execute('${env} VGC_GCTRACE=2 ${os.quoted_path(exe)}')
	assert r.exit_code == 0, '${env}: ${r.output#[-3000..]}'
	assert r.output.contains(' bad=0 end'), '${env}: a word of the set changed (an object was lost): ${r.output#[-3000..]}'
	dw := r.output.all_after('DW n=')
	assert dw.all_after(' selftest=').all_before(' ').int() == 0, '${env}: vgc_find_span_selftest failed: ${r.output#[-1000..]}'
	assert dw.all_after(' fast=').all_before(' ').int() > 0, '${env}: the self-check named no span: ${r.output#[-1000..]}'
	all := r.output.split_into_lines()
	instr := all.filter(it.contains('] instr '))
	drain := all.filter(it.contains('] drain '))
	perm := all.filter(it.contains('] perm spans='))
	assert instr.len >= 20 && instr.len == drain.len, '${env}: ${instr.len} instr lines, ${drain.len} drain lines: ${r.output#[-3000..]}'
	mut missed := false
	for l in perm {
		if l.contains(' missed=') && !l.contains(' missed=0 ') {
			missed = true
		}
	}
	mut rates := []f64{}
	mut least := u64(0)
	for i in instr.len / 2 .. instr.len {
		ins := instr[i].all_after(' pmark=').all_before(' ').u64()
		kb := drain[i].all_after(' KB=').all_before(' ').u64()
		if kb == 0 {
			continue
		}
		rates << f64(ins) / f64(kb * 1024 / 8)
		if least == 0 || kb < least {
			least = kb
		}
	}
	return Run{
		out:      r.output
		per_word: median(mut rates)
		drain_kb: least
		missed:   missed
	}
}

fn test_a_pointer_word_in_the_drain_costs_at_most_40_instructions() {
	$if !macos {
		eprintln('the instruction counts are macOS only: counting arm skipped')
		return
	}
	if os.getenv('VFLAGS').contains('vgc_cm_verify') {
		// a -d vgc_cm_verify suite run: the build below is a verifier build,
		// whose shade carries the verifier's own tests of every word
		eprintln('a -d vgc_cm_verify build: the instruction bound is not read')
		return
	}
	exe := build('-prod')
	r := run(exe, 'VGC_CM=0 VGC_MARK_WORKERS=1')
	eprintln('DW ROW 2 MB of 128 B objects, every word a pointer: ${r.per_word:.1f} instructions a pointer word in the drain, ${r.drain_kb} KB read a stop (bar 40; 141 before)')
	assert r.drain_kb >= 1900, 'the drain did not read the whole set: ${r.drain_kb} KB: ${r.out#[-2000..]}'
	assert r.per_word <= 40.0, 'the drain: ${r.per_word:.1f} instructions a pointer word (bar 40)'
	os.rm(exe) or {}
}

fn test_no_object_is_lost_and_the_lookup_answers_as_a_plain_search() {
	for extra in ['-d vgc_cm_verify', '-prod'] {
		exe := build(extra)
		for env in ['VGC_CM=0', 'VGC_CM=1', '', 'ARENAS=4', 'ARENAS=4 BIG=1 VGC_CM=0',
			'ARENAS=4 VGC_MARK_WORKERS=4'] {
			r := run(exe, env)
			assert !r.missed, '${extra} ${env}: the verifier read a miss: ${r.out#[-3000..]}'
			dw := r.out.all_after('DW n=').all_before(' end')
			eprintln('DW SOUND ${extra} ${env}: ${dw.all_after(' selftest=')} missed=0')
		}
		os.rm(exe) or {}
	}
}
