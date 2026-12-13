// drop.v — fixture of vgc_free_epoch_drop_test.v (https://github.com/cx-home/v/issues/128).
//
// One thread makes and frees 64 B strings (string.free -> vgc_free, which
// clears the freed slot's bit in the span's epoch candidate row) while the
// main thread ends epochs:
//   A  vgc_set_permanent() in a loop: each call drops the epoch before it on
//      this thread, with no stop
//   B  vgc_set_permanent() + gc_collect(): each epoch is dropped at the
//      promotion cycle's stop, the freeing thread suspended wherever it is
//   C  control: as B, the other thread never frees
// usage: drop <arm> <seconds>. Prints one line and exits 0; a fault ends the
// process by signal.
module main

import os
import time

__global stop_flag = u32(0)

fn freer(do_free bool) {
	mut keep := []string{cap: 64}
	for stop_flag == 0 {
		s := 'x'.repeat(64)
		if do_free {
			unsafe { s.free() }
		} else {
			keep << s
			if keep.len >= 64 {
				keep.clear()
			}
		}
	}
}

fn main() {
	arm := os.args[1] or { 'A' }
	secs := (os.args[2] or { '1' }).f64()
	// a heap of some spans, so the epoch has rows
	mut hold := []string{}
	for i in 0 .. 20000 {
		hold << 'k${i}'.repeat(8)
	}
	t := spawn freer(arm != 'C')
	sw := time.new_stopwatch()
	mut n := u64(0)
	for sw.elapsed().seconds() < secs {
		vgc_set_permanent()
		if arm != 'A' {
			gc_collect()
		}
		n++
	}
	stop_flag = 1
	t.wait()
	println('arm ${arm} ok epochs ${n} held ${hold.len}')
}
