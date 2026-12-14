// https://github.com/cx-home/v/issues/129 (cx-core-code#434): under -gc e the machine stack is
// read at aligned words only (cx-home/v#74 piece 6), which is sound only if every local clang can
// cut off a word carries its shadow guard (vgc_ss_ref, vgc_shadow.v). The branch of an `if` /
// `match` expression writes the temporary that unwraps a result or an option (`_result_T _tN =
// f();`) at column 0, and vgc_ss_escapes skipped every column-0 line: the temporary went
// unguarded, clang cut it, and an optimized cx kept a source sequence's element pointer only at
// sp+0x7c7, which the scan never read — the element was freed and a fold answered over another
// value. Every such temporary of a cuttable type now carries its guard, in each shape below: an
// `if` with `!` and with `?`, a `match` with `!` and with `?`, a nested `if`, a multi-return; the `or { }` block that
// answers a value (already guarded: its temporaries are indented) is kept as a check.
import os

const vgc_bt_vexe = @VEXE

const vgc_bt_src = "module main\n\nstruct Pl {\n\ta int\n}\n\nstruct Nd {\n\tk u8\n\tf u16\n\tp &Pl = unsafe { nil }\n}\n\nfn mk(i int) !Nd {\n\tif i < 0 {\n\t\treturn error('neg')\n\t}\n\treturn Nd{k: 1, p: &Pl{a: i}}\n}\n\nfn mko(i int) ?Nd {\n\tif i < 0 {\n\t\treturn none\n\t}\n\treturn Nd{k: 1, p: &Pl{a: i}}\n}\n\nfn two(i int) !(Nd, Nd) {\n\tif i < 0 {\n\t\treturn error('neg')\n\t}\n\treturn Nd{k: 1, p: &Pl{a: i}}, Nd{k: 2, p: &Pl{a: i + 1}}\n}\n\nfn if_res(c bool, i int) !int {\n\tx := if c { mk(i)! } else { mk(i + 1)! }\n\treturn x.p.a\n}\n\nfn if_opt(c bool, i int) ?int {\n\tx := if c { mko(i)? } else { mko(i + 1)? }\n\treturn x.p.a\n}\n\nfn match_res(k int, i int) !int {\n\tx := match k {\n\t\t0 { mk(i)! }\n\t\t1 { mk(i + 1)! }\n\t\telse { mk(i + 2)! }\n\t}\n\treturn x.p.a\n}\n\nfn match_opt(k int, i int) ?int {\n\tx := match k {\n\t\t0 { mko(i)? }\n\t\t1 { mko(i + 1)? }\n\t\telse { mko(i + 2)? }\n\t}\n\treturn x.p.a\n}\n\nfn or_val(i int) int {\n\tx := mk(i) or { mk(0) or { Nd{} } }\n\treturn x.p.a\n}\n\nfn nested(c bool, d bool, i int) !int {\n\tx := if c {\n\t\tif d { mk(i)! } else { mk(i + 1)! }\n\t} else {\n\t\tmk(i + 2)!\n\t}\n\treturn x.p.a\n}\n\nfn multi(c bool, i int) !int {\n\ta, b := if c { two(i)! } else { two(i + 1)! }\n\treturn a.p.a + b.p.a\n}\n\nfn main() {\n\tprintln(if_res(true, 1) or { 0 } + (if_opt(true, 1) or { 0 }) + (match_res(1, 1) or { 0 }) + (match_opt(1, 1) or { 0 }) + or_val(1) + (nested(true, false, 1) or { 0 }) + (multi(true, 1) or { 0 }))\n}\n"

fn gen_c(flags string) string {
	tmp_dir := os.join_path(os.vtmp_dir(), 'vgc_bt_codegen_${os.getpid()}')
	os.mkdir_all(tmp_dir) or { panic(err) }
	src := os.join_path(os.real_path(tmp_dir), 'vgc_bt.vv')
	os.write_file(src, vgc_bt_src) or { panic(err) }
	cmd := '${os.quoted_path(vgc_bt_vexe)} -gc e ${flags} -o - ${os.quoted_path(src)}'
	res := os.execute(cmd)
	os.rmdir_all(tmp_dir) or {}
	assert res.exit_code == 0, '${cmd}\n${res.output}'
	return res.output
}

fn fn_body(c string, head string) string {
	i := c.index(head) or { return '' }
	rest := c[i..]
	j := rest.index('\n}\n') or { return rest }
	return rest[..j]
}

// unwrap_temps answers the body's declarations of a result / option temporary of a type that
// holds a reference behind a narrow field (Nd, the multi-return of two Nd)
fn unwrap_temps(body string) []string {
	mut out := []string{}
	for line in body.split('\n') {
		t := line.trim_left(' \t')
		if (t.starts_with('_result_main__Nd _t')
			|| t.starts_with('_option_main__Nd _t')
			|| t.starts_with('_result_multi_return_main__Nd_main__Nd _t')) && t.contains(' = ') {
			out << line
		}
	}
	return out
}

fn check_fn(c string, head string, want int) {
	body := fn_body(c, head)
	assert body != '', head
	temps := unwrap_temps(body)
	assert temps.len == want, '${head}: ${temps.len} unwrap temporaries, want ${want}\n${body}'
	for line in temps {
		assert line.contains(' vgc_ss_ref8('), '${head}: an unwrap temporary with no guard:\n${line}\n${body}'
	}
}

fn test_every_unwrap_temporary_of_a_branch_carries_its_guard() {
	c := gen_c('')
	check_fn(c, '_result_int main__if_res(bool c, int i) {', 2)
	check_fn(c, '_option_int main__if_opt(bool c, int i) {', 2)
	check_fn(c, '_result_int main__match_res(int k, int i) {', 3)
	check_fn(c, '_option_int main__match_opt(int k, int i) {', 3)
	check_fn(c, 'int main__or_val(int i) {', 2)
	check_fn(c, '_result_int main__nested(bool c, bool d, int i) {', 3)
	check_fn(c, '_result_int main__multi(bool c, int i) {', 2)
}

fn test_the_byte_scan_build_still_emits_no_guard() {
	c := gen_c('-d vgc_byte_stack_scan')
	assert !c.contains('vgc_ss_ref') && !c.contains('vgc_ss_pin('), 'the -d vgc_byte_stack_scan build carries an escape'
}
