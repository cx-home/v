// vgc_perm_exclude_test.v — https://github.com/cx-home/v/issues/124 (the
// judge's item 1, issuecomment-7644343598): a permanent object X in a span
// settled since the first epoch, named by a stack word at a second epoch's
// promotion, loses its permanent bit (cx-home/v#113) and is a young object
// from then on; the young objects only X names survive with their bytes, and
// the verifier (-d vgc_cm_verify: every cycle re-marked from zero, the settled
// spans checked at the count, 0x124x) counts no miss. Three runs per VGC_CM.
// Teeth: with vgc_perm_promote's unsettle taken out (the span X lives in left
// settled), the verifier build aborts with 0x1242.
//
// Run: ./v -gc e -cc cc test bench/parallel-alloc/vgc_perm_exclude_test.v
module main

import os

fn build(extra string) string {
	src := os.join_path(@DIR, 'permanent', 'perm_exclude.v')
	exe := os.join_path(os.vtmp_dir(),
		'vgc_perm_exclude_${os.getpid()}${extra.replace(' ', '_').replace('-', '')}')
	r :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -cc cc ${extra} -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, r.output
	return exe
}

fn field(out string, name string) u64 {
	return out.all_after('${name}=').all_before(' ').trim_space().u64()
}

fn runs(exe string) {
	// https://github.com/cx-home/v/issues/134 V2: by default a later promotion
	// no longer takes back an earlier one's object; X stays permanent, X and Y
	// read back intact, and nothing is missed
	for cm in ['VGC_CM=0', 'VGC_CM=1'] {
		r := os.execute('${cm} ${os.quoted_path(exe)}')
		assert r.exit_code == 0, '${cm} default: ${r.output}'
		println('${cm} default: ${r.output.trim_space()}')
		assert r.output.contains(' bad=0 '), '${cm} default: ${r.output}'
		assert r.output.contains(' missed=0'), '${cm} default: ${r.output}'
	}
	// the taking back itself, as before the slice: VGC_PERM_EXCL_OLD=1
	for k in 0 .. 3 {
		for cm in ['VGC_CM=0', 'VGC_CM=1'] {
			r := os.execute('VGC_PERM_EXCL_OLD=1 ${cm} ${os.quoted_path(exe)}')
			assert r.exit_code == 0, '${cm} run ${k}: ${r.output}'
			println('${cm} run ${k}: ${r.output.trim_space()}')
			// the premise: spans settled before the second epoch, and its
			// promotion left the stack-named records young
			assert field(r.output, 'settled_kb') > 0, '${cm} run ${k}: no settled span: ${r.output}'
			assert field(r.output, 'excluded') >= 8, '${cm} run ${k}: X not excluded: ${r.output}'
			assert r.output.contains(' bad=0 '), '${cm} run ${k}: ${r.output}'
			assert r.output.contains(' missed=0'), '${cm} run ${k}: ${r.output}'
		}
	}
}

fn test_an_excluded_settled_permanent_object_keeps_its_young_referents() {
	exe := build('')
	defer {
		os.rm(exe) or {}
	}
	runs(exe)
}

fn test_the_verifier_counts_no_miss_after_an_exclusion() {
	exe := build('-d vgc_cm_verify')
	defer {
		os.rm(exe) or {}
	}
	runs(exe)
}
