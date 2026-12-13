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
//   D  as A, with a third thread in a gc_collect() loop: the two writers of
//      the epoch's state at once (a vgc_set_permanent on this thread, the
//      promotion's drop at a stop that can suspend it half-way). At the end
//      vgc_perm_cand_audit reads every span's row: inside the live epoch's
//      slab, and none once the epoch ended; a row outside it is exit 1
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

fn collector() {
	for stop_flag == 0 {
		gc_collect()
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
	mut tc := []thread{}
	if arm == 'D' {
		tc << spawn collector()
	}
	sw := time.new_stopwatch()
	mut n := u64(0)
	for sw.elapsed().seconds() < secs {
		vgc_set_permanent()
		if arm == 'B' || arm == 'C' {
			gc_collect()
		}
		n++
	}
	stop_flag = 1
	t.wait()
	tc.wait()
	if arm == 'D' {
		// the threads are gone: the rows every span names are the live epoch's,
		// and after the promotion cycle no span names one
		open := vgc_perm_cand_audit()
		vgc_set_permanent()
		gc_collect()
		gc_collect()
		closed := vgc_perm_cand_audit()
		if open != 0 || closed != 0 {
			println('arm D BAD rows outside the epoch: ${open} with it open, ${closed} after its end; epochs ${n}')
			exit(1)
		}
	}
	println('arm ${arm} ok epochs ${n} held ${hold.len}')
}
