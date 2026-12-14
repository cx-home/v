// perm_stack_refs.v — https://github.com/cx-home/v/issues/130: the steps of a
// stop that act on what the stacks name (the deferred promotion's check at a
// full cycle, a promotion's exclusion, the young regime's note) read the root
// scan's log of the stacks' arena words, not every stack word a second time.
// A recursion of LEVELS frames, each naming one remembered object X, stops at
// its bottom: once for a full cycle (the deferred check) and once for a
// promotion (the exclusion). A frame holding WIDE distinct object addresses
// overflows the log, and that stop walks the stacks as before. Then no frame
// names X and the deferred check promotes it.
// Prints one line:
//   words=<stack words under the recursion> read=<words the deferred check
//   read> logged=<the log's entries> kept=<remembered objects after it>
//   pread=<words the promotion's exclusion read> excluded=<objects it left
//   young> wread=<words read with the wide frame> wfall=<steps that walked
//   the stacks there> fall=<such steps in the two deep stops>
//   promoted=<remembered objects promoted once unnamed> bad=<X not intact>
//   missed=<verifier misses> refs_missed=<words the log did not give>
module main

import os

struct Rec {
mut:
	a &Rec = unsafe { nil }
	s string
	n int
}

struct Holder {
mut:
	xs []&Rec
}

struct Read {
mut:
	words    u64
	read     u64
	logged   u64
	kept     u64
	excluded u64
	fall     u64
}

const nx = 8
const wide = 20000

@[noinline]
fn load_held(n int) &Holder {
	mut xs := []&Rec{cap: n}
	for i in 0 .. n {
		xs << &Rec{
			s: 'boot-${i:08}'
			n: i
		}
	}
	return &Holder{
		xs: xs
	}
}

@[noinline]
fn scrub_stack() {
	mut pad := [65536]u8{}
	unsafe { C.memset(&pad[0], 0, 65536) }
	if pad[32768] != 0 {
		println('')
	}
}

@[noinline]
fn full() {
	scrub_stack()
	gc_collect()
}

// one frame: 32 words, one of them X's address
@[noinline]
fn deep(i int, levels int, x usize, top usize, promote bool, mut o Read) int {
	mut pad := [32]usize{}
	pad[i & 31] = x
	if i >= levels {
		bottom := unsafe { usize(voidptr(&pad[0])) }
		f0 := vgc_stack_refs_fallbacks()
		if promote {
			vgc_set_permanent()
		}
		gc_collect()
		o.read = vgc_stack_refs_read_last()
		o.logged = vgc_stack_refs_logged_last()
		o.kept = vgc_perm_deferred_len()
		o.excluded = vgc_perm_excluded_last()
		o.fall = vgc_stack_refs_fallbacks() - f0
		o.words = u64((top - bottom) / sizeof(usize))
		return int(pad[i & 31] & 1)
	}
	r := deep(i + 1, levels, x, top, promote, mut o)
	return r + int(pad[i & 31] & 1)
}

// a frame naming `wide` distinct objects: more than the log holds
@[noinline]
fn wide_frame(h &Holder, mut o Read) int {
	mut big := [wide]usize{}
	for i in 0 .. wide {
		big[i] = usize(voidptr(h.xs[i]))
	}
	f0 := vgc_stack_refs_fallbacks()
	gc_collect()
	o.read = vgc_stack_refs_read_last()
	o.kept = vgc_perm_deferred_len()
	o.fall = vgc_stack_refs_fallbacks() - f0
	return int(big[wide / 2] & 1)
}

fn main() {
	n := os.getenv_opt('N') or { '32768' }.int()
	levels := os.getenv_opt('LEVELS') or { '20000' }.int()
	mut topv := usize(0)
	top := unsafe { usize(voidptr(&topv)) }
	h := load_held(n)
	scrub_stack()
	vgc_set_permanent()
	gc_collect() // the first epoch: the boot set is promoted
	for _ in 0 .. 3 {
		full()
	}
	// X: named by this frame from here on
	mut xs := [nx]usize{}
	step := n / (nx + 1)
	for k in 0 .. nx {
		xs[k] = usize(voidptr(h.xs[(k + 1) * step]))
	}
	vgc_set_permanent()
	gc_collect() // the second promotion leaves X young and remembered
	mut t := 0
	mut d := Read{}
	t += deep(0, levels, xs[0], top, false, mut d) // a full cycle at depth
	mut p := Read{}
	t += deep(0, levels, xs[0], top, true, mut p) // a promotion at depth
	mut w := Read{}
	t += wide_frame(h, mut w)
	kept := vgc_perm_deferred_len()
	prom0 := vgc_perm_deferred_promoted()
	mut bad := 0
	for k in 0 .. nx {
		x := unsafe { &Rec(voidptr(xs[k])) }
		if x.n != (k + 1) * step || x.s != 'boot-${x.n:08}' {
			bad++
		}
	}
	// no frame names X now: the deferred check promotes it
	for k in 0 .. nx {
		xs[k] = 0
	}
	for _ in 0 .. 3 {
		full()
	}
	promoted := vgc_perm_deferred_promoted() - prom0
	for i, o in h.xs {
		if o.n != i {
			bad++
		}
	}
	topv = usize(t & 1)
	println('words=${d.words} read=${d.read} logged=${d.logged} kept=${d.kept} pread=${p.read} excluded=${p.excluded} wread=${w.read} wfall=${w.fall} fall=${
		d.fall + p.fall} kept_end=${kept} promoted=${promoted} bad=${bad} missed=${vgc_cm_verify_missed_count()} refs_missed=${vgc_stack_refs_missed()} left=${vgc_perm_deferred_len()} ')
}
