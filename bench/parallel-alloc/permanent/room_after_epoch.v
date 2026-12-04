// room_after_epoch.v — the room after a load's epoch (cx-home/cx-core-code#273 P9,
// `-gc e`). A program takes the start-up epoch, loads COLS columns of 8 MB into a heap
// holder, takes a second vgc_set_permanent epoch and runs its promotion (what cx's
// loader site does under CX_GC_EPOCH_LOAD=1), then allocates BURST_MB of short-lived
// garbage — the statement that follows the load. The pacer's goal after the load's
// collection sits about a quarter above the marked set (its GOGC term over large
// pointer-free objects; cx's q21 read marked 60 MB, goal 99 MB), so a burst bigger
// than that collects inside itself. With VGC_ROOM_AFTER_EPOCH_MB=n the trigger after the
// load's promotion is at least the marked set + n MB, once: a burst under n MB runs
// with no collection inside, and the trigger after the next collection is the
// pacer's own again.
//
// One line: result perm_kb= marked_kb= trig_epoch_kb= inside= trig_next_kb= fired= armed= cols=
module main

import os

struct Holder {
mut:
	cols [][]i64
}

// a columnar load: COLS pointer-free columns of 1M i64 each (8 MB), as cx's table
// buffers are — the pacer's GOGC term counts such large pointer-free objects at
// vgc_large_noscan_pct (25 %), so the goal after the load sits a quarter above it
@[noinline]
fn load(ncols int) &Holder {
	mut h := &Holder{}
	for c in 0 .. ncols {
		h.cols << []i64{len: 1024 * 1024, init: i64(index + c)}
	}
	return h
}

@[noinline]
fn burst(mb int) u64 {
	mut sum := u64(0)
	for i in 0 .. mb * 1024 {
		b := []u8{len: 1024, init: u8(i)}
		sum += b[i % 1024]
	}
	return sum
}

@[noinline]
fn scrub_stack() {
	mut pad := [65536]u8{}
	unsafe { C.memset(&pad[0], 0, 65536) }
	if pad[32768] != 0 {
		println('')
	}
}

fn main() {
	n := os.getenv_opt('COLS') or { '12' }.int()
	burst_mb := os.getenv_opt('BURST_MB') or { '32' }.int()
	// the start-up epoch, as cx takes it (under 1 MB)
	vgc_set_permanent()
	gc_collect()
	h := load(n)
	scrub_stack()
	// the load's epoch and its promotion cycle
	vgc_set_permanent()
	gc_collect()
	_, marked, perm := vgc_last_full_probe()
	trig_epoch, _, _ := vgc_room_probe()
	c0 := gc_cycles()
	s := burst(burst_mb)
	inside := gc_cycles() - c0
	// the next collection, then the trigger it sets
	gc_collect()
	trig_next, fired, armed := vgc_room_probe()
	println('result perm_kb=${perm / 1024} marked_kb=${marked / 1024} trig_epoch_kb=${trig_epoch / 1024} inside=${inside} trig_next_kb=${trig_next / 1024} fired=${fired} armed=${armed} cols=${h.cols.len} cycles=${gc_cycles()} sum=${s & 0xff}')
}
