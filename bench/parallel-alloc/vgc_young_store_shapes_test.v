// vgc_young_store_shapes_test.v — the objects stored through a base that is not a
// pure lvalue survive the minor cycles after the store
// (https://github.com/cx-home/v/issues/151). cgen's gen_cm_write_barrier wrote
// the gate as a second copy of the base in front of the statement, so it gated
// only a base it could write twice and dropped the rest: `n.cold().leaf = v`
// (the issue's shape: 27 stores of cx-core-code's compiled_def.v),
// `n.cold().inn.leaf = v`, `n.cs.last().leaf = v`, `n.cs[zero()].leaf = v`,
// `n.mc['k'].leaf = v`, `(if c { a } else { b }).leaf = v`, `n.cold().m['k'] = v`,
// `n.cold().arr[0] = v`, `(*p).leaf = v`, `val.$(field.name) = v`. Under the
// young regime a young object stored that way into an old holder left no card
// and the next minor swept it: 19,999 or 20,000 of 20,000 lost on nine of the
// ten on V main 38b3c07766 (call_index 0). Shape: young/store_shapes.v, one
// SHAPE an arm, 20,000 old holders, three minors after the stores; bad = holders
// whose object changed. SHAPE=direct (`c := n.cold(); c.leaf = v`) is the
// control that was always gated.
module main

import os

// ascast, ascast_call and smart land in a sum-type variant's box
// (https://github.com/cx-home/v/issues/149); ascast_call reaches it through a
// base that is evaluated once
const shapes = ['call', 'call_inner', 'call_index', 'call_map', 'index_call', 'map_str', 'last',
	'paren_deref', 'if', 'comptime', 'ascast', 'ascast_call', 'smart', 'direct']

fn build(defs string) string {
	src := os.join_path(@DIR, 'young', 'store_shapes.v')
	exe := os.join_path(os.vtmp_dir(), 'vgc_store_shapes_${os.getpid()}')
	r :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -cc cc ${defs} -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, r.output
	return exe
}

fn test_objects_stored_through_a_base_that_is_not_a_pure_lvalue_survive_the_minors() {
	exe := build('')
	defer {
		os.rm(exe) or {}
	}
	for shape in shapes {
		for round in 0 .. 3 {
			r := os.execute('VGC_YOUNG=1 SHAPE=${shape} ${os.quoted_path(exe)}')
			lines := r.output.split_into_lines().filter(it.starts_with('shape=${shape} '))
			assert lines.len == 1, r.output
			if round == 0 {
				println('vgc_young_store_shapes VGC_YOUNG=1: ${lines[0]}')
			}
			assert !lines[0].contains('minors=0 '), 'no minor cycle ran: ${lines[0]}'
			assert lines[0].ends_with(' bad=0'), lines[0]
			assert r.exit_code == 0, r.output
		}
		r := os.execute('VGC_YOUNG=0 SHAPE=${shape} ${os.quoted_path(exe)}')
		assert r.exit_code == 0, 'VGC_YOUNG=0 SHAPE=${shape}: ${r.output}'
		assert r.output.contains(' bad=0'), r.output
	}
}

// -d vgc_cm_verify marks the heap again from zero at every termination and
// counts what the cycle's own mark missed: 0 on every shape, with the
// concurrent middle off, on and forced
fn test_no_cycle_misses_an_object_stored_through_such_a_base() {
	exe := build('-d vgc_cm_verify')
	defer {
		os.rm(exe) or {}
	}
	for shape in shapes {
		for cm in ['0', '1', '2'] {
			r :=
				os.execute('VGC_GCTRACE=2 VGC_YOUNG=1 VGC_CM=${cm} SHAPE=${shape} ${os.quoted_path(exe)} 2>&1')
			assert r.exit_code == 0, 'VGC_CM=${cm} SHAPE=${shape}: ${r.output}'
			assert r.output.contains(' bad=0'), r.output
			read := r.output.split_into_lines().filter(it.contains(' missed='))
			assert read.len > 0, 'VGC_CM=${cm} SHAPE=${shape}: no cycle printed its missed count'
			missed := read.filter(!it.contains(' missed=0'))
			assert missed.len == 0, 'VGC_CM=${cm} SHAPE=${shape}: ${missed.join('\n')}'
		}
	}
}

// the holders are permanent: on V main 38b3c07766 the same shapes lose their
// objects under VGC_YOUNG=0 too
fn test_objects_stored_through_such_a_base_into_a_permanent_holder_survive() {
	exe := build('')
	defer {
		os.rm(exe) or {}
	}
	for shape in shapes {
		for env in ['PERM=1 VGC_YOUNG=0', 'PERM=1 VGC_YOUNG=1'] {
			r := os.execute('${env} SHAPE=${shape} ${os.quoted_path(exe)}')
			assert r.exit_code == 0, '${env} SHAPE=${shape}: ${r.output}'
			assert r.output.contains(' bad=0'), r.output
		}
	}
}
