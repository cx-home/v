// vgc_young_minor_cost_test.v — https://github.com/cx-home/v/issues/121 S1:
// a minor cycle's mark follows the stored-into cards. young/minor_cost.v
// holds an old 800 KB pointer array in main's frame for the whole run and
// (grown by pushes) and stores one young leaf a round into one old object; the bytes of old objects
// a round's minor scans outside the roots (the card walk's and the age scan's,
// vgc_minor_last_scan) stay under 64 KB — about 0.3 M instructions at the 4.7
// a byte strq.cx 3,200 children read — whether the store went into a 16-byte
// holder (ARM=small: the array is only named by the frame) or into one slot
// of the array itself (ARM=big). Every stored leaf is read back after a
// second minor (bad=0). Built without -d vgc_cm_verify.
//
// Run: ./v -gc e -cc cc test bench/parallel-alloc/vgc_young_minor_cost_test.v
module main

import os

const scan_bar = u64(64 * 1024)

fn num(out string, key string) u64 {
	return out.all_after(' ${key}=').all_before(' ').trim_space().u64()
}

fn build() string {
	src := os.join_path(@DIR, 'young', 'minor_cost.v')
	exe := os.join_path(os.vtmp_dir(), 'vgc_young_minor_cost_${os.getpid()}')
	if os.exists(exe) {
		return exe
	}
	r :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -cc cc -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, r.output
	return exe
}

fn arm(name string) {
	exe := build()
	for cm in ['0', '1'] {
		env := 'ARM=${name} VGC_YOUNG=1 VGC_CM=${cm}'
		o := os.execute('${env} ${os.quoted_path(exe)}')
		assert o.exit_code == 0, '${env}: rc=${o.exit_code} ${o.output}'
		println(o.output.trim_space())
		assert o.output.contains(' bad=0'), '${env}: ${o.output}'
		assert num(o.output, 'minors') >= 12, '${env}: too few rounds ran a minor: ${o.output}'
		assert num(o.output, 'scan_max') <= scan_bar, '${env}: a minor scanned ${num(o.output,
			'scan_max')} bytes of old objects (bar ${scan_bar}): ${o.output}'
	}
}

// the array is named by the frame and not stored into: the age note leaves an
// object of 2 KB or more out (the size rule, vgc_age_large)
fn test_a_minor_does_not_scan_an_old_array_the_frame_only_names() {
	arm('small')
}

// each round the frame names 100 other old objects of 1,536 bytes: the age
// list's cut (S1b) leaves them out at a minor's end, so only the minor after a
// full cycle (whose end notes every named object) scans them; without the cut
// (VGC_YOUNG_AGE_CUT=0) every minor scans the 153,600 bytes
fn test_a_minor_does_not_scan_old_small_objects_the_frame_starts_to_name() {
	exe := build()
	red := os.execute('ARM=named VGC_YOUNG=1 VGC_YOUNG_AGE_CUT=0 ${os.quoted_path(exe)}')
	println(red.output.trim_space())
	assert red.exit_code == 0 && num(red.output, 'over') + 2 >= num(red.output, 'minors'), 'the arm is not red without the cut: ${red.output}'
	for cm in ['0', '1'] {
		o := os.execute('ARM=named VGC_YOUNG=1 VGC_CM=${cm} ${os.quoted_path(exe)}')
		println(o.output.trim_space())
		assert o.exit_code == 0 && o.output.contains(' bad=0'), o.output
		assert num(o.output, 'minors') >= 12, o.output
		assert num(o.output, 'cut') > 0, o.output
		assert num(o.output, 'over') * 3 <= num(o.output, 'minors'), 'cm=${cm}: ${num(o.output,
			'over')} of ${num(o.output, 'minors')} minors scanned over 64 KB for the age list: ${o.output}'
	}
}

// the store goes into one slot of the array: the card walk reads the stored-
// into granule, not the whole buffer
fn test_a_minor_scans_the_stored_into_part_of_an_old_array() {
	arm('big')
}

fn testsuite_end() {
	os.rm(os.join_path(os.vtmp_dir(), 'vgc_young_minor_cost_${os.getpid()}')) or {}
}
