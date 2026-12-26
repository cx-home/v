// vgc_wb_map_index_test.v — cx-core-code#208: `m[k] = v` compiles to
// `*map_get_and_set(&m, &k, &zero) = v`, a store through the pointer into the
// map's value buffer that map_set (which only inserts a new key's zero value)
// never sees. Under -gc e the statement gates the entry before and after the
// store (assign.v cm_map_entry_store); a map whose values hold no pointer carries no gate.
// Without the gate, a value stored into a permanent map (cx-home/v#15) was
// never re-scanned and was swept while the map named it (perm_gen.v path f).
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

// entry_gates: n stores, each written over a temporary that takes the entry's
// address and is gated in front of the store, and again when a stop ran
// (https://github.com/cx-home/v/issues/155)
fn entry_gates(body string, n int, name string) {
	assert body.count('_t') > 0, '${name} not emitted'
	assert body.count(' = (void*)builtin__map_get_and_set(') == n, '${name}:\n${body}'
	assert body.count(', vgc_wb_gate((voidptr)(_t') == n, '${name}: gate:\n${body}'
	assert body.count('{ vgc_wb_gate_again((voidptr)(_t') == n, '${name}: second gate:\n${body}'
	assert !body.contains('key_values.values));'), '${name} gates the whole buffer:\n${body}'
}

fn test_a_map_index_store_gates_its_entry_before_and_after() {
	src := os.join_path(os.dir(@FILE), 'testdata', 'vgc_wb', 'map_index.vv')
	out := os.join_path(os.vtmp_dir(), 'vgc_wb_map_index_${os.getpid()}.c')
	res :=
		os.execute('${os.quoted_path(vexe)} -gc e -o ${os.quoted_path(out)} ${os.quoted_path(src)}')
	assert res.exit_code == 0, res.output
	c := os.read_file(out)!
	os.rm(out) or {}
	field := fn_body(c, 'main__store_field')
	assert field.contains('map_get_and_set'), 'the store is no longer a get_and_set store:\n${field}'
	// two statements, each gated at its entry before and after the store
	entry_gates(field, 2, 'main.store_field')
	entry_gates(fn_body(c, 'main__store_local'), 1, 'main.store_local')
	// a `mut` map parameter is a pointer in C
	param := fn_body(c, 'main__store_param')
	assert param.contains('map_get_and_set((map*)pm,'), param
	entry_gates(param, 1, 'main.store_param')
	// a right side written in front of the statement
	entry_gates(fn_body(c, 'main__store_or'), 1, 'main.store_or')
	entry_gates(fn_body(c, 'main__store_if'), 2, 'main.store_if')
	// map.set gates the entry itself: no gate of the statement's
	str := fn_body(c, 'main__store_str')
	assert str.contains('map_set(') && !str.contains('vgc_wb_gate('), 'main.store_str:\n${str}'
	// two left sides: the buffers are gated before and after
	two := fn_body(c, 'main__store_two')
	assert two.count('key_values.values));') == 4, 'main.store_two:\n${two}'
	ints := fn_body(c, 'main__store_ints')
	assert ints.len > 0, 'main.store_ints not emitted'
	assert !ints.contains('vgc_wb_gate'), 'a pointer-free map value is gated:\n${ints}'
}
