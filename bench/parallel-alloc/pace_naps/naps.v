// naps.v — four threads that allocate 200 KB, compute 100 us and sleep 300 us, over 8 MB of linked
// nodes. vgc_pace_naps_test.v builds it with -prod and reads its cycle lines.
module main

import time

const live_bytes = 8 * 1024 * 1024
const threads = 4
const steps = 2000

@[heap]
struct Node {
mut:
	next &Node = unsafe { nil }
	pad  [6]u64
}

fn sleeper(id int) u64 {
	mut acc := u64(id)
	for s in 0 .. steps {
		mut ring := [][]u8{len: 8}
		for i in 0 .. 200 {
			b := []u8{len: 1000, init: u8(i + s)}
			acc += b[5]
			ring[i & 7] = b
		}
		end := time.sys_mono_now() + u64(100_000)
		for time.sys_mono_now() < end {
			acc += acc >> 3
		}
		time.sleep(300 * time.microsecond)
	}
	return acc
}

fn main() {
	mut live := []&Node{cap: live_bytes / 64}
	for _ in 0 .. live_bytes / 64 {
		mut n := &Node{}
		if live.len > 0 {
			n.next = live[live.len / 2]
		}
		live << n
	}
	mut hs := []thread u64{}
	for i in 0 .. threads {
		hs << spawn sleeper(i)
	}
	mut acc := u64(0)
	for h in hs {
		acc += h.wait()
	}
	println('NAPS kept=${live.len} acc=${acc}')
}
