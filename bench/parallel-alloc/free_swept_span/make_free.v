// make_free.v — the fixture of vgc_free_swept_span_test.v (https://github.com/cx-home/v/issues/97):
// eight threads each make a 48 KB buffer, write it and free it, one buffer live per thread at any
// time, `rounds` times over; prints the large frees the collector counted against the frees made.
module main

import os

const buf_len = 48000
const per_thread = 2000

@[noinline]
fn make_free(n int, k int) int {
	mut bad := 0
	for i in 0 .. k {
		mut b := []u8{len: n}
		if b[0] != 0 || b[n - 1] != 0 {
			bad++
		}
		b[0] = u8(i)
		b[n - 1] = 0x5a
		unsafe { b.free() }
	}
	return bad
}

fn main() {
	rounds := if os.args.len > 1 { os.args[1].int() } else { 1 }
	gc_collect()
	n0, _ := vgc_large_free_probe()
	mut bad := 0
	for _ in 0 .. rounds {
		mut ts := []thread int{}
		for _ in 0 .. 8 {
			ts << spawn make_free(buf_len, per_thread)
		}
		for t in ts {
			bad += t.wait()
		}
	}
	n1, _ := vgc_large_free_probe()
	made := u64(rounds) * 8 * per_thread
	println('made=${made} counted=${n1 - n0} lost=${made - (n1 - n0)} bad=${bad} collections=${gc_cycles()}')
}
