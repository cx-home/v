module c

import v.ast
import v.util

// A capturing closure keeps its captured values in a block that only
// `closure_try_destroy` gives back (cx-home/v#103). A closure written as an
// argument can be destroyed as soon as the call's statement ends when the callee
// cannot have kept it: its parameter is only ever CALLED in the callee's body —
// never read as a value (stored, returned, passed on, captured, spawned).
//
// The answer must never be wrong towards "only called" (a kept closure that is
// destroyed is a use after free), and Node.children() does not reach every
// expression. So the walk only COUNTS the direct calls it reaches, each one
// checked against the source text at its position, and the parameter is
// borrowed only when that count equals the number of times its name is written
// in the function's body: every mention is then a call that was seen. A mention
// the walk cannot reach, or one in a comment or a string, leaves the two counts
// apart and the closure is kept, as before.

// A parameter that is handed on is still borrowed when it goes, as it is, to a
// parameter that is itself borrowed (cx-home/v#104): `fn each(f) { run(f) }`
// keeps f no longer than run does. The set is the least fixed point — it starts
// from the parameters that are only called and grows by the ones that are only
// called or handed to a member — so a cycle of functions passing a closure
// around is never borrowed on its own word.
//
// `@[closure_borrow]` on a V function states the same of every fn parameter it
// has, for a body the walk cannot read: a parameter that is also printed,
// compared with nil, or given to a C function that keeps nothing once it has
// returned (qsort, bsearch). It is a promise by the function's author; a
// function that stores such a parameter must not carry it.

struct BorrowCandidate {
	decl ast.FnDecl
	name string
	key  string
	src  string
}

// collect_borrowed_closure_params answers '<fkey>#<explicit arg index>' for every
// borrowed fn parameter of the program's V functions and methods.
fn collect_borrowed_closure_params(files []&ast.File, table &ast.Table) map[string]bool {
	mut res := map[string]bool{}
	mut cands := []BorrowCandidate{}
	mut methods := map[string]bool{}
	for file in files {
		mut src := ''
		mut src_read := false
		for stmt in file.stmts {
			if stmt !is ast.FnDecl {
				continue
			}
			decl := stmt as ast.FnDecl
			if decl.is_method {
				methods[decl.fkey()] = true
			}
			if decl.no_body || decl.language != .v || decl.scope == unsafe { nil } {
				continue
			}
			promised := decl.attrs.any(it.name == 'closure_borrow')
			first := if decl.is_method { 1 } else { 0 }
			for i := first; i < decl.params.len; i++ {
				param := decl.params[i]
				if param.is_mut || param.is_shared || param.is_atomic || param.is_hidden
					|| param.name.len == 0 || param.name == '_' || param.typ == 0
					|| param.typ.is_ptr() || param.typ.has_flag(.option)
					|| param.typ.has_flag(.result) || param.typ.has_flag(.variadic)
					|| param.typ.has_flag(.generic) {
					continue
				}
				if table.final_sym(param.typ).kind != .function {
					continue
				}
				key := '${decl.fkey()}#${i - first}'
				if promised {
					res[key] = true
					continue
				}
				if !src_read {
					src_read = true
					src = util.read_file(file.path) or { '' }
				}
				cands << BorrowCandidate{
					decl: decl
					name: param.name
					key:  key
					src:  src
				}
			}
		}
	}
	// each round only adds; a chain of n functions needs n rounds, and stopping
	// early only leaves a closure kept
	for _ in 0 .. 12 {
		mut grew := false
		for cand in cands {
			if cand.key in res {
				continue
			}
			if fn_param_is_only_called(cand.decl, cand.name, cand.src, res) {
				res[cand.key] = true
				grew = true
			}
		}
		if !grew {
			break
		}
	}
	// a method of the builtin `array` is called with the caller's own array type
	// as its receiver (`[]int`): the same answer under each array type's key
	mut on_array := []string{}
	for key, _ in res {
		for prefix in ['${int(ast.array_type)}.', '${int(ast.array_type.ref())}.'] {
			if key.starts_with(prefix) {
				on_array << key[prefix.len..]
			}
		}
	}
	if on_array.len > 0 {
		for idx, sym in table.type_symbols {
			if sym.kind != .array || idx == ast.array_type_idx {
				continue
			}
			typ := ast.new_type(idx)
			for rest in on_array {
				// not for a method this array type declares itself
				name := rest.all_before_last('#')
				if '${int(typ)}.${name}' in methods || '${int(typ.ref())}.${name}' in methods {
					continue
				}
				res['${int(typ)}.${rest}'] = true
				res['${int(typ.ref())}.${rest}'] = true
			}
		}
	}
	return res
}

fn fn_param_is_only_called(decl ast.FnDecl, name string, src string, borrowed map[string]bool) bool {
	start := decl.body_pos.pos
	end := decl.scope.end_pos
	// the body's own braces anchor the offsets to this text
	if start <= 0 || end <= start || end >= src.len || src[start] != `{` || src[end] != `}` {
		return false
	}
	mut calls := map[int]bool{}
	for stmt in decl.stmts {
		if !fn_param_count_direct_calls(ast.Node(stmt), name, src, start, end, borrowed, mut calls) {
			return false
		}
	}
	return calls.len == ident_mentions_in_text(src, start, end, name)
}

// closure_call_takes_borrowed reports whether `node` is a call the borrowed set
// can speak for: a V function or method named in the source, not a fn value.
@[inline]
fn closure_call_takes_borrowed(node ast.CallExpr) bool {
	return node.language == .v && !node.is_fn_var && !node.is_field && !node.is_fn_a_const
}

// closure_arg_unwrap answers the argument without its parentheses and plain
// casts: the checker writes a closure given to a `fn (voidptr, voidptr) int`
// parameter (sort_with_compare) as `voidptr(closure)`.
fn closure_arg_unwrap(expr ast.Expr) ast.Expr {
	mut e := expr
	for {
		if e is ast.ParExpr {
			e = e.expr
		} else if e is ast.CastExpr {
			if e.has_arg {
				break
			}
			e = e.expr
		} else {
			break
		}
	}
	return e
}

// closure_arg_is_borrowed_var reports whether argument i of the call `key` is
// the variable `name` itself, handed to a borrowed parameter.
fn closure_arg_is_borrowed_var(arg ast.CallArg, name string, key string, i int, borrowed map[string]bool) bool {
	if arg.is_mut {
		return false
	}
	expr := closure_arg_unwrap(arg.expr)
	return expr is ast.Ident && expr.name == name && '${key}#${i}' in borrowed
}

// closure_call_borrows_var reports whether the call hands `name` to at least one
// borrowed parameter.
fn closure_call_borrows_var(node ast.CallExpr, name string, borrowed map[string]bool) bool {
	if borrowed.len == 0 || node.args.len == 0 || !closure_call_takes_borrowed(node) {
		return false
	}
	mut key := ''
	for i, arg in node.args {
		if arg.is_mut {
			continue
		}
		expr := closure_arg_unwrap(arg.expr)
		if expr is ast.Ident && expr.name == name {
			if key == '' {
				key = node.fkey()
			}
			if '${key}#${i}' in borrowed {
				return true
			}
		}
	}
	return false
}

// fn_param_count_direct_calls records the position of every `name(...)` it
// reaches, and of every `name` it reaches as the argument of a borrowed
// parameter. It answers false when the name is mentioned where a call would let
// the closure outlive the function: in a closure or lambda body, a spawned or
// `go` call.
fn fn_param_count_direct_calls(node ast.Node, name string, src string, start int, end int, borrowed map[string]bool, mut calls map[int]bool) bool {
	if node is ast.Expr {
		match node {
			ast.CallExpr {
				if local_closure_direct_call(node, name) {
					pos := if node.name == '' { node.left.pos().pos } else { node.pos.pos }
					if pos > start && pos + name.len < end && src[pos..pos + name.len] == name {
						calls[pos] = true
					}
				}
				if closure_call_borrows_var(node, name, borrowed) {
					key := node.fkey()
					for i, arg in node.args {
						if closure_arg_is_borrowed_var(arg, name, key, i, borrowed) {
							pos := closure_arg_unwrap(arg.expr).pos().pos
							if pos > start && pos + name.len < end
								&& src[pos..pos + name.len] == name {
								calls[pos] = true
							}
						}
					}
				}
			}
			ast.AnonFn, ast.LambdaExpr, ast.GoExpr, ast.SpawnExpr {
				return !local_closure_var_mentioned_in_node(node, name)
			}
			else {}
		}
	}
	// the parts Node.children() leaves out; a part reached twice counts once
	mut more := []ast.Node{}
	match node {
		ast.IfBranch {
			more << ast.Node(ast.Expr(node.cond))
		}
		ast.Stmt {
			match node {
				ast.ForStmt {
					if !node.is_inf {
						more << ast.Node(ast.Expr(node.cond))
					}
				}
				ast.ForCStmt {
					if node.has_init {
						more << ast.Node(node.init)
					}
					if node.has_cond {
						more << ast.Node(ast.Expr(node.cond))
					}
					if node.has_inc {
						more << ast.Node(node.inc)
					}
				}
				ast.ForInStmt {
					more << ast.Node(ast.Expr(node.cond))
					more << ast.Node(ast.Expr(node.high))
				}
				else {}
			}
		}
		ast.Expr {
			match node {
				ast.IndexExpr {
					more << ast.Node(ast.Expr(node.or_expr))
				}
				ast.ArrayInit {
					if node.has_len {
						more << ast.Node(ast.Expr(node.len_expr))
					}
					if node.has_cap {
						more << ast.Node(ast.Expr(node.cap_expr))
					}
					if node.has_init {
						more << ast.Node(ast.Expr(node.init_expr))
					}
				}
				else {}
			}
		}
		else {}
	}

	more << node.children()
	for child in more {
		if !fn_param_count_direct_calls(child, name, src, start, end, borrowed, mut calls) {
			return false
		}
	}
	return true
}

@[inline]
fn is_ident_byte(c u8) bool {
	return (c >= `a` && c <= `z`) || (c >= `A` && c <= `Z`) || (c >= `0` && c <= `9`) || c == `_`
}

// ident_mentions_in_text counts `name` written as a whole word in src[start..end].
@[direct_array_access]
fn ident_mentions_in_text(src string, start int, end int, name string) int {
	mut n := 0
	mut i := start
	for i + name.len <= end {
		if src[i] == name[0] && !is_ident_byte(src[i - 1]) && src[i..i + name.len] == name
			&& !is_ident_byte(src[i + name.len]) {
			n++
			i += name.len
			continue
		}
		i++
	}
	return n
}

// closure_arg_hoist_keeps_order reports whether writing `expr` after a closure
// argument that was moved in front of the statement cannot change what either
// one reads: it calls nothing and assigns nothing.
fn closure_arg_hoist_keeps_order(expr ast.Expr) bool {
	return match expr {
		ast.Ident, ast.IntegerLiteral, ast.FloatLiteral, ast.BoolLiteral, ast.CharLiteral,
		ast.StringLiteral, ast.EnumVal, ast.Nil, ast.EmptyExpr, ast.AnonFn {
			true
		}
		ast.ParExpr {
			closure_arg_hoist_keeps_order(expr.expr)
		}
		ast.SelectorExpr {
			closure_arg_hoist_keeps_order(expr.expr)
		}
		ast.CastExpr {
			!expr.has_arg && closure_arg_hoist_keeps_order(expr.expr)
		}
		ast.PrefixExpr {
			expr.op in [.amp, .minus, .not, .bit_not, .mul]
				&& closure_arg_hoist_keeps_order(expr.right)
		}
		ast.InfixExpr {
				expr.op in [.plus, .minus, .mul, .div, .mod, .amp, .pipe, .xor, .left_shift, .right_shift, .eq, .ne, .lt, .gt, .le, .ge]
				&& closure_arg_hoist_keeps_order(expr.left)
				&& closure_arg_hoist_keeps_order(expr.right)
		}
		else {
			false
		}
	}
}

// prepare_borrowed_closure_arg_tmps moves every capturing closure literal that
// is an argument of a borrowed parameter in front of the statement, into a
// temporary. For a call that is the whole statement with its value unused,
// call_expr destroys it once the call has returned: nothing is written after
// it. For a call closure_value_calls_begin listed, the statement's end does.
fn (mut g Gen) prepare_borrowed_closure_arg_tmps(node ast.CallExpr, mut tmps map[int]string) {
	if g.borrowed_closure_params.len == 0 || !closure_call_takes_borrowed(node)
		|| g.inside_curry_call {
		return
	}
	// the call is the whole statement: destroyed by call_expr right after it;
	// its value is used: destroyed when the statement ends (cx-home/v#104)
	at_stmt_end := node.pos.pos in g.closure_value_call_poss
	if !at_stmt_end && (node.pos.pos != g.closure_arg_stmt_call_pos || node.is_return_used) {
		return
	}
	key := node.fkey()
	mut order_kept := !node.is_method || closure_arg_hoist_keeps_order(node.left)
	for i, arg in node.args {
		if !order_kept {
			return
		}
		expr := closure_arg_unwrap(arg.expr)
		if expr is ast.AnonFn && !arg.is_mut && expr.inherited_vars.len > 0
			&& '${key}#${i}' in g.borrowed_closure_params {
			tmp := g.new_tmp_var()
			// a cast argument keeps its cast: the temporary holds what was passed
			fn_type := if arg.expr.remove_par() is ast.CastExpr {
				'voidptr ${tmp}'
			} else {
				g.fn_var_signature(ast.void_type, expr.decl.return_type,
					expr.decl.params.map(it.typ), tmp)
			}
			line := g.go_before_last_stmt().trim_space()
			g.empty_line = true
			g.write('${fn_type} = ')
			g.expr(ast.Expr(arg.expr))
			g.writeln(';')
			g.set_current_pos_as_last_stmt_pos()
			g.write(line)
			g.closure_frame_arg_tmps[arg.pos.pos] = tmp
			if at_stmt_end {
				g.closure_stmt_end_tmps << tmp
				g.closure_stmt_end_arg_poss << arg.pos.pos
			} else {
				tmps[arg.pos.pos] = tmp
			}
			continue
		}
		order_kept = closure_arg_hoist_keeps_order(arg.expr)
	}
}

// A call whose value is used (cx-home/v#104): `x := run(n, fn [a] { … })`,
// `return 1 + run(…)`, `twice(run(…))`. The closure cannot be destroyed where the
// call is written — the rest of the statement is still to come — so it is
// hoisted in front of the statement like the others and destroyed when the
// statement ends (before the `return`). Moving the closure's creation to the
// front must not change what it captures: every other part of the statement
// that could run before it calls nothing and assigns nothing
// (closure_arg_hoist_keeps_order), and it is never under a condition (`&&`,
// `||`, an `if` or `match` value, an `or` block): those stay as they were.

struct ClosureValueMark {
	active   bool
	poss     []int
	tmps     []string
	arg_poss []int
}

// call_has_borrowed_closure_arg reports whether the call has a capturing closure
// literal as the argument of a parameter its function only calls.
fn (g &Gen) call_has_borrowed_closure_arg(node ast.CallExpr) bool {
	if g.borrowed_closure_params.len == 0 || node.args.len == 0
		|| !closure_call_takes_borrowed(node) || g.inside_curry_call {
		return false
	}
	mut key := ''
	for i, arg in node.args {
		expr := closure_arg_unwrap(arg.expr)
		if expr is ast.AnonFn && !arg.is_mut && expr.inherited_vars.len > 0 {
			if key == '' {
				key = node.fkey()
			}
			if '${key}#${i}' in g.borrowed_closure_params {
				return true
			}
		}
	}
	return false
}

// closure_value_call_in_expr finds the one such call `expr` always evaluates,
// with nothing in front of it that calls or assigns.
fn (g &Gen) closure_value_call_in_expr(expr ast.Expr) int {
	match expr {
		ast.ParExpr {
			return g.closure_value_call_in_expr(expr.expr)
		}
		ast.CastExpr {
			if expr.has_arg {
				return -1
			}
			return g.closure_value_call_in_expr(expr.expr)
		}
		ast.PrefixExpr {
			if expr.op !in [.minus, .not, .bit_not] {
				return -1
			}
			return g.closure_value_call_in_expr(expr.right)
		}
		ast.InfixExpr {
			if expr.op !in [.plus, .minus, .mul, .div, .mod, .amp, .pipe, .xor, .left_shift,
				.right_shift, .eq, .ne, .lt, .gt, .le, .ge] {
				return -1
			}
			if closure_arg_hoist_keeps_order(expr.left) {
				return g.closure_value_call_in_expr(expr.right)
			}
			if closure_arg_hoist_keeps_order(expr.right) {
				return g.closure_value_call_in_expr(expr.left)
			}
			return -1
		}
		ast.CallExpr {
			if g.call_has_borrowed_closure_arg(expr) {
				return expr.pos.pos
			}
			// a call that takes the value as one of its arguments
			if expr.or_block.kind != .absent
				|| (expr.is_method && !closure_arg_hoist_keeps_order(expr.left)) {
				return -1
			}
			mut at := -1
			for i, arg in expr.args {
				if !closure_arg_hoist_keeps_order(arg.expr) {
					if at != -1 {
						return -1
					}
					at = i
				}
			}
			if at == -1 {
				return -1
			}
			return g.closure_value_call_in_expr(expr.args[at].expr)
		}
		else {
			return -1
		}
	}
}

// closure_value_calls_begin lists the value-used call of the statement about to
// be written; closure_value_calls_end destroys what it hoisted.
fn (mut g Gen) closure_value_calls_begin(node ast.Stmt) ClosureValueMark {
	if g.borrowed_closure_params.len == 0 || g.fn_decl == unsafe { nil } || g.inside_for_c_stmt
		|| g.inside_ternary > 0 || node !in [ast.AssignStmt, ast.Return, ast.ExprStmt] {
		if g.closure_value_call_poss.len == 0 {
			return ClosureValueMark{}
		}
		// a statement inside the listed one (a block used as a value): its own
		// calls are not listed, and the outer list waits
		mark := ClosureValueMark{
			active:   true
			poss:     g.closure_value_call_poss
			tmps:     g.closure_stmt_end_tmps
			arg_poss: g.closure_stmt_end_arg_poss
		}
		g.closure_value_call_poss = []int{}
		g.closure_stmt_end_tmps = []string{}
		g.closure_stmt_end_arg_poss = []int{}
		return mark
	}
	mut at := -1
	match node {
		ast.AssignStmt {
			if node.left.len == 1 && node.right.len == 1 && !node.is_static && !node.is_volatile
				&& closure_arg_hoist_keeps_order(node.left[0]) {
				at = g.closure_value_call_in_expr(node.right[0])
			}
		}
		ast.Return {
			if node.exprs.len == 1 {
				at = g.closure_value_call_in_expr(node.exprs[0])
			}
		}
		ast.ExprStmt {
			at = g.closure_value_call_in_expr(node.expr)
		}
		else {}
	}

	if at == -1 && g.closure_value_call_poss.len == 0 && g.closure_stmt_end_tmps.len == 0 {
		return ClosureValueMark{}
	}
	mark := ClosureValueMark{
		active:   true
		poss:     g.closure_value_call_poss
		tmps:     g.closure_stmt_end_tmps
		arg_poss: g.closure_stmt_end_arg_poss
	}
	g.closure_value_call_poss = if at == -1 { []int{} } else { [at] }
	g.closure_stmt_end_tmps = []string{}
	g.closure_stmt_end_arg_poss = []int{}
	return mark
}

fn (mut g Gen) closure_value_calls_end(mark ClosureValueMark) {
	if !mark.active {
		return
	}
	if g.closure_stmt_end_tmps.len > 0 {
		// only behind a finished statement; anywhere else the closures are kept
		tail := g.out.last_n(16).trim_space()
		if tail.ends_with(';') || tail.ends_with('}') {
			g.closure_stmt_end_destroy()
		} else {
			for pos in g.closure_stmt_end_arg_poss {
				g.closure_frame_arg_tmps.delete(pos)
			}
		}
	}
	g.closure_value_call_poss = mark.poss
	g.closure_stmt_end_tmps = mark.tmps
	g.closure_stmt_end_arg_poss = mark.arg_poss
}

// closure_stmt_end_destroy writes the destruction of the closures hoisted for
// the statement being written; a `return` calls it before it leaves.
fn (mut g Gen) closure_stmt_end_destroy() {
	if g.closure_stmt_end_tmps.len == 0 {
		return
	}
	if !g.empty_line {
		g.writeln('')
	}
	for tmp in g.closure_stmt_end_tmps {
		g.writeln('builtin__closure__closure_try_destroy((voidptr)${tmp});')
	}
	for pos in g.closure_stmt_end_arg_poss {
		g.closure_frame_arg_tmps.delete(pos)
	}
	g.closure_stmt_end_tmps = []string{}
	g.closure_stmt_end_arg_poss = []int{}
}
