// perm_born_once.v — a born-permanent object is read ONCE at the stop after
// its birth (https://github.com/cx-home/v/issues/134 slice V5). The stop
// reads a born object in full when its hold drops (vgc_pborn_stop). The
// object's own initialising stores took the barrier (its span is inside the
// permanent range from the first stop after the span's birth), so the span is
// dirty too, and before the slice the walk of the same stop read every
// permanent object of the span a second time.
//
// The pages of a born span carry the settled-page byte from the span's birth
// (slice V5 (b)): a word from one born object to another is dropped at the
// page test. Prints `pages born_settled=<0|1>` before the first collection.
//
// One def of bodies is born and a collection runs, so the range covers the
// born spans. Then 32,768 bodies of 64 B (2 MB) are born under the route, each
// written after its birth (a field store of the body before it and of a young
// leaf); one collection. Prints
// `once born_objs=<n> dropped=<holds dropped> dirt_objs=<objects the walk read as dirt>`,
// then gives a third of the bodies a new leaf, collects twice and reads every
// leaf back: `done bad=<lost leaves> missed=<verifier misses>`.
module main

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

const nbodies = 32768

__global g_bodies = []&Body{}

@[noinline]
fn scrub_stack() {
	mut pad := [65536]u8{}
	unsafe { C.memset(&pad[0], 0, 65536) }
	if pad[32768] != 0 {
		println('')
	}
}

@[noinline]
fn new_leaf(tag u64) &Leaf {
	return &Leaf{
		tag: tag
	}
}

@[noinline]
fn born_body(prev &Body, tag u64) &Body {
	lf := new_leaf(tag)
	vgc_perm_route(true)
	mut b := &Body{
		tag: tag
	}
	vgc_perm_route(false)
	// after the birth: the stores a decoder makes into what it just allocated
	b.kids[0] = voidptr(prev)
	b.leaf = lf
	return b
}

@[noinline]
fn build(from int, n int) {
	mut prev := &Body(unsafe { nil })
	for i in 0 .. n {
		b := born_body(prev, u64(from + i))
		g_bodies << b
		prev = b
	}
}

fn check() int {
	mut bad := 0
	for b in g_bodies {
		if b.leaf == unsafe { nil } || b.leaf.tag != b.tag + b.k * 1_000_000 {
			bad++
		}
	}
	return bad
}

@[noinline]
fn restore() {
	for i, mut b in g_bodies {
		if i % 3 != 0 {
			continue
		}
		b.k++
		b.leaf = new_leaf(b.tag + b.k * 1_000_000)
	}
}

fn main() {
	g_bodies = []&Body{cap: nbodies + 200}
	gc_collect()
	gc_collect()
	build(0, 100)
	// slice V5 (b): a born span's pages are settled pages from its birth
	println('pages born_settled=${int(vgc_perm_settled_page(voidptr(g_bodies[0])))} ')
	scrub_stack()
	gc_collect() // the range takes the born spans: later stores take the barrier
	build(100, nbodies)
	scrub_stack()
	gc_collect()
	held, dropped := vgc_perm_born_last()
	println('once born_objs=${nbodies} dropped=${dropped} held=${held} dirt_objs=${vgc_perm_rescan_dirt_last()} ')
	mut bad := check()
	restore()
	scrub_stack()
	gc_collect()
	bad += check()
	gc_collect()
	bad += check()
	println('done bad=${bad} missed=${vgc_cm_verify_missed_count()} born_kb=${vgc_perm_born_bytes() / 1024} ')
}
