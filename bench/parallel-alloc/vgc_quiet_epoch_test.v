// vgc_quiet_epoch_test.v — https://github.com/cx-home/cx-core-code/issues/368 P7 (C5), `-gc e`: the
// LOAD-QUIET epoch. cx forces its library module defs lazily, after its start-up epoch, so the
// defs (code that never dies) were traced again by every collection: the a-std walk's P7 ablation
// (a second epoch at the 300th force) took the C2 lift's cost from 1.12-1.15x back to 1.00-1.06x
// (issuecomment-7524330357). The embedder notes each long-lived object (vgc_note_long_lived); once
// the count has risen by >= 64 since the last epoch and stood still for 2 collections, the collector
// takes the epoch at that cycle's mark termination and promotes at the next stop. Under the epoch the
// small-heap lift (C2: 100 % of marked under 32 MB) is 75 %. RULING (DISPATCHER, DECIDE-1) 14:45 ET
// 12-08 (1): the base under 32 MB is 50 % before AND after the epoch (cx-core-code#368 / #392);
// cx-core-code#368 S2'' (design-core368d, issuecomment-7542840741): 25 % before and after.
// Bars (permanent/perm_quiet.v):
//   (a) quiet: one epoch; the generation grows by >= 80 % of the loaded records and by at most the
//       records + 1 MB (24 churned pages of transients are not kept); a full after the churn traces
//       <= 25 % of what the full before it traced; records intact, and a young record stored into
//       each promoted one survives 3 more collections (bad=0)
//   (b) VGC_QUIET_EPOCH=0: no epoch, the generation does not grow (< 5 % of the load), bad=0
//   (c) rising (10 more noted records every collection): no epoch while it rises (epochs_mid, read
//       at the end of the churn), bad=0
//   (d) the lift at 14 MB marked reads 25 before the epoch and 25 after it (#368 S2'');
//       VGC_ONE_LIFT_QUIET_PCT=100 keeps 100 after it; VGC_ONE_LIFT_BASE_PCT=100 keeps 100 before
//   (e) under -d vgc_cm_verify (every cycle re-marked from zero) no miss, quiet and rising, x3
// Each arm runs under VGC_CM=0 and VGC_CM=1.
//
// Run: ./v -gc e -cc cc test bench/parallel-alloc/vgc_quiet_epoch_test.v
module main

import os

fn build(extra string) string {
	src := os.join_path(@DIR, 'permanent', 'perm_quiet.v')
	exe := os.join_path(os.vtmp_dir(), 'vgc_perm_quiet_${os.getpid()}${extra.replace(' ', '_').replace('-', '')}')
	r := os.execute('${os.quoted_path(@VEXE)} -gc e -cc cc ${extra} -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, r.output
	return exe
}

fn field(out string, name string) u64 {
	return out.all_after(' ${name}=').all_before(' ').trim_space().u64()
}

fn run(exe string, env string) string {
	r := os.execute('env ${env} ${os.quoted_path(exe)}')
	assert r.exit_code == 0, '${env}: ${r.output}'
	out := ' ' + r.output.trim_space() + ' '
	println('${env}:${out}')
	assert out.contains(' bad=0 '), '${env}: ${out}'
	return out
}

fn test_quiet_epoch() {
	exe := build('')
	defer {
		os.rm(exe) or {}
	}
	for cm in ['0', '1'] {
		// (a) + (d)
		q := run(exe, 'VGC_CM=${cm} ARM=quiet')
		assert field(q, 'epochs_mid') == 1 && field(q, 'epochs') == 1, 'VGC_CM=${cm} (a) no load-quiet epoch within the churn: ${q}'
		grow := field(q, 'perm1_kb') - field(q, 'perm0_kb')
		load := field(q, 'load_kb')
		assert grow * 5 >= load * 4, 'VGC_CM=${cm} (a) the load was not promoted (grew ${grow} KB of ${load}): ${q}'
		assert grow <= load + 1024, 'VGC_CM=${cm} (a) the churn was promoted (grew ${grow} KB, load ${load}): ${q}'
		assert field(q, 'traced1_kb') * 4 <= field(q, 'traced0_kb'), 'VGC_CM=${cm} (a) the full still traces the load: ${q}'
		assert field(q, 'lift_before') == 25, 'VGC_CM=${cm} (d): ${q}'
		assert field(q, 'lift_after') == 25, 'VGC_CM=${cm} (d): ${q}'
		// (b)
		off := run(exe, 'VGC_CM=${cm} ARM=quiet VGC_QUIET_EPOCH=0')
		assert field(off, 'epochs') == 0, 'VGC_CM=${cm} (b): ${off}'
		assert (field(off, 'perm1_kb') - field(off, 'perm0_kb')) * 20 < field(off, 'load_kb'), 'VGC_CM=${cm} (b) grew: ${off}'
		assert field(off, 'lift_after') == 25, 'VGC_CM=${cm} (b)/(d): ${off}'
		// (c)
		ris := run(exe, 'VGC_CM=${cm} ARM=rising')
		assert field(ris, 'epochs_mid') == 0, 'VGC_CM=${cm} (c) an epoch while the count still rises: ${ris}'
		// (d) A/B
		keep := run(exe, 'VGC_CM=${cm} ARM=quiet VGC_ONE_LIFT_QUIET_PCT=100')
		assert field(keep, 'epochs') == 1 && field(keep, 'lift_after') == 100, 'VGC_CM=${cm} (d) A/B: ${keep}'
		base := run(exe, 'VGC_CM=${cm} ARM=quiet VGC_ONE_LIFT_BASE_PCT=100')
		assert field(base, 'lift_before') == 100 && field(base, 'lift_after') == 25, 'VGC_CM=${cm} (d) base A/B: ${base}'
	}
}

// (e) soundness: under -d vgc_cm_verify the load-quiet epoch's promotion and the young records
// stored into promoted ones leave no miss, three runs per arm, VGC_CM=0 and 1
fn test_the_verifier_counts_no_miss_across_the_quiet_epoch() {
	exe := build('-d vgc_cm_verify')
	defer {
		os.rm(exe) or {}
	}
	for k in 0 .. 3 {
		for arm in ['quiet', 'rising'] {
			for cm in ['0', '1'] {
				out := run(exe, 'VGC_CM=${cm} ARM=${arm} N=20000')
				assert out.contains(' missed=0 '), 'VGC_CM=${cm} ARM=${arm} run ${k} (e): ${out}'
				if arm == 'quiet' {
					assert field(out, 'epochs') == 1, 'VGC_CM=${cm} run ${k} (e) no epoch: ${out}'
				}
			}
		}
	}
}
