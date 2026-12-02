// vtest vflags: -gc vgc -enable-globals
// vtest build: !windows
// cx-home/v#105 R1: a closure thunk hands its context to the body in a float
// lane (arm64 `ldr d17, ctx; ldr x16, fn; br x16`, x86-64 `movq xmm15, ctx;
// jmp fn`). From the thunk's first instruction until the body copies the lane
// to its frame, the context lives in that lane alone. Before the collector
// owned closure contexts the context was a pinned root and the lane did not
// matter; now a stop that lands in that window must read the lane as a root,
// or the context is freed under a running call.
//
// The window is a few instructions wide, so this test holds a block in the
// lane on purpose: a thread loads the only reference to a block into the lane
// (never through a general register), clears the cell it came from and spins;
// the main thread collects five times, refilling the heap with blocks of the
// same size; the thread then answers the lane and every byte must be intact.
// RED where the stop reads the general registers only (Linux, FreeBSD).
#include "@DIR/closure_collector_owned_lane_test.h"

fn C.v105_lane_hold(src &voidptr, go_ &int) voidptr
fn C.usleep(us u32) int

const lane_block = 4096
const lane_mark = u8(0x5a)

@[heap]
struct LaneCell {
mut:
	p   voidptr
	go_ int
}

// the block is made on a thread of its own, so no stale word of the main
// thread's stack names it
fn lane_fill(mut c LaneCell) {
	b := unsafe { malloc(lane_block) }
	unsafe { vmemset(b, int(lane_mark), lane_block) }
	c.p = b
}

fn lane_holder(mut c LaneCell) voidptr {
	return C.v105_lane_hold(&c.p, &c.go_)
}

@[noinline]
fn lane_refill() {
	mut keep := []voidptr{cap: 4000}
	for _ in 0 .. 4000 {
		b := unsafe { malloc(lane_block) }
		unsafe { vmemset(b, 0xee, lane_block) }
		keep << b
	}
}

fn test_a_block_held_only_in_the_closure_context_lane_survives_collections() {
	mut c := &LaneCell{}
	filler := spawn lane_fill(mut c)
	filler.wait()
	assert c.p != unsafe { nil }
	holder := spawn lane_holder(mut c)
	for c.p != unsafe { nil } {
		C.usleep(1000)
	}
	// the lane is now the only place the block's address lives
	for _ in 0 .. 5 {
		gc_collect()
		lane_refill()
	}
	gc_collect()
	c.go_ = 1
	p := &u8(holder.wait())
	assert p != unsafe { nil }
	mut bad := 0
	for i in 0 .. lane_block {
		if unsafe { p[i] } != lane_mark {
			bad++
		}
	}
	assert bad == 0, 'a block held only in the closure context lane was freed and reused: ${bad} of ${lane_block} bytes changed'
}
