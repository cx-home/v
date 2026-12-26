// vgc_wb_ptr_index_test.v — https://github.com/cx-home/v/issues/93: `p[i] = v`
// through a raw pointer (p a `&T`, T pointer-bearing) is a heap store as surely as
// `a[i] = v` into an array's buffer, and under -gc e it is gated before and after
// the store (assign.v gen_cm_write_barrier). The gate names the element, not p
// (https://github.com/cx-home/v/issues/155): i may be negative, and a young
// collection reads an old object from the lowest granule gated to its end. Before,
// the IndexExpr arm gated array, fixed-array and map element stores only, so the
// store went unrecorded: under the young regime a young object stored into an old
// buffer was swept by the next minor (bench/parallel-alloc/vgc_young_ptr_index_test.v).
// A pointer-free element (`&int`) carries no gate.
import os

const vexe = @VEXE

fn fn_body(c string, name string) string {
	mut out := []string{}
	mut inside := false
	for l in c.split_into_lines() {
		if !inside {
			inside = l.contains(' ${name}(') && l.trim_space().ends_with('{')
			continue
		}
		if l == '}' {
			break
		}
		out << l
	}
	return out.join('\n')
}

// element_gates: n stores, each over a temporary that takes the element's address
// and is gated in front of the store, and again when a stop ran
fn element_gates(body string, n int, address string, name string) {
	assert body.len > 0, '${name} not emitted'
	assert body.count(' = (void*)${address}') == n, '${name}: address:\n${body}'
	assert body.count(', vgc_wb_gate((voidptr)(_t') == n, '${name}: gate:\n${body}'
	assert body.count('vgc_wb_gate_again((voidptr)(_t') == n, '${name}: second gate:\n${body}'
	assert !body.contains('(voidptr)(p)'), '${name} gates p:\n${body}'
}

// the stores land where they did
fn test_the_program_runs() {
	src := os.join_path(os.dir(@FILE), 'testdata', 'vgc_wb', 'ptr_index.vv')
	exe := os.join_path(os.vtmp_dir(), 'vgc_wb_ptr_index_${os.getpid()}')
	for flags in ['-gc e -cc cc', '-gc none'] {
		b :=
			os.execute('${os.quoted_path(vexe)} ${flags} -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
		assert b.exit_code == 0, '${flags}: ${b.output}'
		r := os.execute(os.quoted_path(exe))
		os.rm(exe) or {}
		assert r.exit_code == 0, r.output
		assert r.output.trim_space().split_into_lines() == ['1 1 7', '[1, 2, 2, 2]',
			'1 2 2 -1 9 1 2 3 2'], '${flags}: ${r.output}'
	}
}

fn test_a_pointer_index_store_of_a_pointer_bearing_value_gates_the_pointer() {
	src := os.join_path(os.dir(@FILE), 'testdata', 'vgc_wb', 'ptr_index.vv')
	out := os.join_path(os.vtmp_dir(), 'vgc_wb_ptr_index_${os.getpid()}.c')
	res :=
		os.execute('${os.quoted_path(vexe)} -gc e -o ${os.quoted_path(out)} ${os.quoted_path(src)}')
	assert res.exit_code == 0, res.output
	c := os.read_file(out)!
	os.rm(out) or {}
	ptr := fn_body(c, 'main__store_ptr')
	assert ptr.len > 0, 'main.store_ptr not emitted'
	element_gates(ptr, 1, '&(p[i])', 'main.store_ptr')
	element_gates(fn_body(c, 'main__store_cell'), 1, '&(p[i])', 'main.store_cell')
	element_gates(fn_body(c, 'main__store_field'), 1, '&(p[i])', 'main.store_field')
	element_gates(fn_body(c, 'main__store_call'), 1, '&(p[main__prev(at)])', 'main.store_call')
	element_gates(fn_body(c, 'main__store_two'), 2, '&(p[', 'main.store_two')
	assert c.contains('vgc_wb_gate((voidptr)((dst)->data));'), 'main.copy_all: the buffer of a mut array'
	// one body an instantiation
	assert c.count('main__store_generic_T_') >= 4, 'main.store_generic not emitted'
	ints := fn_body(c, 'main__store_ints')
	assert ints.len > 0, 'main.store_ints not emitted'
	assert !ints.contains('vgc_wb_gate'), 'a pointer-free element is gated:\n${ints}'
}
