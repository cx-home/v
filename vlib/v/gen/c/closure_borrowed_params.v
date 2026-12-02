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

// collect_borrowed_closure_params answers '<fkey>#<explicit arg index>' for every
// borrowed fn parameter of the program's V functions and methods.
fn collect_borrowed_closure_params(files []&ast.File, table &ast.Table) map[string]bool {
	mut res := map[string]bool{}
	for file in files {
		mut src := ''
		mut src_read := false
		for stmt in file.stmts {
			if stmt !is ast.FnDecl {
				continue
			}
			decl := stmt as ast.FnDecl
			if decl.no_body || decl.language != .v || decl.scope == unsafe { nil } {
				continue
			}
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
				if !src_read {
					src_read = true
					src = util.read_file(file.path) or { '' }
				}
				if fn_param_is_only_called(decl, param.name, src) {
					res['${decl.fkey()}#${i - first}'] = true
				}
			}
		}
	}
	return res
}

fn fn_param_is_only_called(decl ast.FnDecl, name string, src string) bool {
	start := decl.body_pos.pos
	end := decl.scope.end_pos
	// the body's own braces anchor the offsets to this text
	if start <= 0 || end <= start || end >= src.len || src[start] != `{` || src[end] != `}` {
		return false
	}
	mut calls := map[int]bool{}
	for stmt in decl.stmts {
		if !fn_param_count_direct_calls(ast.Node(stmt), name, src, start, end, mut calls) {
			return false
		}
	}
	return calls.len == ident_mentions_in_text(src, start, end, name)
}

// fn_param_count_direct_calls records the position of every `name(...)` it
// reaches. It answers false when the name is mentioned where a call would let
// the closure outlive the function: in a closure or lambda body, a spawned or
// `go` call.
fn fn_param_count_direct_calls(node ast.Node, name string, src string, start int, end int, mut calls map[int]bool) bool {
	if node is ast.Expr {
		match node {
			ast.CallExpr {
				if local_closure_direct_call(node, name) {
					pos := if node.name == '' { node.left.pos().pos } else { node.pos.pos }
					if pos > start && pos + name.len < end && src[pos..pos + name.len] == name {
						calls[pos] = true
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
		if !fn_param_count_direct_calls(child, name, src, start, end, mut calls) {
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
// temporary call_expr destroys once the call has returned. Only for a call that
// is the whole statement with its value unused: nothing is written after it.
fn (mut g Gen) prepare_borrowed_closure_arg_tmps(node ast.CallExpr, mut tmps map[int]string) {
	if g.borrowed_closure_params.len == 0 || node.pos.pos != g.closure_arg_stmt_call_pos
		|| node.language != .v || node.is_fn_var || node.is_field || node.is_fn_a_const
		|| node.is_return_used || g.inside_curry_call {
		return
	}
	key := node.fkey()
	mut order_kept := !node.is_method || closure_arg_hoist_keeps_order(node.left)
	for i, arg in node.args {
		if !order_kept {
			return
		}
		expr := arg.expr.remove_par()
		if expr is ast.AnonFn && !arg.is_mut && expr.inherited_vars.len > 0
			&& '${key}#${i}' in g.borrowed_closure_params {
			tmp := g.new_tmp_var()
			fn_type := g.fn_var_signature(ast.void_type, expr.decl.return_type,
				expr.decl.params.map(it.typ), tmp)
			line := g.go_before_last_stmt().trim_space()
			g.empty_line = true
			g.write('${fn_type} = ')
			g.expr(ast.Expr(arg.expr))
			g.writeln(';')
			g.set_current_pos_as_last_stmt_pos()
			g.write(line)
			tmps[arg.pos.pos] = tmp
			g.closure_frame_arg_tmps[arg.pos.pos] = tmp
			continue
		}
		order_kept = closure_arg_hoist_keeps_order(arg.expr)
	}
}
