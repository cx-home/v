// vgc_perm_word_test.v — https://github.com/cx-home/v/issues/134 slice V1: a
// word of a re-scanned permanent object that points into a settled permanent
// span is dropped at a byte read (the settled pages, VGC_CHUNK_SPAGES in
// vgc_platform.h), not after a span lookup, a division and two bitmap reads.
//
// permanent/perm_word.v builds 2 MB of permanent objects whose pointer words
// name each other, lets their spans settle, then stores into EVERY object
// each cycle, so each stop's re-scan reads the whole 2 MB. The test reads the
// instructions of the re-scan (VGC_GCTRACE=2, the instr line's `rescan=`) over
// the bytes it read (`rescan_dirt_KB=`), the median of the second half of the
// collections:
//  - the graded shape (-d obj1k: 1 KB objects, a third of the words pointers,
//    the rest small integers — the mix of the tables the issue's graded
//    program re-reads at every stop): at most 2 instructions a byte. Before
//    the settled pages this read 6.65 (the issue's DESIGN-134: "6 to 7 today").
//  - the worst shape (128 B objects, every word a pointer): at most 4
//    instructions a byte. Before: 17.4.
// Every young node a permanent object alone holds is read back by its tag
// (bad=0), and under -d vgc_cm_verify every perm line reads missed=0, with
// the stop-the-world collector and the adaptive one; that build also aborts
// (0x1349) when a span that is not settled has a settled page.
// The free-slot arm (HOLE=4) is the case the settled pages must not get
// wrong: the permanent spans settle with free slots, the young nodes are
// allocated INTO those slots (in_perm=), and a permanent object of another
// settled span is all that holds each. The span stopped being settled when
// it was acquired (vgc_perm_unsettle clears its pages' bytes), so the word is
// followed. With -d vgc_spage_teeth the bytes stay set and the verifier build
// must abort.
// The instruction counts are macOS's (vgc_instr_now); elsewhere the counting
// arms are skipped and the correctness arms run.
//
// Run: ./v -gc e -cc cc test bench/parallel-alloc/vgc_perm_word_test.v
module main

import os

fn build(extra string) string {
	src := os.join_path(@DIR, 'permanent', 'perm_word.v')
	exe := os.join_path(os.vtmp_dir(),
		'vgc_perm_word_${os.getpid()}${extra.replace(' ', '_').replace('-', '')}')
	r :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -cc cc -enable-globals ${extra} -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, r.output
	return exe
}

struct Run {
	out     string
	per_b   f64 // re-scan instructions a byte re-read, median of the second half
	dirt_kb u64 // the least KB a second-half re-scan read
	missed  bool
}

fn median(mut xs []f64) f64 {
	xs.sort()
	return if xs.len == 0 { 0.0 } else { xs[xs.len / 2] }
}

fn run(exe string, env string) Run {
	r := os.execute('${env} VGC_GCTRACE=2 ${os.quoted_path(exe)}')
	assert r.exit_code == 0, '${env}: ${r.output#[-3000..]}'
	assert r.output.contains(' bad=0 '), '${env}: a held young node was lost: ${r.output#[-3000..]}'
	pw := r.output.all_after('PW n=')
	assert pw.all_after(' held=').all_before(' ').int() > 0, '${env}: no young node held: ${r.output#[-1000..]}'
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
		ins := instr[i].all_after(' rescan=').all_before(' ').u64()
		kb := drain[i].all_after(' rescan_dirt_KB=').all_before(' ').u64()
		if kb == 0 {
			continue
		}
		rates << f64(ins) / f64(kb * 1024)
		if least == 0 || kb < least {
			least = kb
		}
	}
	return Run{
		out:     r.output
		per_b:   median(mut rates)
		dirt_kb: least
		missed:  missed
	}
}

fn test_a_word_into_a_settled_span_costs_a_byte_read() {
	$if !macos {
		eprintln('the instruction counts are macOS only: counting arms skipped')
		return
	}
	if os.getenv('VFLAGS').contains('vgc_cm_verify') {
		// a -d vgc_cm_verify suite run: every build below is a verifier build,
		// which takes each word down the full path (vgc_scan_perm_obj), so the
		// cost of the settled-page test is not what it reads
		eprintln('a -d vgc_cm_verify build: the instruction bounds are not read')
		return
	}
	// the graded shape
	big := build('-prod -d obj1k')
	rb := run(big, 'VGC_CM=0')
	eprintln('PW ROW graded shape (1 KB objects, a third pointers): ${rb.per_b:.2f} instructions a byte, ${rb.dirt_kb} KB re-read a stop (bar 2.00; 6.65 before)')
	assert rb.dirt_kb >= 1900, 'the re-scan did not read the whole set: ${rb.dirt_kb} KB: ${rb.out#[-2000..]}'
	assert rb.per_b <= 2.0, 'graded shape: ${rb.per_b:.2f} instructions a byte (bar 2.00)'
	// the worst shape
	small := build('-prod')
	rs := run(small, 'VGC_CM=0')
	eprintln('PW ROW worst shape (128 B objects, every word a pointer): ${rs.per_b:.2f} instructions a byte, ${rs.dirt_kb} KB re-read a stop (bar 4.00; 17.4 before)')
	assert rs.dirt_kb >= 1900, 'the re-scan did not read the whole set: ${rs.dirt_kb} KB: ${rs.out#[-2000..]}'
	assert rs.per_b <= 4.0, 'worst shape: ${rs.per_b:.2f} instructions a byte (bar 4.00)'
	os.rm(big) or {}
	os.rm(small) or {}
}

fn test_a_young_node_in_a_free_slot_of_a_span_that_was_settled_is_kept() {
	for extra in ['-d vgc_cm_verify', '-d vgc_cm_verify -d obj1k', '-prod'] {
		exe := build(extra)
		for env in ['HOLE=4 VGC_CM=0', 'HOLE=4'] {
			mut r := Run{}
			mut in_perm := 0
			// the allocator does not reuse the permanent spans' free slots on
			// every run (vgc_perm_obj_dirty_test.v's run_slots): at most five
			for _ in 0 .. 5 {
				r = run(exe, env)
				in_perm = r.out.all_after(' in_perm=').all_before(' ').int()
				if in_perm >= 100 {
					break
				}
			}
			assert in_perm >= 100, '${extra} ${env}: no run put the young nodes in the permanent spans: ${r.out#[-1000..]}'
			assert !r.missed, '${extra} ${env}: the verifier read a miss: ${r.out#[-3000..]}'
			eprintln('PW FREE-SLOT ${extra} ${env}: in_perm=${in_perm} bad=0 missed=0')
		}
		os.rm(exe) or {}
	}
	// teeth: the bytes of an acquired span stay set
	teeth := build('-d vgc_cm_verify -d vgc_spage_teeth')
	t := os.execute('HOLE=4 VGC_CM=0 VGC_GCTRACE=2 ${os.quoted_path(teeth)}')
	assert t.exit_code != 0 && t.output.contains('1349'), 'teeth: the verifier build did not abort on a settled page of a span that is not settled: rc=${t.exit_code} ${t.output#[-1500..]}'
	eprintln('PW TEETH -d vgc_spage_teeth: the verifier build aborts (0x1349)')
	os.rm(teeth) or {}
}

fn test_no_young_node_is_lost_and_the_verifier_reads_no_miss() {
	for extra in ['-d vgc_cm_verify -d obj1k', '-d vgc_cm_verify'] {
		exe := build(extra)
		for env in ['VGC_CM=0', 'VGC_CM=1', ''] {
			r := run(exe, env)
			assert !r.missed, '${extra} ${env}: the verifier read a miss: ${r.out#[-3000..]}'
			eprintln('PW VERIFY ${extra} ${env}: missed=0 on every perm line, bad=0')
		}
		os.rm(exe) or {}
	}
}
