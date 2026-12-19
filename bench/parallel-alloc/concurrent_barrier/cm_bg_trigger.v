// cm_bg_trigger.v — https://github.com/cx-home/v/issues/141 S2: one allocating thread grows a
// linked list to LIVE_MB (default 100) of live nodes and times every allocation call. A linked
// list's mark is one chain, so the concurrent cycle's middle is long (no marker can share it).
// Prints the longest call, the longest concurrent middle (vgc_last_full_probe, sampled after
// every call over 200 us and every 4,096 calls) and the cycles the driver thread ran.
// WORK=n: n rounds of an xorshift between two allocations (a mutator that computes between
// its allocations; 0 = a bare allocation loop, whose births in a middle can reach the born
// bound and wait at vgc_cm_throttle as any mutator's).
// Run under VGC_CM=1 (every full cycle concurrent); VGC_CM_BG=0 is the inline form.
module main

import os
import time

struct Node {
	next &Node = unsafe { nil }
	val  u64
mut:
	pad [5]u64
}

fn main() {
	live_mb := (os.getenv_opt('LIVE_MB') or { '100' }).int()
	n := live_mb * 1024 * 1024 / 64
	work := (os.getenv_opt('WORK') or { '0' }).int()
	mut x := u64(88172645463325252)
	mut head := &Node(unsafe { nil })
	mut max_call := i64(0)
	mut max_mid := u64(0)
	mut slow := 0
	for i in 0 .. n {
		for _ in 0 .. work {
			x ^= x << 13
			x ^= x >> 7
			x ^= x << 17
		}
		t0 := time.sys_mono_now()
		mut nd := &Node{
			next: head
			val:  u64(i)
		}
		dt := i64(time.sys_mono_now() - t0)
		nd.pad[0] = x
		head = nd
		if dt > max_call {
			max_call = dt
		}
		if dt > 200_000 || i & 4095 == 0 {
			if dt > 200_000 {
				slow++
			}
			mid, _, _ := vgc_last_full_probe()
			if mid > max_mid {
				max_mid = mid
			}
		}
	}
	mut sum := u64(0)
	mut p := head
	for p != unsafe { nil } {
		sum += p.val
		p = p.next
	}
	mid, _, _ := vgc_last_full_probe()
	if mid > max_mid {
		max_mid = mid
	}
	println('cm_bg_trigger live_mb=${live_mb} nodes=${n} sum_ok=${sum == u64(n) * u64(n - 1) / 2} max_call_us=${max_call / 1000} max_middle_us=${max_mid / 1000} slow_calls=${slow} bg_cycles=${vgc_cm_bg_probe()} work=${work}')
}
