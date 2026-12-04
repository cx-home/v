// vgc_perm_epoch2_test.v — a second vgc_set_permanent epoch (cx-home/v#107
// L3, `-gc e`): after the start-up epoch is promoted, a program that
// bulk-loads ~300 MB of small records and calls vgc_set_permanent again has
// them promoted at the next stop-the-world cycle, so the next full collection
// traces at most 25 % of what the full before the call traced, and marks in
// at most 25 % of its time. Soundness: under -d vgc_cm_verify (every cycle
// re-marked from zero) a young record whose only reference is stored into a
// promoted one survives, and the verifier counts no miss, three runs.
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

fn test_a_second_epoch_takes_the_bulk_load_out_of_the_next_mark() {
	exe := build('')
	defer {
		os.rm(exe) or {}
	}
	r := os.execute('VGC_CM=0 MB=300 ${os.quoted_path(exe)}')
	assert r.exit_code == 0, r.output
	println(r.output.trim_space())
	assert r.output.contains(' bad=0 '), r.output
	first_kb := field(r.output, 'first_traced_kb')
	next_kb := field(r.output, 'next_traced_kb')
	first_us := field(r.output, 'first_mark_us')
	next_us := field(r.output, 'next_mark_us')
	assert first_kb > 200 * 1024, 'the load was not live at the first full: ${r.output}'
	assert next_kb * 4 <= first_kb, 'traced ${next_kb} KB after the second epoch against ${first_kb} KB before\n${r.output}'
	assert next_us * 4 <= first_us, 'mark ${next_us} us after the second epoch against ${first_us} us before\n${r.output}'
	assert field(r.output, 'perm_kb') > 200 * 1024, r.output
}

fn test_the_verifier_counts_no_miss_after_a_second_epoch() {
	exe := build('-d vgc_cm_verify')
	defer {
		os.rm(exe) or {}
	}
	for k in 0 .. 3 {
		for cm in ['VGC_CM=0', 'VGC_CM=1'] {
			r := os.execute('${cm} MB=60 ${os.quoted_path(exe)}')
			assert r.exit_code == 0, '${cm} run ${k}: ${r.output}'
			assert r.output.contains(' bad=0 '), '${cm} run ${k}: ${r.output}'
			assert r.output.contains(' missed=0'), '${cm} run ${k}: ${r.output}'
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
