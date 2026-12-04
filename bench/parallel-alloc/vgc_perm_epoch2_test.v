// vgc_perm_epoch2_test.v — a second vgc_set_permanent epoch (cx-home/v#107
// L3, `-gc e`): after the start-up epoch is promoted, a program that
// bulk-loads ~300 MB of small records and calls vgc_set_permanent again has
// them promoted at the next stop-the-world cycle, so the next full collection
// traces at most 25 % of what the full before the call traced. Its mark time
// depends on where the array lives (perm_epoch2.v's ARM, cx-home/v#115): a
// buffer a frame still names stays young for good; a returned loader's buffer
// joins at a later full (the deferred promotion), a heap-held one at the
// promotion — both mark in at most 1 ms after. Soundness: under -d
// vgc_cm_verify (every cycle re-marked from zero) a young record whose only
// reference is stored into a promoted one survives, and the verifier counts
// no miss, three runs per arm, VGC_CM=0 and 1.
//
// Run: ./v -gc e -cc cc test bench/parallel-alloc/vgc_perm_epoch2_test.v
module main

import os

fn build(extra string) string {
	src := os.join_path(@DIR, 'permanent', 'perm_epoch2.v')
	exe := os.join_path(os.vtmp_dir(),
		'vgc_perm_epoch2_${os.getpid()}${extra.replace(' ', '_').replace('-', '')}')
	r :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -cc cc ${extra} -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, r.output
	return exe
}

fn field(out string, name string) u64 {
	return out.all_after('${name}=').all_before(' ').trim_space().u64()
}

fn run_arm(exe string, env string) string {
	r := os.execute('${env} ${os.quoted_path(exe)}')
	assert r.exit_code == 0, '${env}: ${r.output}'
	println(r.output.trim_space())
	assert r.output.contains(' bad=0 '), '${env}: ${r.output}'
	first_kb := field(r.output, 'first_traced_kb')
	next_kb := field(r.output, 'next_traced_kb')
	assert first_kb > 200 * 1024, 'the load was not live at the first full: ${r.output}'
	assert next_kb * 4 <= first_kb, 'traced ${next_kb} KB after the second epoch against ${first_kb} KB before\n${r.output}'
	assert field(r.output, 'perm_kb') > 200 * 1024, r.output
	return r.output
}

// the array a local of main (as cx-home/v#107 L3 first wrote it): main's frame
// names the buffer at the promotion and for the rest of the run, so by
// cx-home/v#113's rule the buffer stays young for good and every full scans
// its pointers (their referents are permanent: nothing is traced, the scan is
// the cost — cx-home/v#115). Reported, not bounded: the records are taken.
fn test_a_second_epoch_takes_the_bulk_load_out_of_the_trace() {
	exe := build('')
	defer {
		os.rm(exe) or {}
	}
	out := run_arm(exe, 'ARM=local VGC_CM=0 MB=300')
	println('local arm (a frame names the buffer for good): next full marks ${field(out,
		'next_mark_us')} us against ${field(out, 'first_mark_us')} us before')
}

// cx-home/v#115: the loader returns the array in a heap holder after the
// promotion, so no frame names the buffer at the next full; the deferred
// promotion takes it at that full's mark end, the full after re-scans its
// dirtied span once, and the measured full (the third after the promotion)
// marks in at most 1 ms
fn test_a_returned_loader_buffer_joins_the_generation_at_a_later_full() {
	exe := build('')
	defer {
		os.rm(exe) or {}
	}
	for k in 0 .. 3 {
		out := run_arm(exe, 'ARM=returned VGC_CM=0 MB=300')
		next_us := field(out, 'next_mark_us')
		assert next_us <= 1000, 'run ${k}: mark ${next_us} us at the third full after the promotion\n${out}'
	}
}

// no stack word names the buffer at the promotion: it is promoted there
fn test_a_heap_held_load_leaves_the_next_mark() {
	exe := build('')
	defer {
		os.rm(exe) or {}
	}
	for k in 0 .. 3 {
		out := run_arm(exe, 'ARM=heap VGC_CM=0 MB=300')
		next_us := field(out, 'next_mark_us')
		assert next_us <= 1000, 'run ${k}: mark ${next_us} us at the second full after the promotion\n${out}'
	}
}

fn test_the_verifier_counts_no_miss_after_a_second_epoch() {
	exe := build('-d vgc_cm_verify')
	defer {
		os.rm(exe) or {}
	}
	for k in 0 .. 3 {
		for arm in ['local', 'returned', 'heap'] {
			for cm in ['VGC_CM=0', 'VGC_CM=1'] {
				r := os.execute('ARM=${arm} ${cm} MB=60 ${os.quoted_path(exe)}')
				assert r.exit_code == 0, '${arm} ${cm} run ${k}: ${r.output}'
				assert r.output.contains(' bad=0 '), '${arm} ${cm} run ${k}: ${r.output}'
				assert r.output.contains(' missed=0'), '${arm} ${cm} run ${k}: ${r.output}'
			}
		}
	}
}

// the teeth: with the generation off (VGC_PERM=0) the same run traces the
// load again at the next full
fn test_without_the_generation_the_next_mark_traces_the_load() {
	exe := build('')
	defer {
		os.rm(exe) or {}
	}
	r := os.execute('VGC_PERM=0 VGC_CM=0 MB=300 ${os.quoted_path(exe)}')
	assert r.exit_code == 0, r.output
	assert r.output.contains(' bad=0 '), r.output
	first_kb := field(r.output, 'first_traced_kb')
	next_kb := field(r.output, 'next_traced_kb')
	assert next_kb * 4 > first_kb, 'no teeth: ${r.output}'
}
