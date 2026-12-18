// perm_born.v — BORN PERMANENT (https://github.com/cx-home/v/issues/134 slice
// V3, done-when 5). Code an embedder knows is permanent — cx's module def
// bodies — is born that way: vgc_malloc_permanent(n), or every allocation of a
// thread between vgc_perm_route(true) and vgc_perm_route(false), lands in
// spans of its own class set, permanent and marked at birth. The drain never
// traces it, no promotion carries it, no existing span is dirtied.
//
// 200 "defs" of 100 bodies each (64 B, 1.25 MB in all) are built, every body
// holding a fresh young leaf (allocated outside the route) that only the body
// keeps alive; then two collections. Per arm:
//   young  the bodies by struct literal, as any young object (today's way)
//   call   vgc_malloc_permanent + field stores
//   route  struct literals (the memdup path: the initialising store carries no
//          barrier) under vgc_perm_route(true)
//   mt     route, built by two threads while the main thread collects
// Then 12 collections with churn; before each, a tenth of the bodies get a new
// young leaf by a field store; after each every leaf is read back by its tag.
// Prints `grew_kb=<marked growth> traced_kb=<marked less permanent growth>`
// after the build's second collection and
// `done arm=<arm> bad=<lost leaves> missed=<verifier misses> born_kb=<kb>`.
module main

import os

struct Leaf {
mut:
	tag u64
	pad u64
}

struct Body {
mut:
	kids [5]voidptr
	leaf &Leaf = unsafe { nil }
	tag  u64
	k    u64
}

const ndefs = 200
const nbody = 100

__global g_defs = [][]&Body{}

@[noinline]
fn scrub_stack() {
	mut pad := [65536]u8{}
	unsafe { C.memset(&pad[0], 0, 65536) }
	if pad[32768] != 0 {
		println('')
	}
}

@[noinline]
fn churn(k int) int {
	mut s := 0
	for i in 0 .. 4000 {
		l := &Leaf{
			tag: u64(i + k)
		}
		s += int(l.tag & 1)
	}
	return s
}

@[noinline]
fn new_leaf(tag u64) &Leaf {
	return &Leaf{
		tag: tag
	}
}

@[noinline]
fn body_of(arm string, prev &Body, tag u64) &Body {
	lf := new_leaf(tag)
	match arm {
		'call' {
			mut b := unsafe { &Body(vgc_malloc_permanent(sizeof(Body))) }
			b.leaf = lf
			b.tag = tag
			b.kids[0] = voidptr(prev)
			return b
		}
		'route', 'mt' {
			vgc_perm_route(true)
			b := &Body{
				leaf: lf
				tag:  tag
				kids: [voidptr(prev), voidptr(0), voidptr(0), voidptr(0), voidptr(0)]!
			}
			vgc_perm_route(false)
			return b
		}
		else {
			return &Body{
				leaf: lf
				tag:  tag
				kids: [voidptr(prev), voidptr(0), voidptr(0), voidptr(0), voidptr(0)]!
			}
		}
	}
}

@[noinline]
fn build_def(arm string, d int) []&Body {
	mut bs := []&Body{cap: nbody}
	mut prev := &Body(unsafe { nil })
	for i in 0 .. nbody {
		b := body_of(arm, prev, u64(d * nbody + i))
		bs << b
		prev = b
	}
	return bs
}

fn build_range(arm string, from int, to int) [][]&Body {
	mut out := [][]&Body{}
	for d in from .. to {
		out << build_def(arm, d)
	}
	return out
}

@[noinline]
fn build(arm string) {
	if arm == 'mt' {
		t1 := spawn build_range(arm, 0, ndefs / 2)
		t2 := spawn build_range(arm, ndefs / 2, ndefs)
		for _ in 0 .. 20 {
			churn(7)
			gc_collect()
		}
		a := t1.wait()
		b := t2.wait()
		for x in a {
			g_defs << x
		}
		for x in b {
			g_defs << x
		}
		return
	}
	for d in 0 .. ndefs {
		g_defs << build_def(arm, d)
	}
}

fn check() int {
	mut bad := 0
	for bs in g_defs {
		for b in bs {
			if b.leaf == unsafe { nil } || b.leaf.tag != b.tag + b.k * 1_000_000 {
				bad++
			}
		}
	}
	return bad
}

@[noinline]
fn restore(c int) {
	for d, mut bs in g_defs {
		if d % 10 != c % 10 {
			continue
		}
		for mut b in bs {
			b.k++
			b.leaf = new_leaf(b.tag + b.k * 1_000_000)
		}
	}
}

fn main() {
	arm := if os.args.len > 1 { os.args[1] } else { 'young' }
	gc_collect()
	gc_collect()
	_, marked0, perm0 := vgc_last_full_probe()
	build(arm)
	scrub_stack()
	gc_collect()
	gc_collect()
	_, marked1, perm1 := vgc_last_full_probe()
	traced0 := if marked0 > perm0 { marked0 - perm0 } else { u64(0) }
	traced1 := if marked1 > perm1 { marked1 - perm1 } else { u64(0) }
	grew := if marked1 > marked0 { marked1 - marked0 } else { u64(0) }
	tgrew := if traced1 > traced0 { traced1 - traced0 } else { u64(0) }
	println('built arm=${arm} grew_kb=${grew / 1024} traced_kb=${tgrew / 1024} marked_kb=${marked0 / 1024}->${marked1 / 1024} perm_kb=${perm0 / 1024}->${perm1 / 1024}')
	if os.getenv('PERM_BORN_EPOCH') == '1' {
		// an epoch after the build: the promotion must leave the born spans
		// as they are (no young_bits cleared, no span dirtied for the stop after)
		vgc_set_permanent()
		gc_collect()
		gc_collect()
		println('epoch dirt_objs=${vgc_perm_rescan_dirt_last()} excluded=${vgc_perm_excluded_last()} ')
	}
	mut bad := check()
	for c in 0 .. 12 {
		restore(c)
		churn(c)
		scrub_stack()
		gc_collect()
		bad += check()
		held, dropped := vgc_perm_born_last()
		println('cyc=${c} holders=${vgc_perm_young_objs_last()} held=${held} dropped=${dropped} bad=${bad}')
	}
	println('done arm=${arm} bad=${bad} missed=${vgc_cm_verify_missed_count()} born_kb=${vgc_perm_born_bytes() / 1024} ')
}
