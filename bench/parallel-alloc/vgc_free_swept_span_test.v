// vgc_free_swept_span_test.v — vgc_free does not read a span after the decrement that empties it
// (https://github.com/cx-home/v/issues/97).
//
// Eight threads each make a 48 KB buffer, write it and free it. On the path where the free does
// not pool the span itself (VGC_LARGE_FREE_POOL=0; a span of 16 pages or more; a collection in
// flight) the freed span stays in use, empty, until a sweep recycles it. vgc_free cleared the
// buffer's alloc bit, took alloc_count to 0 and THEN read the span's class, nelems, elem_size and
// npages for its accounting. A thread stopped between the decrement and those reads came back
// after the collection: the sweep had recycled the empty span (vgc_put_free_span: nelems = 0,
// elem_size = 0, class_idx = 0) and the pool may have handed it to another thread. Seen as a
// large free the collector did not count — one in ~30,000 on cx-patches-0.18 4ad87207ac, dev2
// arm64: 10 of 10 runs of 160,000 frees lost 1-9 (-gc e), each lost free's span history
// 'free clears a set bit, alloc_count 1 -> 0; sweep: recycle; put_free_span; the freeing thread
// reads nelems 0'. The alloc bit was set at every free (0 found clear in 130 runs of 16,000):
// no live buffer lost its bit. The same late read gave vgc_acct_free a recycled span's
// elem_size.
//
// The spec: every explicit free of a large object is counted, on both paths — the span's fields
// are read before the clear, and an unclaimed span is not touched after the decrement.
//
// Run: ./v -gc vgc test bench/parallel-alloc/vgc_free_swept_span_test.v
module main

import os

const rounds = 10 // x 8 threads x 2,000 buffers = 160,000 frees a run
const runs = 5

fn build_fixture(gc string) string {
	src := os.join_path(@DIR, 'free_swept_span', 'make_free.v')
	exe := os.join_path(os.vtmp_dir(), 'vgc_free_swept_span_${gc}_${os.getpid()}')
	r :=
		os.execute('${os.quoted_path(@VEXE)} -gc ${gc} -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, r.output
	return exe
}

// lost_frees runs the fixture `runs` times and answers the frees not counted, summed.
fn lost_frees(exe string, pool string) int {
	mut lost := 0
	for run in 0 .. runs {
		r :=
			os.execute("perl -e 'alarm 120; exec @ARGV' env VGC_LARGE_FREE_POOL=${pool} ${os.quoted_path(exe)} ${rounds}")
		assert r.exit_code == 0, 'run ${run} (pool ${pool}): ${r.output}'
		assert r.output.contains(' bad=0 '), 'run ${run} (pool ${pool}): a fresh buffer was not zeros: ${r.output}'
		n := r.output.all_after(' lost=').all_before(' ').int()
		if n != 0 {
			eprintln('pool ${pool} run ${run}: ${r.output.trim_space()}')
		}
		lost += n
	}
	return lost
}

fn check(gc string) {
	exe := build_fixture(gc)
	defer {
		os.rm(exe) or {}
	}
	// the span waits for the sweep: a collection for every ~10 frees
	unpooled := lost_frees(exe, '0')
	assert unpooled == 0, '-gc ${gc}: ${unpooled} of ${runs * rounds * 16000} large frees not counted with the span left to the sweep'
	// the span is pooled at the free, under its in-flight claim
	pooled := lost_frees(exe, '1')
	assert pooled == 0, '-gc ${gc}: ${pooled} of ${runs * rounds * 16000} large frees not counted with the span pooled at the free'
}

fn test_every_large_free_is_counted_gc_e() {
	check('e')
}

fn test_every_large_free_is_counted_gc_vgc() {
	check('vgc')
}
