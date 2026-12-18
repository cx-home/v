// drain_word.v — https://github.com/cx-home/v/issues/134 slice V4
// (vgc_drain_word_test.v): what one pointer word costs in the mark's drain.
// N objects of 16 words (2 MB of them at the default N), every word a pointer
// to another object of the set, none of them permanent, so every collection's
// drain reads all of them: 262,144 pointer words, each resolved to its span
// by vgc_find_span inside vgc_shade.
// The global holds the FIRST object alone; word 0 of object i names object
// i + 1, so the rest of the set is reached only through the objects' own
// words — a word the drain did not follow is an object the sweep frees, and
// the churn of each cycle (objects of the set's size class, filled with small
// integers) lands in a freed slot. At the end the set is walked from the
// first object and every word is compared with the address it was given
// (kept masked in a table of integers the collector reads no pointer from):
// bad= counts the words that differ.
// ARENAS=k first allocates k blocks of 40 MB (each its own stretch of an
// arena, held to the end) and BIG=1 one object of 100 MB (an arena larger
// than 64 MB, its map longer than a plain arena's): the set, the churn and
// the lookup's self-check (vgc_find_span_selftest: the lookup's answer at
// every page of every arena and beside the arenas against a plain search of
// the arena table) then run over several arenas that share chunks of the
// address map.
// The numbers the test reads are the VGC_GCTRACE=2 lines: `pmark=` of the
// instr line over the words of `KB=` of the drain line.
// Built with -enable-globals.
module main

import os

const words = 16

struct Wn {
mut:
	p [words]voidptr
}

struct Holder {
mut:
	first &Wn = unsafe { nil }
	blobs [][]u8
}

__global hold = &Holder(unsafe { nil })

const mask = usize(0x5a5a_5a5a_5a5a_5a5a)

@[inline]
fn target(i int, k int, n int) int {
	return if k == 0 { (i + 1) % n } else { (i * 31 + k * 977 + 1) % n }
}

// the set; answers the first object and the masked address of every object
@[noinline]
fn build(n int) (&Wn, []usize) {
	mut xs := []&Wn{cap: n}
	for _ in 0 .. n {
		xs << &Wn{}
	}
	mut at := []usize{len: n}
	for i in 0 .. n {
		at[i] = usize(voidptr(xs[i])) ^ mask
		for k in 0 .. words {
			xs[i].p[k] = voidptr(xs[target(i, k, n)])
		}
	}
	first := xs[0]
	// the table of the objects goes: nothing but the first object's holder
	// and the objects' own words name them now
	unsafe {
		C.memset(xs.data, 0, usize(n) * sizeof(voidptr))
	}
	return first, at
}

@[noinline]
fn churn(m int) int {
	mut ring := unsafe { []&Wn{len: 64} }
	for j in 0 .. m {
		mut w := &Wn{}
		for k in 0 .. words {
			w.p[k] = voidptr(usize(0xdead00 + (j & 0xff)))
		}
		ring[j & 63] = w
	}
	return ring.len
}

fn main() {
	n := (os.getenv_opt('N') or { '${(2 << 20) / (words * 8)}' }).int()
	cyc := (os.getenv_opt('CYC') or { '24' }).int()
	m := (os.getenv_opt('CHURN') or { '4000' }).int()
	arenas := (os.getenv_opt('ARENAS') or { '0' }).int()
	big := (os.getenv_opt('BIG') or { '0' }).int()
	hold = &Holder{}
	for _ in 0 .. arenas {
		hold.blobs << []u8{len: 40 * 1024 * 1024, init: 1}
	}
	if big > 0 {
		hold.blobs << []u8{len: 100 * 1024 * 1024, init: 2}
	}
	first, at := build(n)
	hold.first = first
	mut kept := 0
	for _ in 0 .. cyc {
		kept += churn(m)
		gc_collect()
	}
	rc, probes, fast := vgc_find_span_selftest()
	mut bad := 0
	mut x := hold.first
	for i in 0 .. n {
		if usize(voidptr(x)) != at[i] ^ mask {
			bad++
			break
		}
		for k in 0 .. words {
			if usize(x.p[k]) != at[target(i, k, n)] ^ mask {
				bad++
			}
		}
		x = unsafe { &Wn(x.p[0]) }
	}
	println('DW n=${n} words=${words} bytes=${u64(n) * u64(words) * 8} cyc=${cyc} arenas=${arenas} big=${big} blobs=${hold.blobs.len} kept=${kept} selftest=${rc} probes=${probes} fast=${fast} bad=${bad} end')
}
