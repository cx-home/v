// vgc_young_moves_test.v — https://github.com/cx-home/v/issues/155: a young object whose only name
// an operation of vlib moves DOWN inside an old buffer survives the next minor cycle (`-gc e`).
// A minor reads an old object from the lowest granule a gate named to its end (the doc at
// vgc_minor_cards in vlib/builtin/vgc_gc_d_vgc.c.v), so the contract of every move and store is: a
// gate at or below the slot written, in the same object. young/moves.v: 64 old buffers, one young
// record each. Under -d vgc_cm_verify every cycle is marked again from zero and the objects the
// minor lost are counted: missed=0 in every row.
//
// The control moves the reference the same way by a bare vmemmove: it MUST count misses, else the
// rows above it prove nothing.
//
// A store through a raw pointer with a negative index, `unsafe { p[-100] = v }`, lands below p: the
// gate names the element, not p (vlib/v/gen/c/assign.v). Before, those rows counted misses.
//
// Run: ./v -gc e -cc cc test bench/parallel-alloc/vgc_young_moves_test.v
module main

import os

fn build() string {
	src := os.join_path(@DIR, 'young', 'moves.v')
	exe := os.join_path(os.vtmp_dir(), 'vgc_moves_${os.getpid()}')
	r :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -cc cc -d vgc_cm_verify -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, r.output
	return exe
}

// run answers the program's line and the objects the verifier counted lost, all cycles together
fn run(exe string, env string) (string, int) {
	r :=
		os.execute('${env} VGC_YOUNG=1 VGC_YOUNG_LIVE_MB=0 VGC_GCTRACE=2 ${os.quoted_path(exe)} 2>&1')
	lines := r.output.split_into_lines()
	done := lines.filter(it.starts_with('done bad='))
	assert done.len == 1, '${env}: exit ${r.exit_code}: ${r.output#[-600..]}'
	assert !r.output.contains('is in another buffer'), '${env}: the operation left the old buffer'
	assert done[0].contains(' before=0 minors=1 '), '${env}: ${done[0]}'
	minors := lines.filter(it.contains('] minor '))
	assert minors.len > 0, '${env}: no minor cycle in the trace'
	mut missed := 0
	for l in minors {
		assert l.contains(' missed='), '${env}: ${l}'
		missed += l.all_after(' missed=').int()
	}
	println('${env}: missed=${missed} ${done[0]}')
	return done[0], missed
}

fn check(rows []string) {
	exe := build()
	defer {
		os.rm(exe) or {}
	}
	mut red := []string{}
	for env in rows {
		done, missed := run(exe, env)
		if missed != 0 || !done.starts_with('done bad=0 ') {
			red << '${env}: missed=${missed} ${done}'
		}
	}
	assert red.len == 0, red.join('\n')
}

fn test_the_control_a_move_without_a_gate_is_counted() {
	exe := build()
	defer {
		os.rm(exe) or {}
	}
	_, missed := run(exe, 'OP=bare')
	assert missed > 0, 'a bare vmemmove was not counted: the rows of this file prove nothing'
}

fn test_vlibs_moves_gate_at_or_below_the_slot_they_write() {
	// a merge sort of 1,025 (11 passes) ends in its scratch block, one of 513 (10) in the list; longer
	// lists' blocks would bring a minor before the move
	check(['OP=insert', 'OP=insert_many', 'OP=delete', 'OP=delete_many', 'OP=reverse',
		'OP=sort LEN=512', 'OP=sort LEN=1024', 'OP=sort_cmp LEN=512', 'OP=sort_cmp LEN=1024',
		'OP=rotate_left', 'OP=rotate_right', 'OP=copy', 'OP=map'])
}

fn test_a_store_below_the_pointer_gates_the_element() {
	check(['OP=neg', 'OP=negcall', 'OP=negcell', 'OP=negfield'])
}
