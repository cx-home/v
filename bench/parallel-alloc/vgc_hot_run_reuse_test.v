// vgc_hot_run_reuse_test.v — a hot pooled run serves the large requests that
// follow it; they do not carve fresh arena pages beside it while the carve's
// compensation returns the run to the OS (cx-home/cx-private#2052,
// reverse-complement: 18.6 k page faults where the Go entry takes 10.8 k).
//
// The shape: a program holds a sequence as 1 MiB chunks (each a large object
// of 129 pages), drops the sequence, and reads the next one — three
// sequences of 50, 75 and 127 chunks. The collector frees a dropped
// sequence's spans in one cycle and they merge into one hot run of thousands
// of pages. The next sequence's 129-page requests found that run kept whole
// (vgc_pool_keeps_whole: a large object's span past the split cap of twice
// the request while an arena tail serves), carved from the tail, and every
// carve's compensation (vgc_pool_compensate) decommitted as much of the hot
// run: fresh pages faulted in beside committed, idle pages given back, and
// what was left went at the 2-cycle trim, to be faulted in again by the third
// sequence. The pages the program touched: 253 MB for a 127 MB peak.
//
// The bar: the page faults of the three sequences stay under 1.25x the pages
// of the largest one plus what the run started with — a pooled hot run is
// written again without a fault. No size here recurs but the chunk's own, so
// nothing is kept for a larger request.
//
// Run: ./v -gc e -cc cc test bench/parallel-alloc/vgc_hot_run_reuse_test.v
module main

#include <sys/resource.h>
#include <unistd.h>

struct C.rusage {
	ru_minflt i64
	ru_maxrss i64
}

fn C.getrusage(who int, usage &C.rusage) int
fn C.getpagesize() int

fn minor_faults() i64 {
	mut ru := C.rusage{}
	C.getrusage(0, &ru)
	return ru.ru_minflt
}

const chunk = 1024 * 1024 + 64

@[noinline]
fn fill(n int) []u8 {
	mut b := []u8{len: n}
	for i := 0; i < n; i += 4096 {
		b[i] = u8(i >> 12)
	}
	return b
}

// holds a sequence of n chunks, then lets it go; answers a byte of each
@[noinline]
fn sequence(n int) int {
	mut held := [][]u8{cap: n}
	for _ in 0 .. n {
		held << fill(chunk)
	}
	mut sum := 0
	for b in held {
		sum += int(b[4096])
	}
	return sum
}

fn test_a_dropped_sequence_s_pages_are_written_again_without_a_fault() {
	f0 := minor_faults()
	a := sequence(50)
	f1 := minor_faults()
	b := sequence(75)
	f2 := minor_faults()
	c := sequence(127)
	f3 := minor_faults()
	hw := i64(C.getpagesize())
	peak := i64(127) * chunk / hw
	total := f3 - f0
	println('vgc_hot_run_reuse: faults ${f1 - f0} + ${f2 - f1} + ${f3 - f2} = ${total} for 50 + 75 + 127 chunks of ${chunk} B (hardware page ${hw} B; the largest sequence is ${peak} pages; ${a} ${b} ${c})')
	assert total <= peak + peak / 4, 'the pages of a dropped sequence were faulted in again: ${total} faults, ${peak} pages hold the largest sequence'
}
