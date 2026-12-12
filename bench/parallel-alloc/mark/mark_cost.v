// mark_cost.v — https://github.com/cx-home/v/issues/125 (the mark's cost a
// byte, the store row's shape): N (default 22,000) pointer-holding objects of
// 21 words (20 pointer words + a number: 168 B, the 176 B class, ~3.9 MB), each
// word naming another object, all held by one array; ROUNDS (default 30)
// collections. Run with VGC_GCTRACE=2 the trace's `instr` line gives each
// cycle's mark instructions (every thread); this program prints the marked
// bytes and the objects' check.
// Prints one line: nodes=<N> marked=<bytes marked at the last full> bad=<objects not intact>
module main

import os

$if macos {
	#include <libproc.h>
}

fn C.proc_pid_rusage(pid int, flavor int, buffer voidptr) int
fn C.getpid() int

const nptr = 20

// the process's instructions (macOS rusage_info_v4.ri_instructions; 0 elsewhere)
fn instr_now() u64 {
	$if macos {
		mut buf := [64]u64{}
		C.proc_pid_rusage(C.getpid(), 4, voidptr(&buf[0]))
		return buf[31]
	} $else {
		return 0
	}
}

struct Node {
mut:
	p [nptr]voidptr
	n int
}

fn main() {
	n := os.getenv_opt('N') or { '22000' }.int()
	rounds := os.getenv_opt('ROUNDS') or { '30' }.int()
	mut xs := []&Node{cap: n}
	for i in 0 .. n {
		xs << &Node{
			n: i
		}
	}
	// each word names another object (a fixed walk: the same graph every run)
	mut seed := u64(0x9e3779b97f4a7c15)
	for i in 0 .. n {
		for k in 0 .. nptr {
			seed = seed * 6364136223846793005 + 1442695040888963407
			xs[i].p[k] = voidptr(xs[int((seed >> 33) % u64(n))])
		}
	}
	// the instructions of each collection, read around the call with no
	// trace on (VGC_GCTRACE=2's instr line also meters every object)
	mut per := []u64{}
	for _ in 0 .. rounds {
		i0 := instr_now()
		gc_collect()
		per << instr_now() - i0
	}
	mut last := per[per.len / 3..].clone()
	last.sort()
	gc_instr := last[last.len / 2]
	_, marked, _ := vgc_last_full_probe()
	mut bad := 0
	for i, o in xs {
		if o.n != i {
			bad++
		}
		for k in 0 .. nptr {
			if o.p[k] == unsafe { nil } || unsafe { &Node(o.p[k]) }.n < 0 {
				bad++
			}
		}
	}
	println('nodes=${n} gc_instr=${gc_instr} marked=${marked} bad=${bad} missed=${vgc_cm_verify_missed_count()}')
}
