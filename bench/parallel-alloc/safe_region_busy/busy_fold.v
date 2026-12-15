// busy_fold.v — the fixture of vgc_safe_region_busy_stop_test (https://github.com/cx-home/v/issues/125 V1b).
// A worker thread that never allocates folds a 64 KB buffer into a digest in a tight loop, the
// shape of the store's cxpack_fold_worker inside digest_pack_into; the main thread runs 200
// collections 1 ms apart. With BUSY_SAFE=1 each fold runs inside gc_safe_region_enter / gc_safe_region_exit.
// Run under VGC_GCTRACE=2: each collection's '] fixed' line carries its stop and suspends.
module main

import os
import sync.stdatomic
import time

const fold_words = 8192

fn fold(src &u64, mut dst []u64, passes int) {
	mut h := u64(0xcbf29ce484222325)
	for _ in 0 .. passes {
		for i in 0 .. fold_words {
			h = (h ^ unsafe { src[i] }) * u64(0x100000001b3)
		}
		dst[int(h & 7)] ^= h
	}
}

fn worker(src []u64, mut dst []u64, safe bool, running &u64, stop &u64) {
	stdatomic.store_u64(running, 1)
	for stdatomic.load_u64(stop) == 0 {
		if safe {
			gc_safe_region_enter()
			fold(src.data, mut dst, 4)
			gc_safe_region_exit()
		} else {
			fold(src.data, mut dst, 4)
		}
	}
}

fn main() {
	safe := os.getenv('BUSY_SAFE') == '1'
	mut src := []u64{len: fold_words, init: u64(index) * 0x9e3779b97f4a7c15}
	mut dst := []u64{len: 8}
	running := u64(0)
	stop := u64(0)
	t := spawn worker(src, mut dst, safe, &running, &stop)
	for stdatomic.load_u64(&running) == 0 {}
	mut keep := [][]u8{}
	for i in 0 .. 200 {
		// a little garbage so each collection has something to do
		keep << []u8{len: 4096}
		if keep.len > 16 {
			keep.delete(0)
		}
		gc_collect()
		// the row's collections are about 1.3 ms apart (768,000 records, 700 collections);
		// back to back, a fold that ends inside one stop is still in its exit handshake's
		// sleep at the next and is suspended there
		t0 := time.sys_mono_now()
		for time.sys_mono_now() - t0 < 1_000_000 {}
		_ = i
	}
	stdatomic.store_u64(&stop, 1)
	t.wait()
	println('done ${dst[0] & 1}')
}
