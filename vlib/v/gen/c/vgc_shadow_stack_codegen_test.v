// cx-home/v#74 pieces 1, 5 and 6: under -gc e (the default; -d vgc_byte_stack_scan
// turns it off) the declaration of every local clang can cut off a word is
// followed by vgc_ss_ref8 / vgc_ss_ref4(x, <C offset>, <offset>) (the word / the
// half word before it is read) for the first reference of it
// behind each run of fields narrower than a word: a struct's buffer behind its
// leading tag; an option temporary's error behind its state byte and its
// value's buffer behind the error's tag and the value's own tag; the same for
// such a struct passed by value — whether the function names a field of it or
// only moves it (cx-home/v#129 DESIGN-129 (1)): a cut travels along every whole
// move — an inlined callee's narrow read of a by-value argument is a read of the
// caller's storage, and a whole copy of a cut local is rewritten as piece loads
// and stores — so every storage of a cuttable type carries its guard. A type
// that cannot be cut that way gets
// nothing: a string (the data pointer is the first word), a struct whose one
// reference comes before its ints, a scalar, a pointer-free struct. The -d
// vgc_byte_stack_scan build emits none.
import os

const vgc_ss_codegen_vexe = @VEXE

const vgc_ss_src = "struct Wide {\n\ttag u8\n\tbuf []u8\n}\n\nstruct Lean {\n\tname string\n\tn int\n}\n\nstruct Pair {\n\ta string\n\tb string\n}\n\nstruct Flat {\n\ta int\n\tb u8\n}\n\nfn find(n int) ?Wide {\n\tif n > 0 {\n\t\treturn Wide{tag: 1, buf: []u8{len: n}}\n\t}\n\treturn none\n}\n\nfn keep(w Wide, l Lean, f Flat) int {\n\treturn w.buf.len + l.name.len + f.a\n}\n\nfn main() {\n\tcount := 3\n\tname := 'x'.repeat(count)\n\tw := find(count) or { Wide{} }\n\tw2 := w\n\tl := Lean{name: name, n: 1}\n\tf := Flat{a: 1}\n\tpr := Pair{a: name, b: name}\n\tmut m := map[string]int{}\n\tm[name] = 1\n\tprintln(keep(w2, l, f) + name.len + m.len + int(w.tag) + pr.b.len)\n}\n"

fn gen_c(flags string) string {
	tmp_dir := os.join_path(os.vtmp_dir(), 'vgc_ss_codegen_${os.getpid()}')
	os.mkdir_all(tmp_dir) or { panic(err) }
	src := os.join_path(os.real_path(tmp_dir), 'vgc_ss.vv')
	os.write_file(src, vgc_ss_src) or { panic(err) }
	cmd := '${os.quoted_path(vgc_ss_codegen_vexe)} -gc e ${flags} -o - ${os.quoted_path(src)}'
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

fn test_the_build_reads_the_words_whose_narrow_field_can_cut_a_reference_off_a_word() {
	c := gen_c('')
	main_body := fn_body(c, 'void main__main(void) {')
	assert main_body != '', c
	// Wide { tag u8; buf []u8 }, its tag read in this function: a cut where
	// buf starts
	assert main_body.contains('main__Wide w = '), main_body
	assert main_body.contains(' vgc_ss_ref8(w, 0 + __builtin_offsetof(main__Wide, buf), 8);'), main_body
	// Pair { a string; b string }: a cut where b starts; the read is a's is_lit
	// (the half word before b)
	assert main_body.contains(' vgc_ss_ref4(pr, 0 + __builtin_offsetof(main__Pair, b), 16);'), main_body
	// the same type, only moved here (declared, passed on): it gets its guard too
	// (v#129: the cut reaches it through the whole copy from w and through the
	// inlined callee it is passed to)
	assert main_body.contains('main__Wide w2 = w; vgc_ss_ref8(w2, 0 + __builtin_offsetof(main__Wide, buf), 8);'), main_body
	// ?Wide: a cut where the error starts (behind the state byte) and where the
	// value's buf starts (behind the error's tag and the value's own tag)
	assert main_body.contains('_option_main__Wide _t1 = main__find(count); vgc_ss_ref8(_t1, 0 + __builtin_offsetof(_option_main__Wide, err), 8); vgc_ss_ref8(_t1, 0 + __builtin_offsetof(_option_main__Wide, data) + __builtin_offsetof(main__Wide, buf), 40);'), main_body
	// the data pointer is a string's first word; Lean's one reference comes
	// before its ints
	assert main_body.contains('string name = '), main_body
	assert !main_body.contains('(name,') && !main_body.contains('(&name)'), main_body
	assert main_body.contains('main__Lean l = '), main_body
	assert !main_body.contains('ref8(l,') && !main_body.contains('ref4(l,') && !main_body.contains('vgc_ss_pin(&l)'), main_body
	assert !main_body.contains('ref8(count,') && !main_body.contains('ref4(count,') && !main_body.contains('vgc_ss_pin(&count)'), main_body
	assert !main_body.contains('ref8(f,') && !main_body.contains('ref4(f,') && !main_body.contains('vgc_ss_pin(&f)'), main_body
	// a map (the builtin struct: ints, then its buffers): a cut where its first
	// buffer starts
	assert main_body.contains('(m, 0 + __builtin_offsetof(map, key_values) + __builtin_offsetof(DenseArray, ') && main_body.contains('vgc_ss_ref'), main_body
	assert !main_body.contains('vgc_ss_pin('), main_body
	keep_body := fn_body(c, 'int main__keep(main__Wide w, main__Lean l, main__Flat f) {')
	assert keep_body.contains('vgc_ss_ref8(w, 0 + __builtin_offsetof(main__Wide, buf), 8);'), keep_body
	assert !keep_body.contains('ref8(l,') && !keep_body.contains('ref4(l,') && !keep_body.contains('ref8(f,') && !keep_body.contains('ref4(f,'), keep_body
	assert !c.contains('vgc_ss_escape('), 'the address-of-everything escape is gone'
}

fn test_the_byte_scan_build_emits_no_escape() {
	c := gen_c('-d vgc_byte_stack_scan')
	assert !c.contains('vgc_ss_ref') && !c.contains('vgc_ss_pin('), 'the -d vgc_byte_stack_scan build carries an escape'
}

// cx-home/v#129 (DESIGN-129 (1) R2; it replaces v#74 lever 3's reads-only skip):
// EVERY by-value parameter of a cuttable type gets its guard on the body's first
// line, the one read only at narrow fields laid out before its cut (a kind byte,
// a flag) and the one passed on whole included. The copy clang makes for a
// by-value argument is no declared local, so no line of the caller's C text can
// guard it: the guard in the callee's body is the only one that reaches it, and
// it is inlined with the callee. The small accessor that reads only the kind
// byte is the shape that cut cx's eval_reduce_directive source_val
// (cx-core-code#434: cx.Node.is_iterator_node inlined, the element pointer left
// at sp+0x7c7, which the aligned-only stack scan never read). A local only
// passed whole to such accessors (main's n here) gets its guard as well (R1).
const vgc_ss_narrow_src = "struct Node {\n\tkind u8\n\tflags u8\n\tbuf []u8\n}\n\nfn (n Node) is_leaf() bool {\n\treturn n.kind == 1 && n.flags == 0\n}\n\nfn (n Node) size() int {\n\treturn n.buf.len\n}\n\nfn (n Node) passed() int {\n\treturn size_of(n)\n}\n\nfn size_of(n Node) int {\n\treturn if n.kind == 2 { n.buf.len } else { 0 }\n}\n\nfn main() {\n\tn := Node{kind: 1, buf: []u8{len: 3}}\n\tprintln(n.is_leaf())\n\tprintln(n.size() + n.passed())\n}\n"

fn test_every_by_value_parameter_and_local_passed_whole_gets_its_guard() {
	tmp_dir := os.join_path(os.vtmp_dir(), 'vgc_ss_narrow_${os.getpid()}')
	os.mkdir_all(tmp_dir) or { panic(err) }
	src := os.join_path(os.real_path(tmp_dir), 'vgc_ss_narrow.vv')
	os.write_file(src, vgc_ss_narrow_src) or { panic(err) }
	cmd := '${os.quoted_path(vgc_ss_codegen_vexe)} -gc e -o - ${os.quoted_path(src)}'
	res := os.execute(cmd)
	os.rmdir_all(tmp_dir) or {}
	assert res.exit_code == 0, '${cmd}\n${res.output}'
	c := res.output
	guard := 'vgc_ss_ref8(n, 0 + __builtin_offsetof(main__Node, buf), 8);'
	// read only at the kind byte and a flag: its guard all the same
	leaf := fn_body(c, 'bool main__Node_is_leaf(main__Node n) {')
	assert leaf.contains(guard), leaf
	size := fn_body(c, 'int main__Node_size(main__Node n) {')
	assert size.contains(guard), size
	// passed on whole, no field named: its guard all the same
	passed := fn_body(c, 'int main__Node_passed(main__Node n) {')
	assert passed.contains(guard), passed
	size_of := fn_body(c, 'int main__size_of(main__Node n) {')
	assert size_of.contains(guard), size_of
	// the caller's local, only passed whole to the accessors
	main_body := fn_body(c, 'void main__main(void) {')
	assert main_body.contains(guard), main_body
}

// cx-home/v#129 (the census, -d vgc_ss_census, over cx's C): two more places a
// declaration sits. A `match` expression whose branch has statements ends its
// branches with `}` and writes the declaration after it on the same line
// (`}main__Wide res = _t1;`); a discard is a block of its own
// (`{main__Wide _ = w;}`), whose escape goes before its `}`. Both went without
// an escape: with R1 + R2 alone cx's C had 62 declarations left bare, these
// two shapes and `T x =*(T*)...` (an `as` cast with no space after the `=`).
const vgc_ss_shapes_src = "struct Wide {\n\ttag u8\n\tbuf []u8\n}\n\nfn mk(n int) Wide {\n\treturn Wide{tag: 1, buf: []u8{len: n}}\n}\n\nfn pick(name string) u8 {\n\tres := match name {\n\t\t'a' {\n\t\t\tk := name.len + 1\n\t\t\tmk(k)\n\t\t}\n\t\t'b' { mk(2) }\n\t\telse { mk(3) }\n\t}\n\treturn res.tag\n}\n\nfn main() {\n\tw := mk(2)\n\t_ := w\n\tprintln(pick('a'))\n}\n"

fn test_a_declaration_after_a_branch_close_and_a_discard_get_their_guard() {
	tmp_dir := os.join_path(os.vtmp_dir(), 'vgc_ss_shapes_${os.getpid()}')
	os.mkdir_all(tmp_dir) or { panic(err) }
	src := os.join_path(os.real_path(tmp_dir), 'vgc_ss_shapes.vv')
	os.write_file(src, vgc_ss_shapes_src) or { panic(err) }
	cmd := '${os.quoted_path(vgc_ss_codegen_vexe)} -gc e -o - ${os.quoted_path(src)}'
	res := os.execute(cmd)
	os.rmdir_all(tmp_dir) or {}
	assert res.exit_code == 0, '${cmd}\n${res.output}'
	c := res.output
	pick := fn_body(c, 'u8 main__pick(string name) {')
	assert pick.contains('}main__Wide res = _t1; vgc_ss_ref8(res, 0 + __builtin_offsetof(main__Wide, buf), 8);'), pick
	main_body := fn_body(c, 'void main__main(void) {')
	assert main_body.contains('{main__Wide _ = w; vgc_ss_ref8(_, 0 + __builtin_offsetof(main__Wide, buf), 8);}'), main_body
}

// cx-home/v#131: a struct literal with an `if` expression among its fields is
// written through a temporary — `T _t1 = (T){..}; T r = _t1;`. Since
// cx-home/v#129 every local carries its guard, and for a type the walk cannot
// place (Big: a fixed array of 200 structs) the guard is vgc_ss_pin, which
// keeps the local whole in its own stack slot: the temporary doubled the struct
// in the frame (cx's code__run_compiled_y held two code__CRun, 1,104 B more in
// a frame every level of an evaluator recursion holds). The temporary, named
// nowhere else, is not written: `T r = (T){..}; vgc_ss_pin(&r);`. A local that
// is named again (mk2's t) stays as it is. And a `&map[..]..` parameter is a
// pointer — one word, nothing to cut — and gets no pin.
const vgc_ss_moved_src = "struct Ref {\nmut:\n\ts string\n\tn int\n}\n\nstruct Big {\nmut:\n\ttag u8\n\tfv  [200]Ref\n\tp   &int = unsafe { nil }\n\tk   int\n}\n\n@[noinline]\nfn use(mut r Big) int {\n\tr.k++\n\treturn r.k + r.fv[0].n\n}\n\n@[noinline]\nfn held(m &map[string]int, c bool) int {\n\treturn if c { m.len } else { 0 }\n}\n\n@[noinline]\nfn mk(p &int, c bool) int {\n\tmut r := Big{\n\t\tp: if c { unsafe { nil } } else { unsafe { p } }\n\t\tk: 3\n\t}\n\treturn use(mut r)\n}\n\n@[noinline]\nfn mk2(p &int, c bool) int {\n\tt := Big{\n\t\tp: if c { unsafe { nil } } else { unsafe { p } }\n\t\tk: 4\n\t}\n\tmut a := t\n\tmut b := t\n\treturn use(mut a) + use(mut b)\n}\n\nfn main() {\n\tx := 5\n\tm := {\n\t\t'a': 1\n\t}\n\tprintln(mk(&x, false) + mk2(&x, true) + held(&m, true))\n}\n"

fn test_a_pinned_temporary_only_moved_into_a_local_is_not_written() {
	tmp_dir := os.join_path(os.vtmp_dir(), 'vgc_ss_moved_${os.getpid()}')
	os.mkdir_all(tmp_dir) or { panic(err) }
	src := os.join_path(os.real_path(tmp_dir), 'vgc_ss_moved.vv')
	os.write_file(src, vgc_ss_moved_src) or { panic(err) }
	cmd := '${os.quoted_path(vgc_ss_codegen_vexe)} -gc e -o - ${os.quoted_path(src)}'
	res := os.execute(cmd)
	os.rmdir_all(tmp_dir) or {}
	assert res.exit_code == 0, '${cmd}\n${res.output}'
	c := res.output
	mk := fn_body(c, 'int main__mk(int* p, bool c) {')
	assert mk != '', c
	assert mk.contains('\tmain__Big r = ((main__Big){'), mk
	assert mk.contains('; vgc_ss_pin(&r);'), mk
	assert !mk.contains('_t1'), mk
	assert mk.count('vgc_ss_pin(') == 1, mk
	// t is named twice after its declaration: it stays, with its pin, and so do
	// the two locals it is copied into
	mk2 := fn_body(c, 'int main__mk2(int* p, bool c) {')
	assert mk2 != '', c
	assert mk2.count('vgc_ss_pin(') >= 3, mk2
	assert mk2.contains('main__Big a = t; vgc_ss_pin(&a);'), mk2
	assert mk2.contains('main__Big b = t; vgc_ss_pin(&b);'), mk2
	// a pointer parameter is not pinned
	held := fn_body(c, 'int main__held(Map_string_int* m, bool c) {')
	assert held != '', c
	assert !held.contains('vgc_ss_pin('), held
}
