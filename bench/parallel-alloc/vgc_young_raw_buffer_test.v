// The teeth of https://github.com/cx-home/v/issues/121 S1v (DESIGN-121 (5) ruling 7 revised,
// step 3): a minor's age scan leaves a flagged array buffer of 2 KB or more out, and
// young/raw_buffer.v then copies the addresses of fresh young leaves raw into that buffer
// (no store barrier, no card). The collector loses them — and -d vgc_cm_verify must say so:
// missed of at least 1 in 20 of 20 runs, with buffers skipped. A verifier rule that hides a
// skipped buffer's words from the re-mark reads 0 here and is wrong.
//
//   ../../v -gc e -cc cc test bench/parallel-alloc/vgc_young_raw_buffer_test.v
module main

import os

fn num(out string, key string) u64 {
	return out.all_after(' ${key}=').all_before(' ').trim_space().u64()
}

fn test_a_raw_store_into_a_skipped_flagged_buffer_is_counted() {
	src := os.join_path(@DIR, 'young', 'raw_buffer.v')
	exe := os.join_path(os.vtmp_dir(), 'vgc_young_raw_buffer_${os.getpid()}')
	b :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -cc cc -d vgc_cm_verify -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert b.exit_code == 0, b.output
	defer {
		os.rm(exe) or {}
	}
	mut red := []string{}
	for run in 0 .. 20 {
		cm := if run % 2 == 0 { '0' } else { '1' }
		o := os.execute('VGC_YOUNG=1 VGC_CM=${cm} ${os.quoted_path(exe)}')
		l := 'raw_buffer:' + o.output.all_after_last('raw_buffer:').all_before('\n')
		if run == 0 {
			println(l)
		}
		if o.exit_code != 0 || num(l, 'missed') == 0 || num(l, 'large_skipped') == 0
			|| num(l, 'minors') < 40 {
			red << 'run ${run} cm=${cm} rc=${o.exit_code} ${l}'
		}
	}
	assert red.len == 0, red.join('\n')
}
