// vgc_large_recur_hot_test.v — a freed span of a large size the program asks for again stays hot
// in the pool beside a cold neighbour (https://github.com/cx-home/v/issues/98,
// https://github.com/cx-home/cx-private/issues/2052 reverse-complement's page faults).
//
// reverse-complement's streaming port holds 1 MiB chunks and makes five ~1 MiB pointer-free
// transients a chunk, each dropped: every collection's sweep frees spans of the same three sizes
// (126, 128 and 129 pages) the next requests take. A freed span beside a cold (decommitted)
// pooled neighbour was returned to the OS by the sweep to join that neighbour
// (vgc_pool_go_cold_for, cx-home/v#58's cold-neighbour merge), so the next request of its size
// found a cold run, split it and faulted its pages in again — and the cold pop's compensation
// decommitted as much of the hot pool, which made more cold neighbours. On cx-patches-0.18
// 726b0fcd74 (dev2 arm64) the shape below faulted in ~1,000 MB of the 1,500 MB it allocates:
// the sweep's merge decommitted 388 MB of freshly freed spans, and 81,130 of the 102,067 cold
// pages popped were splits of merged cold runs.
//
// The spec: a freed span whose own size recurs (asked for more than once, exactly or through its
// granule block: vgc_large_recurs_between) does not go cold to join a cold neighbour — it is
// pooled hot, by its size, for the next request of that size. Bars, over three sequences of 50 /
// 75 / 125 chunks:
//   - the pages faulted in come to at most half of the 1,500 MB allocated (750 MB);
//   - the peak resident set grows by at most 182 MB (174 MB on the head, x1.05).
// VGC_POOL_COLD_MERGE_RECUR=1 is the head (the recurring size goes cold to join the neighbour).
//
// Run: ./v -gc vgc test bench/parallel-alloc/vgc_large_recur_hot_test.v
module main

import os

#include <sys/resource.h>
#include <unistd.h>

struct C.rusage {
	ru_minflt i64
	ru_maxrss i64
}

fn C.getrusage(who int, usage &C.rusage) int
fn C.getpagesize() int

const chunk = 1048576

// page faults so far and the peak resident bytes so far (ru_maxrss is bytes on macOS, KB elsewhere)
fn usage() (i64, u64) {
	mut ru := C.rusage{}
	C.getrusage(0, &ru)
	$if macos {
		return ru.ru_minflt, u64(ru.ru_maxrss)
	} $else {
		return ru.ru_minflt, u64(ru.ru_maxrss) * 1024
	}
}

@[noinline]
fn step(src []u8, n int) []u8 {
	mut b := []u8{len: n, init: 0}
	unsafe { C.memcpy(b.data, src.data, if n < src.len { n } else { src.len }) }
	return b
}

// seq holds `chunks` chunks of 1 MiB, then for each chunk, last first, makes five ~1 MiB
// pointer-free transients from it, drops each, and drops the chunk
@[noinline]
fn seq(chunks int) int {
	mut held := [][]u8{cap: chunks}
	for i in 0 .. chunks {
		mut b := []u8{len: chunk}
		b[0] = u8(i)
		held << b
	}
	mut sum := 0
	for i := chunks - 1; i >= 0; i-- {
		a := step(held[i], chunk - 17189)
		b := step(a, a.len)
		c := step(b, b.len)
		d := step(c, c.len - 40)
		e := step(d, d.len + 17000)
		sum += e[0]
		held[i] = []u8{}
	}
	return sum
}

fn test_recurring_large_sizes_stay_hot() {
	$if !vgc ? {
		eprintln('skip: not a vgc build')
		return
	}
	if os.getenv('VGC_POOL_COLD_MERGE_RECUR') == '1' {
		eprintln('skip: VGC_POOL_COLD_MERGE_RECUR=1 (the head)')
		return
	}
	f0, p0 := usage()
	mut s := 0
	for n in [50, 75, 125] {
		s += seq(n)
	}
	f1, p1 := usage()
	faulted := u64(f1 - f0) * u64(C.getpagesize()) / 1048576
	grown := (p1 - p0) / 1048576
	eprintln('250 chunks, 1,500 MB allocated: ${f1 - f0} page faults = ${faulted} MB faulted in, peak RSS ${p1 / 1048576} MB (+${grown} MB)')
	assert s == 11750
	assert faulted <= 750, '${faulted} MB of the 1,500 MB allocated faulted in again (bar 750 MB)'
	assert grown <= 182, 'peak RSS grew ${grown} MB (bar 182 MB)'
}
