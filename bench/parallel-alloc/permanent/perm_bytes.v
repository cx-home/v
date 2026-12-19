// perm_bytes.v — vgc_perm_bytes (vgc_last_full_probe's third value) counts
// every permanent byte once, after any promotion
// (https://github.com/cx-home/v/issues/138). A promotion summed only the spans
// it walked: under a vgc_set_permanent epoch a span with no candidate row —
// every born-permanent span — was skipped, so the born bytes left the count
// at the first epoch promotion after them.
// Arms:
//   born_epoch  1 MB born under the route, 1 MB young kept; an epoch; the
//               count holds both
//   two_epochs  1 MB of 64 B objects kept; an epoch; 1 MB of 256 B objects
//               kept (other spans); an epoch; the count holds both
//   born_only   1 MB born under the route and no epoch after it (with
//               VGC_PERM_CYCLE set by the test: the promotion without an
//               epoch); the count holds them once
// Prints `row arm=<arm> born_kb=<kb> perm_kb=<a>-><b>-><c> marked_kb=<kb> defer_kb=<a to b>,<b to c>`
// (defer_kb is read on the born_only arm).
module main

import os

struct Small {
mut:
	next &Small = unsafe { nil }
	pad  [7]u64
}

struct Big {
mut:
	next &Big = unsafe { nil }
	pad  [31]u64
}

__global g_small = []&Small{}
__global g_big = []&Big{}

@[noinline]
fn scrub_stack() {
	mut pad := [65536]u8{}
	unsafe { C.memset(&pad[0], 0, 65536) }
	if pad[32768] != 0 {
		println('')
	}
}

@[noinline]
fn small_young(n int) {
	mut prev := &Small(unsafe { nil })
	for _ in 0 .. n {
		s := &Small{
			next: prev
		}
		g_small << s
		prev = s
	}
}

@[noinline]
fn small_born(n int) {
	mut prev := &Small(unsafe { nil })
	for _ in 0 .. n {
		vgc_perm_route(true)
		s := &Small{
			next: prev
		}
		vgc_perm_route(false)
		g_small << s
		prev = s
	}
}

@[noinline]
fn big_young(n int) {
	mut prev := &Big(unsafe { nil })
	for _ in 0 .. n {
		s := &Big{
			next: prev
		}
		g_big << s
		prev = s
	}
}

fn perm_kb() u64 {
	scrub_stack()
	gc_collect()
	gc_collect()
	_, _, perm := vgc_last_full_probe()
	return perm / 1024
}

fn marked_kb() u64 {
	_, marked, _ := vgc_last_full_probe()
	return marked / 1024
}

fn main() {
	arm := if os.args.len > 1 { os.args[1] } else { 'born_epoch' }
	g_small = []&Small{cap: 40000}
	g_big = []&Big{cap: 8000}
	p0 := perm_kb()
	d0 := vgc_perm_defer_promoted_kb()
	mut p1 := u64(0)
	mut p2 := u64(0)
	mut d1 := u64(0)
	match arm {
		'born_epoch' {
			small_born(16384)
			p1 = perm_kb()
			big_young(4096)
			vgc_set_permanent()
			p2 = perm_kb()
		}
		'two_epochs' {
			small_young(16384)
			vgc_set_permanent()
			p1 = perm_kb()
			big_young(4096)
			vgc_set_permanent()
			p2 = perm_kb()
		}
		else {
			small_born(16384)
			p1 = perm_kb()
			d1 = vgc_perm_defer_promoted_kb()
			big_young(4096)
			p2 = perm_kb()
		}
	}

	// defer_kb (born_only): what the deferred passes promoted before and after the middle probe —
	// an object the promotion left young while a word named it, promoted once none did
	d2 := vgc_perm_defer_promoted_kb()
	println('row arm=${arm} born_kb=${vgc_perm_born_bytes() / 1024} perm_kb=${p0}->${p1}->${p2} marked_kb=${marked_kb()} defer_kb=${d1 - d0},${d2 - d1} ')
}
