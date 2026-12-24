// vgc_cm_moves_test.v — cx-home/v#145: a list or map that holds the only reference to each of
// its strings keeps them whole while delete, insert, reverse_in_place, sort, rotate_left and the
// map's compaction move the slots under a concurrent mark (concurrent_barrier/cm_moves.v).
//
// Run: ./v -gc e -cc cc test bench/parallel-alloc/vgc_cm_moves_test.v
module main

import os

const ops = ['delete', 'insert', 'reverse', 'sort', 'rotate', 'map', 'big']

fn test_a_move_inside_a_buffer_keeps_every_string() {
	src := os.join_path(@DIR, 'concurrent_barrier', 'cm_moves.v')
	exe := os.join_path(os.vtmp_dir(), 'vgc_cm_moves_${os.getpid()}')
	r :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -cc cc -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, r.output
	defer {
		os.rm(exe) or {}
	}
	mut red := []string{}
	for op in ops {
		steps := if op == 'sort' { 400 } else { 4000 }
		for bg in ['0', '1'] {
			o :=
				os.execute('OP=${op} STEPS=${steps} VGC_CM=1 VGC_CM_BG=${bg} ${os.quoted_path(exe)}')
			if o.exit_code != 0 || !o.output.contains(' bad=0') {
				red << '${op} bg=${bg}: ${o.output.trim_space()}'
			}
		}
	}
	assert red.len == 0, red.join('\n')
}
