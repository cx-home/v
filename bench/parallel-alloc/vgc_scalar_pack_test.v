// vgc_scalar_pack_test.v — pointer-free scalars stay together when the tables
// leave the root scan (https://github.com/cx-home/v/issues/133).
//
// The first cut of that change put a pointer-free fixed array in the section
// the scalars already had, in definition order, and the zero scalars in the
// zero tables' section. A program's few hundred hot scalar words were then
// spread between its tables: cx-dev's `--version` touched five more 16 KB
// pages at start-up (peak resident size 7,536,640 B before, 7,618,560 B
// after; dev2, 5 runs of 5 alike). The scalars now keep the section they had
// before (`vnoscan`), zero or not, and the tables have their own two.
//   - scalar_pack/words.v declares six scalars and a four-word tally between
//     seven tables of 64 KB: their addresses span under 16 KB (a table of at
//     most 256 B stays with the scalars: with the small tables in the tables'
//     sections cx-dev still touched four of the five pages);
//   - every scalar and table word it asks about is inside an excluded range.
//
// Run: ./v -gc e test bench/parallel-alloc/vgc_scalar_pack_test.v
module main

import os

fn test_scalars_between_tables_lie_together() {
	src := os.join_path(os.dir(@FILE), 'scalar_pack', 'words.v')
	exe := os.join_path(os.vtmp_dir(), 'vgc_scalar_pack_${os.getpid()}')
	b :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -enable-globals -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert b.exit_code == 0, b.output
	defer {
		os.rm(exe) or {}
	}
	r := os.execute(os.quoted_path(exe))
	assert r.exit_code == 0, r.output
	assert r.output.contains('noscan=true a=12'), r.output
	span := r.output.all_after('span=').all_before(' ').int()
	println('scalar pack: span ${span} B')
	assert span < 16 * 1024, 'the scalars are spread between the tables: span ${span} B'
}
