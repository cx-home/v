// vgc_fixed_zero_test.v — a zero table of pointer-free elements is outside the
// root scan and costs no file bytes (https://github.com/cx-home/v/issues/133).
//
// cgen gives such storage a section the collector leaves out of its data scan.
// On mach-o the zero tables have a zero-filled section of their own
// (__DATA,__vnoscanz). On ELF the first cut put them in `vnoscan`, a section
// of file bytes: a -gc e hello_world went from 419,544 B to 761,752 B (gcc 11,
// aarch64 — the collector's own 342 KB of zero tables), and a cx build would
// carry 550 KB of zeros. They now sit in .bss.vnoscanz, a no-bits section
// whose bounds cgen writes (vgc_noscanz_bounds).
//   - fixed_zero/table.v declares a 4 MB zero `[4194304]u8` global: the built
//     program is under 3 MB;
//   - run, it finds the first and the last byte of the table, and a `[4]u64`
//     tally, inside an excluded range (vgc_noscan_word).
//
// Run: ./v -gc e test bench/parallel-alloc/vgc_fixed_zero_test.v
module main

import os

fn test_a_zero_table_is_outside_the_scan_and_costs_no_file_bytes() {
	src := os.join_path(os.dir(@FILE), 'fixed_zero', 'table.v')
	exe := os.join_path(os.vtmp_dir(), 'vgc_fixed_zero_${os.getpid()}')
	b :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -enable-globals -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert b.exit_code == 0, b.output
	defer {
		os.rm(exe) or {}
	}
	size := os.file_size(exe)
	r := os.execute(os.quoted_path(exe))
	assert r.exit_code == 0, r.output
	assert r.output.contains('noscan=true tally=1'), r.output
	println('fixed zero table: file ${size} B')
	assert size < 3 * 1024 * 1024, 'the 4 MB zero table is in the file: ${size} B'
}
