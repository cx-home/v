// vgc_young_age_global_test.v — https://github.com/cx-home/v/issues/121 S1b
// (the age list's cut): a half-built heap struct literal that a word of the
// data segment names as well as its builder's frame. A minor's root scan reads
// the data segments (and the thread cache records) before the stacks, so the
// object was marked when the stack scan read its word; the cut's test for
// "young at this minor's start" was made only there and at the registers, the
// object read old, and the minor's end left it off the list — its later
// fields' stores carry no card, and what they named was swept (the red read:
// bad=42 of 200 rounds, hit=196). young/age_global.v builds the literal with a
// global holding its address through the second field's minor, runs two more
// minors after the last store and reads the three referents back. Built
// WITHOUT -d vgc_cm_verify (its re-mark keeps a missed object alive and hides
// the loss): bad=0 with the global naming the object (hit > 0) and every round
// with its minors, under VGC_CM=0/1/2; the same with the cut off
// (VGC_YOUNG_AGE_CUT=0) and with no global (ARM=plain).
//
// Run: ./v -gc e -cc cc test bench/parallel-alloc/vgc_young_age_global_test.v
module main

import os

fn test_a_half_built_literal_a_global_names_keeps_its_later_fields() {
	src := os.join_path(@DIR, 'young', 'age_global.v')
	exe := os.join_path(os.vtmp_dir(), 'vgc_young_age_global_${os.getpid()}')
	r :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -cc cc -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, r.output
	defer {
		os.rm(exe) or {}
	}
	for env in ['ARM=global VGC_YOUNG=1 VGC_CM=0', 'ARM=global VGC_YOUNG=1 VGC_CM=1',
		'ARM=global VGC_YOUNG=1 VGC_CM=2', 'ARM=global VGC_YOUNG=1 VGC_YOUNG_AGE_CUT=0',
		'ARM=plain VGC_YOUNG=1'] {
		o := os.execute('${env} ${os.quoted_path(exe)}')
		assert o.exit_code == 0, '${env}: rc=${o.exit_code} ${o.output}'
		assert o.output.contains('age_global '), '${env}: ${o.output}'
		assert o.output.contains(' bad=0'), '${env}: ${o.output}'
		assert o.output.contains(' no_minor=0 '), '${env}: a round ran no minor cycle: ${o.output}'
		if env.starts_with('ARM=global') {
			// the global did name the half-built object in most rounds
			hit := o.output.all_after(' hit=').all_before(' ').int()
			assert hit >= 100, '${env}: the guess named the triple in ${hit} rounds of 200: ${o.output}'
		}
	}
}
