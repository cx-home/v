// vgc_wb_impure_base_test.v — https://github.com/cx-home/v/issues/151: a pointer
// store whose base is not a pure lvalue (`n.cold().leaf = v`, `n.cs[zero()].leaf = v`,
// `n.mc['k'].leaf = v`, `(if c { a } else { b }).leaf = v`, `n.cold().m['k'] = v`,
// `n.cold().arr[0] = v`) carried no gate under -gc e: gen_cm_write_barrier writes
// the gate as a second copy of the base in front of the statement and dropped
// every base it could not write twice. Under the young regime a young object
// stored that way into an old one was swept by the next minor
// (bench/parallel-alloc/vgc_young_store_shapes_test.v). The base is now
// evaluated once, where the statement evaluates it, into a void* temporary; the
// gate runs there and the second gate names the temporary. `(*p).f = v` and
// `val.$(field.name) = v` had no case at all and gate `p` / `val`.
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

fn gen_c(name string) string {
	src := os.join_path(os.dir(@FILE), 'testdata', 'vgc_wb', '${name}.vv')
	out := os.join_path(os.vtmp_dir(), 'vgc_wb_${name}_${os.getpid()}.c')
	res :=
		os.execute('${os.quoted_path(vexe)} -gc e -o ${os.quoted_path(out)} ${os.quoted_path(src)}')
	assert res.exit_code == 0, res.output
	c := os.read_file(out) or { panic(err) }
	os.rm(out) or {}
	return c
}

fn test_a_store_through_a_base_that_is_not_a_pure_lvalue_gates_the_base_it_evaluates_once() {
	c := gen_c('impure_base')
	// function, the text of the base's evaluation, the gate's argument over the temporary
	for shape in [
		['main__s_call', 'main__Nd_cold(', '((main__Cold*)TMP)'],
		['main__s_call_inner', 'main__Nd_cold(', '((main__Cold*)TMP)'],
		['main__s_call_index', 'main__Nd_cold(', '(((main__Cold*)TMP)->arr).data'],
		['main__s_call_map', 'main__Nd_cold(', '(((main__Cold*)TMP)->m).key_values.values'],
		['main__s_index_call', 'main__zero(', '((main__Cold*)TMP)'],
		['main__s_map_str', 'builtin__map_get_and_set(', '((main__Cold*)TMP)'],
		['main__s_last', 'builtin__array_last(', '((main__Cold*)TMP)'],
		['main__s_if', '= n->c;', '((main__Cold*)TMP)'],
	] {
		body := fn_body(c, shape[0])
		assert body.len > 0, '${shape[0]} not emitted'
		assert body.count('vgc_wb_gate(') == 1, '${shape[0]} has not one gate:\n${body}'
		assert body.count('vgc_wb_gate_again(') == 1, '${shape[0]} has not one second gate:\n${body}'
		assert body.count(shape[1]) == 1, '${shape[0]} evaluates its base not once:\n${body}'
		// the temporary: declared 0 in front of the statement, assigned where the
		// base is evaluated, named by both gates
		decl := body.split_into_lines().map(it.trim_space()).filter(it.starts_with('void* _t')
			&& it.ends_with(' = 0;'))
		assert decl.len == 1, '${shape[0]} declares not one temporary:\n${body}'
		tmp := decl[0].all_after('void* ').all_before(' ')
		gate := shape[2].replace('TMP', tmp)
		assert body.contains('(${tmp} = (void*)('), '${shape[0]} does not assign ${tmp} at the evaluation:\n${body}'
		assert body.contains(', vgc_wb_gate((voidptr)(${gate})), ${tmp}))'), '${shape[0]}: no gate on ${gate} at the evaluation:\n${body}'
		assert body.contains('if (${tmp}) { vgc_wb_gate_again((voidptr)(${gate})); }'), '${shape[0]}: no second gate on ${gate}:\n${body}'
		// the stop count is read in front of the statement, before the gate
		lines := body.split_into_lines().map(it.trim_space())
		epoch := lines.filter(it.starts_with('size_t _t') && it.ends_with(' = vgc_wb_epoch_now();'))
		assert epoch.len == 1, '${shape[0]} reads the stop count not once:\n${body}'
		assert lines.index(epoch[0]) < lines.index(lines.filter(it.contains('vgc_wb_gate('))[0]), '${shape[0]}: the stop count is read after the gate:\n${body}'
	}
}

fn test_a_store_through_a_dereference_in_parentheses_and_a_comptime_selector_gate_the_pointer() {
	c := gen_c('impure_base')
	deref := fn_body(c, 'main__s_paren_deref')
	assert deref.count('vgc_wb_gate((voidptr)(p));') == 1, 'main.s_paren_deref:\n${deref}'
	assert deref.count('vgc_wb_gate_again((voidptr)(p));') == 1, 'main.s_paren_deref:\n${deref}'
	ct := fn_body(c, 'main__s_comptime_T_main__Cold')
	assert ct.count('vgc_wb_gate((voidptr)(val));') == 1, 'main.s_comptime:\n${ct}'
	assert ct.count('vgc_wb_gate_again((voidptr)(val));') == 1, 'main.s_comptime:\n${ct}'
	// a pure base keeps the gate in front of the statement and takes no temporary
	direct := fn_body(c, 'main__s_direct')
	assert direct.count('vgc_wb_gate((voidptr)(c));') == 1, 'main.s_direct:\n${direct}'
	assert !direct.contains('void* _t'), 'main.s_direct takes a temporary:\n${direct}'
}

// the order of base, index and value is the one the statement had without the
// gate: the answer below is V main 38b3c07766's, clang on arm64 and on x86-64
fn test_the_gate_moves_no_evaluation() {
	src := os.join_path(os.dir(@FILE), 'testdata', 'vgc_wb', 'impure_base_order.vv')
	exe := os.join_path(os.vtmp_dir(), 'vgc_wb_impure_base_order_${os.getpid()}')
	res :=
		os.execute('${os.quoted_path(vexe)} -gc e -cc cc -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert res.exit_code == 0, res.output
	defer {
		os.rm(exe) or {}
	}
	want := os.read_file(os.join_path(os.dir(@FILE), 'testdata', 'vgc_wb', 'impure_base_order.out')) or {
		panic(err)
	}
	for env in ['VGC_YOUNG=1', 'VGC_YOUNG=0'] {
		r := os.execute('${env} ${os.quoted_path(exe)}')
		assert r.exit_code == 0, '${env}: ${r.output}'
		assert r.output == want, '${env}: the order moved:\n${r.output}'
	}
}

// the census (-d vgc_wb_audit, assign.v cm_audit): a pointer-bearing assignment
// the emitter leaves without a gate for a reason outside its closed list
// (stack, global, meta, no_wb) prints a `WBAUDIT ungated` line. None over the
// shapes of https://github.com/cx-home/v/issues/151 and the modes of
// https://github.com/cx-home/v/issues/149 (V main 38b3c07766 printed 13 lines
// over the first and saw none of the second: it read the name a gate carried,
// not the object the store lands in).
fn test_the_census_prints_no_ungated_store_over_the_shapes_and_the_modes() {
	for name in ['store_shapes.v', 'smartcast_store.v'] {
		src := os.join_path(@VEXEROOT, 'bench', 'parallel-alloc', 'young', name)
		out := os.join_path(os.vtmp_dir(), 'vgc_wb_census_${os.getpid()}.c')
		res :=
			os.execute('${os.quoted_path(vexe)} -gc e -d vgc_wb_audit -o ${os.quoted_path(out)} ${os.quoted_path(src)} 2>&1')
		os.rm(out) or {}
		assert res.exit_code == 0, res.output
		lines := res.output.split_into_lines().filter(it.starts_with('WBAUDIT'))
		assert lines.len == 0, '${name}: ${lines.len} ungated\n${lines.join('\n')}'
	}
}
