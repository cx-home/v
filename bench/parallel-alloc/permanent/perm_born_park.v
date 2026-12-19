// perm_born_park.v — a born-permanent object whose builder is frozen inside
// the allocator across a concurrent cycle's first stop survives that cycle
// (https://github.com/cx-home/v/issues/134 slice V5b; the keeper's read,
// https://github.com/cx-home/v/issues/134#issuecomment-7855779994).
//
// The freeze: the allocation bit is set, vgc_alloc_black_hook read the phase
// off (no mark), the permanent bit is not set yet. The first stop's clear
// walk starts the span's mark bits from a perm_bits without the object. The
// builder goes on: permanent bit, the object named by a born parent only,
// the span filled (it leaves flight). No scan marks the object — a word of a
// permanent object that names a permanent object is dropped — so the cycle's
// sweep frees it while its parent names it.
//
// Build with -d vgc_pborn_park (the knob that holds the builder in that
// freeze until the first stop has passed). Run with VGC_CM=1.
//
// main: ballast (so the mark outlasts the builder's few steps), some born
// bodies and two collections (the born span's stamp is an earlier cycle's).
// The builder thread arms the park and bears X, then a born parent whose
// initialising store names X (no barrier), then fills the span; main collects
// when the builder is parked. Prints
// `park state=<2: a first stop passed while parked> done_phase=<1: the builder was done inside the mark> at_birth=<X's bits after its birth> at_fill=<after the fill> `
// `x alloc=<0|1> mark=<0|1> perm=<0|1> inflight=<0|1> ` (after the cycle)
// `done bad=<1: X's words changed> missed=<verifier misses> `.
module main

import time

struct Node {
mut:
	next &Node = unsafe { nil }
	a    u64
	b    u64
	c    u64
}

struct Body {
mut:
	kids [5]voidptr
	leaf voidptr
	tag  u64
	k    u64
}

const x_tag = u64(424242)
const nballast = 1_500_000

__global g_parent = &Body(unsafe { nil })
__global g_fill = []&Body{}
__global g_ballast = &Node(unsafe { nil })
__global g_ring = []&Body{}
__global g_done = u32(0)
__global g_done_phase = u32(0)
__global g_st_birth = u32(0)
__global g_st_fill = u32(0)

@[noinline]
fn scrub_stack() {
	mut pad := [65536]u8{}
	unsafe { C.memset(&pad[0], 0, 65536) }
	if pad[32768] != 0 {
		println('')
	}
}

@[noinline]
fn born_body(tag u64) &Body {
	vgc_perm_route(true)
	b := &Body{
		tag: tag
	}
	vgc_perm_route(false)
	return b
}

@[noinline]
fn born_parent(x voidptr) &Body {
	vgc_perm_route(true)
	// an initialising store: no barrier shades x
	p := &Body{
		leaf: x
		tag:  2
	}
	vgc_perm_route(false)
	return p
}

// X is named by a born parent only, by an initialising store of that parent
@[noinline]
fn birth_x() {
	vgc_pborn_park_arm()
	x := born_body(x_tag)
	g_parent = born_parent(voidptr(x))
}

@[inline]
fn x_ptr() voidptr {
	return g_parent.leaf
}

@[noinline]
fn fill(n int) {
	for i in 0 .. n {
		g_fill << born_body(u64(i))
	}
}

fn builder() {
	birth_x()
	g_st_birth = vgc_pborn_probe(x_ptr())
	scrub_stack()
	// the span fills and leaves flight (a span holds at most 1,088 objects)
	fill(1200)
	g_st_fill = vgc_pborn_probe(x_ptr())
	scrub_stack()
	g_done_phase = vgc_pborn_probe(unsafe { nil }) >> 8
	g_done = 1
}

@[noinline]
fn ballast() {
	mut head := &Node(unsafe { nil })
	for i in 0 .. nballast {
		head = &Node{
			next: head
			a:    u64(i)
		}
	}
	g_ballast = head
}

@[noinline]
fn churn(n int) {
	for i in 0 .. n {
		g_ring[i % g_ring.len] = &Body{
			tag: 7
			k:   u64(i)
		}
	}
}

@[noinline]
fn x_bad() int {
	x := unsafe { &Body(x_ptr()) }
	if x == unsafe { nil } || x.tag != x_tag || x.k != 0 || x.leaf != unsafe { nil }
		|| g_parent.tag != 2 {
		return 1
	}
	return 0
}

fn main() {
	g_fill = []&Body{cap: 1400}
	g_ring = []&Body{len: 4096, init: unsafe { nil }}
	ballast()
	gc_collect()
	g_fill << born_body(1)
	fill(8)
	scrub_stack()
	// the born span's stamp is an earlier cycle's from here
	gc_collect()
	gc_collect()
	t := spawn builder()
	mut waited := 0
	for vgc_pborn_park_read() == 0 && waited < 50_000 {
		time.sleep(100 * time.microsecond)
		waited++
	}
	gc_collect() // the builder is parked across this cycle's first stop
	t.wait()
	st := vgc_pborn_probe(x_ptr())
	println('park state=${vgc_pborn_park_read()} done_phase=${g_done_phase} at_birth=${g_st_birth:x} at_fill=${g_st_fill:x} ')
	println('x alloc=${st & 1} mark=${(st >> 1) & 1} perm=${(st >> 2) & 1} inflight=${(st >> 4) & 1} ')
	mut bad := x_bad()
	// a freed slot is handed out again: its words change
	churn(400_000)
	bad |= x_bad()
	scrub_stack()
	gc_collect()
	churn(400_000)
	bad |= x_bad()
	println('done bad=${bad} missed=${vgc_cm_verify_missed_count()} ballast=${g_ballast.a} ')
}
