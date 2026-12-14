// Copyright (c) 2019-2024 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by an MIT license
// that can be found in the LICENSE file.
module c

import v.ast

// cx-home/v#74 piece 1, the shadow stack's compiler half (-gc e; piece 6: the
// default, -d vgc_byte_stack_scan turns it and the aligned-only scan off).
// The collector's aligned-only stack scan (piece 2) is sound only if no live
// reference sits at an unaligned stack offset. Those come from clang's SROA
// slices of V aggregates: SROA cuts a local at the edges of its typed accesses,
// and a field narrower than a word read on its own (an option's state byte, a
// struct's leading tag or int) leaves what follows it as one piece that starts
// off a word, copied by memcpy and kept in a byte array of alignment 1 — the
// references in that piece then sit at unaligned addresses (cx-home/v#60: a
// ?cx.Node's element pointer at sp+0x407).
// Every local whose type can be cut that way gets, right after its declaration,
// `vgc_ss_ref(x, <offset of a reference>)` for the first reference of x behind
// each run of narrow fields (vgc_ss_walk; vgc_platform.h): the half word or the
// word that ends where that reference starts, as the operand of
// __builtin_constant_p. To SROA that is a float or a double read, which cannot
// be split: a cut falls on the word where the reference starts, so the piece
// that holds the reference starts on a word. To the machine it is nothing — the
// question is answered late, after the passes that cut locals. The read covers
// the last narrow field before the reference (a string's is_lit, a kind byte
// and the padding behind it, a state byte's word): that field and its padding
// become one piece, as when the function reads the field itself, and no piece
// of padding is left to copy on its own (a ONE-byte read left one: pbm1-ab74ks,
// +16 % on n-body from the locals read by field alone). x stays in registers,
// and nothing has to be computed where x is declared. (Every shape with a real use of x at its
// declaration cost cx 13 to 30 %: pbm1-ab74k / ab74z / ab74u / ab74c.)
// A string, a dynamic array, a sum type, an interface without fields and a
// struct of references followed by small fields cannot be cut off a word and get
// nothing; a C struct, a packed or reordered struct and a long fixed array of
// references get `vgc_ss_pin(&x)`, the address under a memory clobber (x then
// stays whole in its slot, at the price of its registers).

// vgc_ss_on: the shadow stack's compiler half is in force for this build.
fn (g &Gen) vgc_ss_on() bool {
	return g.pref.gc_mode == .vgc && 'vgc_byte_stack_scan' !in g.pref.compile_defines
}

// vgc_ss_refresh fills vgc_ss_types from the table's symbols: every non-pointer
// aggregate (struct, sum type, interface, array, map, string, fixed array, alias
// of one) that carries a reference, by its C name. Options and results carry an
// IError always and are matched by prefix in vgc_ss_is_ref_aggregate.
fn (mut g Gen) vgc_ss_refresh() {
	n := g.table.type_symbols.len
	if n == g.vgc_ss_ntypes {
		return
	}
	for idx in g.vgc_ss_ntypes .. n {
		if idx == 0 {
			continue
		}
		sym := g.table.type_symbols[idx]
		if sym.kind !in [.struct, .sum_type, .interface, .array, .map, .string, .array_fixed, .alias,
			.multi_return] {
			continue
		}
		if sym.cname == '' {
			continue
		}
		typ := ast.idx_to_type(idx)
		if g.contains_ptr(typ) {
			g.vgc_ss_types[sym.cname] = true
			g.vgc_ss_sym[sym.cname] = idx
		}
	}
	g.vgc_ss_ntypes = n
}

// vgc_ss_is_ref_aggregate: a local of C type ctype gets an escape
fn (mut g Gen) vgc_ss_is_ref_aggregate(ctype string) bool {
	return g.vgc_ss_refs_of(ctype).len > 0
}

// VgcSsLeaf: one leaf of a local's type — its byte offset in the local (as the
// compiler lays it out, and as a C constant expression) and whether it is a
// reference or a field narrower than a word
struct VgcSsLeaf {
	off    int
	is_ref bool
	expr   string
}

// vgc_ss_refs_of answers where to cut a local of C type ctype: for each
// reference that is the first one behind a field narrower than a word,
// `<its C offset expression>, <its offset>`; `&` alone for the address form;
// nothing for a type that cannot be cut off a word.
fn (mut g Gen) vgc_ss_refs_of(ctype string) []string {
	if r := g.vgc_ss_refs[ctype] {
		return r
	}
	mut refs := []string{}
	mut typ := ast.Type(0)
	if t := g.vgc_ss_opt[ctype] {
		typ = t
	} else if idx := g.vgc_ss_sym[ctype] {
		typ = ast.idx_to_type(idx)
	} else if ctype.starts_with('_option_') || ctype.starts_with('_result_')
		|| ctype.starts_with('Map_') {
		refs << '&'
	}
	if typ != 0 {
		mut leaves := []VgcSsLeaf{}
		if g.vgc_ss_walk(typ, ctype, 0, '0', 0, mut leaves) {
			// in layout order (a narrow field before a reference at the same
			// offset: a union's members): the first reference behind a narrow
			// field gets the cut, and what follows it is on a word again until
			// the next narrow field
			leaves.sort_with_compare(fn (a &VgcSsLeaf, b &VgcSsLeaf) int {
				if a.off != b.off {
					return a.off - b.off
				}
				return int(a.is_ref) - int(b.is_ref)
			})
			mut dirty := false
			mut cuts := []int{}
			mut last_small := -1
			for l in leaves {
				if !l.is_ref {
					dirty = true
					last_small = l.off
				} else if dirty {
					dirty = false
					if l.off >= 8 && l.off !in cuts && l.expr != '' {
						cuts << l.off
						// the read ends at the reference and covers the last narrow
						// field before it: the upper half of the word when that field
						// starts there (a string's is_lit, a kind byte at +4), else the
						// whole word (a state byte, an array's element_size)
						n := if last_small >= l.off - 4 { 4 } else { 8 }
						refs << '${n}(@, ${l.expr}, ${l.off})'
					} else if l.expr == '' {
						refs = ['&']
						break
					}
				}
			}
			if refs.len > 16 {
				refs = ['&']
			}
		} else {
			refs = ['&']
		}
	}
	g.vgc_ss_refs[ctype] = refs
	return refs
}

// vgc_ss_text: the escape statement(s) for the local `name` of C type ctype
fn (mut g Gen) vgc_ss_text(ctype string, name string) string {
	refs := g.vgc_ss_refs_of(ctype)
	if refs.len == 1 && refs[0] == '&' {
		return ' vgc_ss_pin(&${name});'
	}
	mut out := ''
	for r in refs {
		out += ' vgc_ss_ref${r.replace('@', name)};'
	}
	return out
}

// vgc_ss_size: the C size and alignment of a value of type typ, as cgen lays it
// out. The table's type_size is not that: it answers 4 for every enum (one
// declared `as u8` is a byte) and the error's size for an option or a result
// ({ u8 state; IError err; u8 data[sizeof(T)]; }). 0, 0 for what it cannot lay
// out (a packed or reordered struct, a C type).
fn (mut g Gen) vgc_ss_size(typ_ ast.Type) (int, int) {
	if typ_.has_flag(.option) || typ_.has_flag(.result) {
		base := typ_.clear_option_and_result()
		mut bs := 1
		if base.idx() != ast.void_type_idx && base.idx() != ast.none_type_idx && base.idx() != 0 {
			b, ba := g.vgc_ss_size(base)
			if ba <= 0 {
				return 0, 0
			}
			if b > bs {
				bs = b
			}
		}
		return 32 + (bs + 7) / 8 * 8, 8
	}
	typ := g.unwrap_generic(typ_)
	if typ.is_any_kind_of_pointer() || typ.is_ptr() || typ.has_flag(.shared_f)
		|| typ.has_flag(.atomic_f) {
		return 8, 8
	}
	sym := g.table.sym(typ)
	match sym.kind {
		.alias {
			return g.vgc_ss_size((sym.info as ast.Alias).parent_type)
		}
		.enum {
			return g.table.type_size((sym.info as ast.Enum).typ)
		}
		.string {
			return 16, 8
		}
		.array {
			return 32, 8
		}
		.sum_type {
			return 16 + 8 * (sym.info as ast.SumType).fields.len, 8
		}
		.interface {
			return 24 + 8 * (sym.info as ast.Interface).fields.len, 8
		}
		.array_fixed {
			info := sym.info as ast.ArrayFixed
			es, ea := g.vgc_ss_size(info.elem_type)
			if ea <= 0 || info.size < 0 {
				return 0, 0
			}
			return es * info.size, ea
		}
		.struct, .map, .multi_return {
			mut types := []ast.Type{}
			mut is_union := false
			if sym.kind == .multi_return {
				types = (sym.info as ast.MultiReturn).types.clone()
			} else {
				ssym := if sym.kind == .map { g.table.sym(ast.map_type) } else { sym }
				if ssym.info !is ast.Struct || ssym.language != .v {
					return 0, 0
				}
				info := ssym.info as ast.Struct
				if info.is_minify || info.is_typedef || info.attrs.contains('packed') {
					return 0, 0
				}
				is_union = info.is_union
				types = info.fields.map(it.typ)
			}
			mut size := 0
			mut align := 1
			for t in types {
				fs, fa := g.vgc_ss_size(t)
				if fa <= 0 {
					return 0, 0
				}
				if fa > align {
					align = fa
				}
				if is_union {
					if fs > size {
						size = fs
					}
				} else {
					size = (size + fa - 1) / fa * fa + fs
				}
			}
			return (size + align - 1) / align * align, align
		}
		else {
			if sym.language != .v {
				return 0, 0
			}
			return g.table.type_size(typ)
		}
	}
}

// vgc_ss_walk collects typ's leaves: `off` is the byte offset of the value
// walked in the local, `expr` the same as a C constant expression (the pass
// emits that one; vgc_ss_ref checks the two agree), `cname` its C type. False
// for what the walk cannot place — a C type, a reordered struct, a long fixed
// array of references: the caller pins the local.
fn (mut g Gen) vgc_ss_walk(typ_ ast.Type, cname string, off int, expr string, depth int, mut leaves []VgcSsLeaf) bool {
	if depth > 24 || leaves.len > 512 {
		return false
	}
	if typ_.has_flag(.option) || typ_.has_flag(.result) {
		// { u8 state; IError err; u8 data[sizeof(T)]; } — IError: the object
		// pointer, a u32 tag, the method table (8 + 24 bytes before the value)
		leaves << VgcSsLeaf{off, false, expr}
		leaves << VgcSsLeaf{off + 8, true, '${expr} + __builtin_offsetof(${cname}, err)'}
		leaves << VgcSsLeaf{off + 16, false, '${expr} + __builtin_offsetof(${cname}, err) + 8'}
		base := typ_.clear_option_and_result()
		if base.idx() == ast.void_type_idx || base.idx() == ast.none_type_idx || base.idx() == 0 {
			return true
		}
		return g.vgc_ss_walk(base, g.styp(base), off + 32, '${expr} + __builtin_offsetof(${cname}, data)',
			depth + 1, mut leaves)
	}
	typ := g.unwrap_generic(typ_)
	if typ.is_any_kind_of_pointer() || typ.is_ptr() || typ.has_flag(.shared_f)
		|| typ.has_flag(.atomic_f) {
		leaves << VgcSsLeaf{off, true, expr}
		return true
	}
	sym := g.table.sym(typ)
	if sym.kind == .alias {
		parent := (sym.info as ast.Alias).parent_type
		return g.vgc_ss_walk(parent, g.styp(parent), off, expr, depth + 1, mut leaves)
	}
	if sym.language != .v {
		return false
	}
	match sym.kind {
		.i64, .u64, .f64, .isize, .usize, .function {
			// a whole word that is no reference
			return true
		}
		.i8, .i16, .i32, .int, .u8, .u16, .u32, .f32, .char, .rune, .bool, .enum {
			leaves << VgcSsLeaf{off, false, expr}
			return true
		}
		.voidptr, .byteptr, .charptr, .chan, .thread {
			leaves << VgcSsLeaf{off, true, expr}
			return true
		}
		.string {
			// { u8* str; int len; int is_lit; }
			leaves << VgcSsLeaf{off, true, expr}
			leaves << VgcSsLeaf{off + 8, false, '${expr} + 8'}
			leaves << VgcSsLeaf{off + 12, false, '${expr} + 12'}
			return true
		}
		.array {
			// { void* data; int offset; int len; int cap; flags; int element_size; }
			leaves << VgcSsLeaf{off, true, expr}
			for o in [8, 12, 16, 20, 24] {
				leaves << VgcSsLeaf{off + o, false, '${expr} + ${o}'}
			}
			return true
		}
		.sum_type, .interface {
			// a union of pointers (the object pointer), the u32 tag, (an
			// interface's method table: static, no reference,) then pointers to
			// the common fields
			leaves << VgcSsLeaf{off, true, expr}
			leaves << VgcSsLeaf{off + 8, false, '${expr} + 8'}
			mut nfields := 0
			mut first := 16
			if sym.info is ast.SumType {
				nfields = sym.info.fields.len
			} else if sym.info is ast.Interface {
				nfields = sym.info.fields.len
				first = 24
			}
			for i in 0 .. nfields {
				leaves << VgcSsLeaf{off + first + 8 * i, true, '${expr} + ${first + 8 * i}'}
			}
			return true
		}
		.array_fixed {
			info := sym.info as ast.ArrayFixed
			esize, _ := g.vgc_ss_size(info.elem_type)
			if info.size < 0 || esize <= 0 {
				return false
			}
			if !g.contains_ptr(info.elem_type) {
				// no reference in it: a narrow field in each of its words
				total := esize * info.size
				if total > 4096 {
					return false
				}
				for w := 0; w < total; w += 8 {
					leaves << VgcSsLeaf{off + w, false, '${expr} + ${w}'}
				}
				return true
			}
			if info.size > 16 {
				return false
			}
			ecname := g.styp(info.elem_type)
			for i in 0 .. info.size {
				if !g.vgc_ss_walk(info.elem_type, ecname, off + i * esize, '${expr} + ${i} * sizeof(${ecname})',
					depth + 1, mut leaves) {
					return false
				}
			}
			return true
		}
		.struct, .map {
			// a map is the builtin struct `map`
			ssym := if sym.kind == .map { g.table.sym(ast.map_type) } else { sym }
			scname := if sym.kind == .map { 'map' } else { cname }
			if ssym.info !is ast.Struct {
				return false
			}
			info := ssym.info as ast.Struct
			if info.is_minify || info.is_typedef || info.attrs.contains('packed') {
				return false
			}
			mut cur := 0
			for field in info.fields {
				fsize, falign := g.vgc_ss_size(field.typ)
				if falign <= 0 {
					return false
				}
				foff := if info.is_union { 0 } else { (cur + falign - 1) / falign * falign }
				fcname := g.styp(field.typ)
				if !g.vgc_ss_walk(field.typ, fcname, off + foff, '${expr} + __builtin_offsetof(${scname}, ${c_name(field.name)})',
					depth + 1, mut leaves) {
					return false
				}
				if !info.is_union {
					cur = foff + fsize
				}
			}
			return true
		}
		.multi_return {
			info := sym.info as ast.MultiReturn
			mut cur := 0
			for i, t in info.types {
				fsize, falign := g.vgc_ss_size(t)
				if falign <= 0 {
					return false
				}
				foff := (cur + falign - 1) / falign * falign
				if !g.vgc_ss_walk(t, g.styp(t), off + foff, '${expr} + __builtin_offsetof(${cname}, arg${i})',
					depth + 1, mut leaves) {
					return false
				}
				cur = foff + fsize
			}
			return true
		}
		else {
			return false
		}
	}
}

// vgc_ss_ident_end: the end of the C identifier that starts at i (i itself when none)
fn vgc_ss_ident_end(s string, i int) int {
	mut j := i
	for j < s.len && (s[j].is_letter() || s[j].is_digit() || s[j] == `_`) {
		j++
	}
	return j
}

// vgc_ss_depth_delta adds the line's (, {, [ minus its ), }, ] to depth, skipping
// string and character literals; it returns the new depth.
fn vgc_ss_depth_delta(line string, depth int) int {
	mut d := depth
	mut i := 0
	for i < line.len {
		c := line[i]
		if c == `"` || c == `'` {
			i++
			for i < line.len && line[i] != c {
				if line[i] == `\\` {
					i++
				}
				i++
			}
		} else if c == `/` && i + 1 < line.len && line[i + 1] == `/` {
			break
		} else if c == `(` || c == `{` || c == `[` {
			d++
		} else if c == `)` || c == `}` || c == `]` {
			d--
		}
		i++
	}
	return d
}

// vgc_ss_escapes rewrites a function body's C text: after every declaration
// `<tabs>T name;` or `<tabs>T name = ...;` (one line, or one statement over
// several lines) of a type T that can be cut off a word, it appends T's escape
// for name (vgc_ss_text). `params` are the escapes of the function's by-value
// parameters; they go to the body's first line.
// cx-home/v#129 DESIGN-129 (1): every such local (R1) and every such by-value
// parameter (R2) gets its escape, whether the body names a field of it, only
// reads its narrow fields, or only moves it. A cut does not stay where the
// narrow read is written: an inlined callee's narrow read of a by-value
// argument is a read of the caller's storage (cx-core-code#434: cx's
// eval_reduce_directive passed source_val whole to cx.Node.is_iterator_node,
// which reads the kind byte; clang cut source_val and the element pointer sat
// at sp+0x7c7, which the aligned-only stack scan never read), and once SROA
// cuts one side of a whole copy, the copy becomes piece loads and stores into
// the other. The copy clang makes for a by-value argument is no declared local:
// only the escape in the callee's body, inlined with it, reaches that copy.
fn (mut g Gen) vgc_ss_escapes(body string, params []string) string {
	g.vgc_ss_refresh()
	lines := g.vgc_ss_merge_moved(body.split('\n'), body)
	mut out := []string{cap: lines.len + params.len}
	mut pending := ''
	mut depth := 0
	mut first := true
	for line in lines {
		if first && params.len > 0 {
			// the body text starts right after the function's opening `{`
			mut pesc := []string{}
			for p in params {
				pesc << p.all_after('\x01').trim_left(' ')
			}
			if pesc.len > 0 {
				out << '\t' + pesc.join(' ')
			}
			first = false
		}
		first = false
		if pending != '' {
			depth = vgc_ss_depth_delta(line, depth)
			if depth <= 0 && line.trim_right(' \t').ends_with(';') {
				out << vgc_ss_append(line, pending)
				pending = ''
				depth = 0
			} else {
				out << line
			}
			continue
		}
		mut i := 0
		for i < line.len && (line[i] == `\t` || line[i] == ` `) {
			i++
		}
		// cx-core-code#434: a declaration at column 0 is read as well — an `if` /
		// `match` expression's branch writes its unwrap temp (`_result_T _tN = f();`)
		// with no indent, and that temp, left without its escape, was cut by SROA
		// with the element pointer at an unaligned stack offset (sp+0x7c7) that the
		// aligned-only stack scan never read. The type check below decides, as for
		// an indented line.
		// cx-home/v#129 (the census): a declaration also follows a block's closing
		// `}` on the same line (`}T x = _t2;`, after an `if` / `match` expression's
		// branches), and a discard is a block of its own (`{T _ = x;}`): its escape
		// goes before that block's `}`.
		for i < line.len && line[i] == `}` {
			i++
		}
		mut braced := false
		if i < line.len && line[i] == `{` && line.ends_with(';}') {
			braced = true
			i++
		}
		te := vgc_ss_ident_end(line, i)
		if te == i || te >= line.len || line[te] != ` ` {
			out << line
			continue
		}
		ctype := line[i..te]
		ns := te + 1
		ne := vgc_ss_ident_end(line, ns)
		if ne == ns || ne >= line.len || !g.vgc_ss_is_ref_aggregate(ctype) {
			out << line
			continue
		}
		name := g.vgc_ss_text(ctype, line[ns..ne])
		if braced {
			bd := vgc_ss_depth_delta(line[ne..line.len - 1], 0)
			if bd == 0 && (line[ne..].starts_with(' =') || line[ne] == `;`) {
				out << line[..line.len - 1] + name + '}'
			} else {
				out << line
			}
			continue
		}
		rest := line[ne..]
		if rest == ';' || rest.starts_with('; /*') || rest.starts_with('; //') {
			out << vgc_ss_append(line, name)
			continue
		}
		// (`T x =*(T*)...` : an `as` cast writes no space after the `=`)
		if !rest.starts_with(' =') {
			out << line
			continue
		}
		d := vgc_ss_depth_delta(rest, 0)
		if d == 0 && (rest.trim_right(' \t').ends_with(';') || rest.contains('; /*')) {
			out << vgc_ss_append(line, name)
		} else if d >= 0 {
			// the statement goes on over the next lines (an open bracket, or a
			// call whose `;` is on a line of its own)
			pending = name
			depth = d
			out << line
		} else {
			out << line
		}
	}
	return out.join('\n')
}

// vgc_ss_ident_count: how many times the identifier name stands in s as a whole
// word (not as a part of a longer identifier)
fn vgc_ss_ident_count(s string, name string) int {
	mut n := 0
	mut k := 0
	for {
		j := s.index_after(name, k) or { break }
		e := j + name.len
		k = e
		if j > 0 && (s[j - 1].is_letter() || s[j - 1].is_digit() || s[j - 1] == `_`) {
			continue
		}
		if e < s.len && (s[e].is_letter() || s[e].is_digit() || s[e] == `_`) {
			continue
		}
		n++
	}
	return n
}

// vgc_ss_merge_moved (cx-home/v#131): a temporary that is only moved whole into
// the local declared on the next line —
//	T _tN = <init>;
//	T x = _tN;
// with _tN named nowhere else in the function — is written as `T x = <init>;`:
// the same C, one local less. Since cx-home/v#129 every local carries its guard,
// and for a type the walk cannot place the guard is vgc_ss_pin, which keeps the
// local whole in its own stack slot: the temporary of a struct literal then
// doubled its struct in the frame (cx's code__run_compiled_y: `mut r := CRun{..}`
// with an `if` expression among its fields, 1,104 B more in a frame every level
// of an evaluator recursion holds — 5.13 KB a level against 4.08 KB). No guard
// is dropped: the storage it guarded is gone. Only for the pinned types (a
// guarded temporary of another type keeps its registers and costs no slot).
fn (mut g Gen) vgc_ss_merge_moved(lines []string, body string) []string {
	if !body.contains(' = _t') {
		return lines
	}
	mut out := []string{cap: lines.len}
	mut i := 0
	for i < lines.len {
		line := lines[i]
		if i + 1 < lines.len {
			merged := g.vgc_ss_merge_one(line, lines[i + 1], body)
			if merged != '' {
				out << merged
				i += 2
				continue
			}
		}
		out << line
		i++
	}
	return out
}

fn (mut g Gen) vgc_ss_merge_one(line string, next string, body string) string {
	mut i := 0
	for i < line.len && (line[i] == `\t` || line[i] == ` `) {
		i++
	}
	te := vgc_ss_ident_end(line, i)
	if te == i || te + 3 >= line.len || line[te] != ` ` || line[te + 1] != `_`
		|| line[te + 2] != `t` {
		return ''
	}
	ns := te + 1
	ne := vgc_ss_ident_end(line, ns)
	tmp := line[ns..ne]
	if tmp.len < 3 || !tmp[2..].bytes().all(it.is_digit()) || !line[ne..].starts_with(' = ')
		|| !line.ends_with(';') {
		return ''
	}
	ctype := line[i..te]
	head := line[..te + 1]
	if !next.starts_with(head) || !next.ends_with(' = ${tmp};') {
		return ''
	}
	x := next[head.len..next.len - tmp.len - 4]
	if x == '' || vgc_ss_ident_end(x, 0) != x.len {
		return ''
	}
	refs := g.vgc_ss_refs_of(ctype)
	if refs.len != 1 || refs[0] != '&' {
		return ''
	}
	init := line[ne..]
	if vgc_ss_depth_delta(init, 0) != 0 || vgc_ss_ident_count(init, x) != 0
		|| vgc_ss_ident_count(body, tmp) != 2 {
		return ''
	}
	return head + x + init
}

// vgc_ss_append adds the escape text after the declaration's statement: at the
// line's end, or before a trailing `//` comment (which would swallow it)
fn vgc_ss_append(line string, esc string) string {
	if ci := line.last_index('; //') {
		return line[..ci + 1] + esc + line[ci + 1..]
	}
	return line + esc
}

// vgc_ss_census (-d vgc_ss_census; cx-home/v#129): a check of the escape pass
// that does not share its parsing. Every `T name` of a cuttable type T anywhere
// in the body's C text (at any column, in a `for (...)` head, after another
// declaration on the same line) followed by ` =` or `;` counts as a
// declaration, and every by-value parameter of such a type as one more; each
// must have T's escape for name (vgc_ss_text) in the rewritten body. It prints
// one `vgc_ss_census fn=<f> decls=<n> miss=<m>` line a function to stderr and a
// `vgc_ss_census MISS` line naming each declaration with no escape.
fn (mut g Gen) vgc_ss_census(fname string, body string, params []string) {
	mut decls := 0
	mut miss := 0
	mut seen := map[string]bool{}
	mut msg := ''
	for p in params {
		decls++
		esc := p.split('\x01')[1].trim_space()
		if !body.contains(esc) {
			miss++
			msg += 'vgc_ss_census MISS fn=${fname} param ${p.all_before('\x01')}\n'
		}
	}
	for line in body.split('\n') {
		if line.contains('vgc_ss_census') {
			continue
		}
		mut i := 0
		for i < line.len {
			c := line[i]
			if c == `"` {
				// a string literal's text is no declaration
				i++
				for i < line.len && line[i] != `"` {
					if line[i] == `\\` {
						i++
					}
					i++
				}
				i++
				continue
			}
			if !(c.is_letter() || c == `_`) {
				i++
				continue
			}
			if i > 0 && (line[i - 1].is_digit() || line[i - 1] == `.` || line[i - 1] == `>`) {
				i = vgc_ss_ident_end(line, i)
				continue
			}
			te := vgc_ss_ident_end(line, i)
			ctype := line[i..te]
			if te + 1 < line.len && line[te] == ` ` && g.vgc_ss_is_ref_aggregate(ctype) {
				ns := te + 1
				ne := vgc_ss_ident_end(line, ns)
				if ne > ns && !line[ns].is_digit() && ne < line.len
					&& (line[ne] == `;` || line[ne..].starts_with(' =')) {
					name := line[ns..ne]
					key := '${ctype} ${name}'
					if key !in seen {
						seen[key] = true
						decls++
						if !body.contains(g.vgc_ss_text(ctype, name).trim_space()) {
							miss++
							msg += 'vgc_ss_census MISS fn=${fname} ${key} | ${line.trim_space()}\n'
						}
					}
				}
			}
			i = te
		}
	}
	msg += 'vgc_ss_census fn=${fname} decls=${decls} miss=${miss}\n'
	eprint(msg)
}
