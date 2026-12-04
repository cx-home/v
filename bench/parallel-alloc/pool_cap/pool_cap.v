// pool_cap.v — vgc_pool_cap_test's fixture (https://github.com/cx-home/cx-private/issues/2037
// P7 vgc-pool): THREADS threads keep a live set of LIVE_KB between them (a ring of small
// records a thread, each op replaces the ring's oldest record: an append that drops the
// oldest) and every BURST_EVERY ops allocate a burst of BURST_KB of short-lived garbage,
// sleeping PACE_US after each op (0: none).
// The main thread samples the collector's committed bytes (vgc_committed_probe: carved
// arena bytes less the trimmed pool) every 2 ms while the workers run and prints the
// largest, then the full split once every worker has finished its ops and still holds its ring
// (vgc_collector_split). One line:
//   result threads=<n> ops_per_s=<n> max_committed_kb=<n> committed_kb=<n> pool_kb=<n>
//     used_kb=<n> slack_kb=<n> cached_kb=<n> meta_kb=<n> marked_kb=<n> max_marked_kb=<n>
//     headroom_min_kb=<the pacer's least headroom over the run's second half (vgc_headroom_probe)>
//
//   THREADS=64 LIVE_KB=25600 OPS=60000 ./pool_cap        (the W2 64-writer shape)
//   THREADS=3 LIVE_KB=4608 OPS=3200 BURST_EVERY=1 BURST_KB=256 PACE_US=2000 ./pool_cap
//                                                        (the W1 1-writer shape: ~300 appends/s a
//                                                        thread, ~256 KB of garbage an append, so the
//                                                        cycles read cheap and the floor sets the headroom)
module main

import os
import time

@[heap]
struct Rec {
mut:
	key  u64
	data []u8
	next &Rec = unsafe { nil }
}

const rec_bytes = 256

fn env_int(name string, dflt int) int {
	s := os.getenv(name)
	return if s == '' { dflt } else { s.int() }
}

fn worker(id int, nrec int, ops int, burst_every int, burst_kb int, pace_us int, mut out []u64, fin chan bool, hold chan bool) {
	mut ring := []&Rec{len: nrec, init: &Rec{
		key:  u64(index)
		data: []u8{len: rec_bytes - 48}
	}}
	mut acc := u64(id)
	for i in 0 .. ops {
		k := i % nrec
		mut r := &Rec{
			key:  acc + u64(i)
			data: []u8{len: rec_bytes - 48 + (i & 63)}
		}
		r.data[0] = u8(i)
		ring[k] = r
		acc += r.key ^ u64(r.data.len)
		if burst_every > 0 && i % burst_every == burst_every - 1 {
			// a burst of short-lived garbage: small strings and arrays, dropped at once
			mut tmp := []string{cap: 64}
			mut bytes := 0
			for bytes < burst_kb * 1024 {
				s := 'burst-${id}-${i}-${bytes}-' + 'y'.repeat(16 + (bytes & 255))
				tmp << s
				bytes += s.len + 32
				if tmp.len == 64 {
					acc += u64(tmp[63].len)
					tmp = []string{cap: 64}
				}
			}
			acc += u64(tmp.len)
		}
		if pace_us > 0 {
			time.sleep(pace_us * time.microsecond)
		}
	}
	out[id] = acc
	fin <- true
	// hold the live set until the main thread has read the split
	_ := <-hold
	for r in ring {
		acc += r.key
	}
	out[id] = acc
}

fn main() {
	threads := env_int('THREADS', 64)
	live_kb := env_int('LIVE_KB', 25600)
	ops := env_int('OPS', 60000)
	burst_every := env_int('BURST_EVERY', 64)
	burst_kb := env_int('BURST_KB', 64)
	pace_us := env_int('PACE_US', 0)
	nrec := live_kb * 1024 / threads / (rec_bytes + 64)
	mut out := []u64{len: threads}
	mut hs := []thread{}
	fin := chan bool{cap: threads}
	hold := chan bool{cap: threads}
	t0 := time.now()
	for id in 0 .. threads {
		hs << spawn worker(id, nrec, ops, burst_every, burst_kb, pace_us, mut out, fin, hold)
	}
	mut max_committed := u64(0)
	mut max_marked := u64(0)
	mut hrs := []u64{cap: 4096}
	for fin.len < threads {
		c := vgc_committed_probe()
		if c > max_committed {
			max_committed = c
		}
		m := vgc_marked_probe()
		if m > max_marked {
			max_marked = m
		}
		hrs << vgc_headroom_probe()
		time.sleep(2 * time.millisecond)
	}
	wall := time.since(t0)
	// every worker holds its ring now: the split is the steady state's, live set in place
	committed, pool, used, slack, cached, meta := vgc_collector_split()
	marked := vgc_marked_probe()
	for _ in 0 .. threads {
		hold <- true
	}
	hs.wait()
	mut sum := u64(0)
	for x in out {
		sum += x
	}
	// the pacer's headroom: the least over the run's second half (the band may double it a cycle)
	mut hr_min := u64(0)
	for k in hrs.len / 2 .. hrs.len {
		if hr_min == 0 || hrs[k] < hr_min {
			hr_min = hrs[k]
		}
	}
	ops_per_s := f64(threads) * f64(ops) / wall.seconds()
	println('result threads=${threads} ops_per_s=${ops_per_s:.0f} max_committed_kb=${max_committed / 1024} committed_kb=${committed / 1024} pool_kb=${pool / 1024} used_kb=${used / 1024} slack_kb=${slack / 1024} cached_kb=${cached / 1024} meta_kb=${meta / 1024} marked_kb=${marked / 1024} max_marked_kb=${max_marked / 1024} headroom_min_kb=${hr_min / 1024} sum=${sum & 0xff}')
}
