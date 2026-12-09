// grow.v — a concurrent cycle is judged only against a stop-the-world pause
// taken over a comparable marked set (https://github.com/cx-home/v/issues/119).
// The live set grows from nothing to SLOTS batches of 4,096 records (256 KB
// each; 48 MB at the default 192), and each batch is followed by GARBAGE_KB
// of young garbage nothing holds, so the collector runs many full cycles
// over a growing marked set: the first stop-the-world fulls at about 1 MB,
// the concurrent ones once the last full's mark reaches VGC_CM_MIN_US. The
// back-off (cx-private#1910) once judged a 28 MB concurrent full's ~1.3 ms of
// stops against the 1 MB start-up full's ~2.5 ms pause, lost, and sent the
// next full, over the whole heap, stop-the-world (93 ms on ardec-dev3).
// Prints `done bad= live_mb= alloc_mb=`; the cycles are read from the trace
// (VGC_GCTRACE=2) by the test.
module main

import os

@[heap]
struct Rec {
mut:
	v   u64
	pad [7]u64
}

@[heap]
struct Ring {
mut:
	hold [][]&Rec
}

fn batch(v u64) []&Rec {
	mut b := []&Rec{len: 4096, init: unsafe { nil }}
	for i in 0 .. 4096 {
		b[i] = &Rec{
			v: v + u64(i)
		}
	}
	return b
}

fn main() {
	slots := os.getenv_opt('SLOTS') or { '192' }.int()
	garbage_kb := os.getenv_opt('GARBAGE_KB') or { '1024' }.int()
	mut ring := &Ring{
		hold: unsafe { [][]&Rec{len: slots} }
	}
	mut g := &Rec(unsafe { nil })
	recs := garbage_kb * 1024 / 64 // 64-byte records
	for k in 0 .. slots {
		ring.hold[k] = batch(u64(k))
		for i := 0; i < recs; i++ {
			g = &Rec{
				v: u64(i)
			}
		}
	}
	mut bad := 0
	for k in 0 .. slots {
		b := ring.hold[k]
		if b.len != 4096 || b[0].v != u64(k) || b[4095].v != u64(k) + 4095 {
			bad++
		}
	}
	println('done bad=${bad} last=${g.v} live_mb=${slots / 4} alloc_mb=${gc_total_allocated() / (1024 * 1024)}')
}
