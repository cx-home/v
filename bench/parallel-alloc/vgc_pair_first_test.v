// vgc_pair_first_test.v — https://github.com/cx-home/v/issues/143 S1: a free
// one-page span whose hardware page is half in use is handed out before a
// whole free hardware page is broken.
//
// A hardware page of 16 KB (arm64 macOS) holds two vgc pages, and a decommit
// returns whole hardware pages only: a free 8 KB span beside one in use stays
// resident whatever the trim does. The pool handed 1-page spans out last in,
// first out, so live spans spread over the carved range and the store's
// journal row held 1.12 MB (3 M records) and 1.58 MB (12 M) in such halves.
//
// The shape: 4,000 one-page spans, one 8 KB object each. Of the first 2,000
// (by address) every other one is dropped and collections at the pacer's own
// trigger pool them: 1,000 lone halves. Then the last 2,000 are dropped and
// pooled the same way, after the halves: 1,000 whole free hardware
// pages. 1,000 new spans are allocated: they must land in the 1,000 halves.
// RED on 025647393a: the newest spans are handed out, the halves stay.
//
// VGC_PAIR_FIRST=0 is the head on the same binary: the test then demands the
// head's reading. The second test churns spans of one to five pages on four
// threads across paced and forced collections and checks every pooled 1-page
// span's list against its other half's state (vgc_pair_check).
//
// Run: ./v -gc e test bench/parallel-alloc/vgc_pair_first_test.v
module main

import os

fn C.getpagesize() int

const vpage = usize(8192) // vgc's page
const osz = 8000 // one object of the 8 KB class: one span, one vgc page
const nspan = 4000

@[heap]
struct Held {
mut:
	a [][]u8 // the 4,000, by address
	b [][]u8 // the 1,000 allocated after the drops
}

@[noinline]
fn scrub_stack() u64 {
	mut buf := [8192]u64{}
	for i in 0 .. buf.len {
		buf[i] = u64(i) ^ 0x3c3c
	}
	return buf[8191]
}

fn by_address(x &[]u8, y &[]u8) int {
	if usize(x.data) < usize(y.data) {
		return -1
	}
	return if usize(x.data) > usize(y.data) { 1 } else { 0 }
}

@[noinline]
fn fill(mut h Held) {
	h.a = [][]u8{cap: nspan}
	h.b = [][]u8{cap: nspan}
	for i in 0 .. nspan {
		h.a << []u8{len: osz, init: u8(i % 251)}
	}
	h.a.sort_with_compare(by_address)
}

@[noinline]
fn drop_halves(mut h Held) int {
	mut n := 0
	for i in 0 .. nspan / 2 {
		if (usize(h.a[i].data) / vpage) & 1 == 1 {
			h.a[i] = []u8{}
			n++
		}
	}
	return n
}

@[noinline]
fn drop_last(mut h Held) {
	for i in nspan / 2 .. nspan {
		h.a[i] = []u8{}
	}
}

@[noinline]
fn take(mut h Held, n int) {
	for i in 0 .. n {
		h.b << []u8{len: osz, init: u8(i % 249)}
	}
}

// pace runs n collections at the pacer's own trigger: 256 KB buffers, dropped
// at once (spans of 33 pages: no one-page span is taken for them). Not
// gc_collect(), whose sweep sends the whole pool cold.
@[noinline]
fn pace(n u64) u64 {
	c0 := gc_cycles()
	mut sum := u64(0)
	for i := 0; gc_cycles() < c0 + n; i++ {
		assert i < 200000, 'no collection after 50 GB of garbage'
		b := []u8{len: 256 * 1024}
		sum += u64(b.len)
	}
	return sum
}

// pace_until paces one collection at a time (four at most: the first may have
// marked before the drop) until the pool holds the spans just dropped.
@[noinline]
fn pace_until(half u64, whole u64) (u64, u64) {
	mut hf := u64(0)
	mut wh := u64(0)
	for _ in 0 .. 4 {
		pace(1)
		hf, wh = vgc_pair_probe()
		if hf >= half && wh >= whole {
			break
		}
	}
	return hf, wh
}

@[noinline]
fn changed(h &Held) int {
	mut bad := 0
	for x in h.a {
		if x.len > 0 && (x[0] != x[osz / 2] || x[0] != x[osz - 1]) {
			bad++
		}
	}
	for i, x in h.b {
		if x[0] != u8(i % 249) || x[osz - 1] != u8(i % 249) {
			bad++
		}
	}
	return bad
}

fn test_half_used_hardware_pages_fill_first() {
	if C.getpagesize() != 2 * int(vpage) {
		println('vgc_pair_first: the hardware page is not two vgc pages; nothing to read')
		return
	}
	mut h := &Held{}
	fill(mut h)
	// the pacing buffers' own spans are pooled before the drops: a carve for
	// one with the dropped spans pooled asks for a merge of the pool's runs,
	// and a merged pair is no 1-page span
	pace(3)
	n := drop_halves(mut h)
	assert n >= 990 && n <= 1010, 'the fill is not one span a page: ${n} odd pages in the first 2,000'
	_ := scrub_stack()
	half1, whole1 := pace_until(980, 0)
	drop_last(mut h)
	_ := scrub_stack()
	half2, whole2 := pace_until(980, whole1 + 980)
	take(mut h, n)
	half3, whole3 := vgc_pair_probe()
	println('vgc_pair_first: hardware pages half used / free whole: ${half1} / ${whole1} after ${n} lone halves were dropped, ${half2} / ${whole2} after 2,000 whole pairs, ${half3} / ${whole3} after ${n} new spans')
	assert half2 >= 980 && whole2 >= whole1 + 980, 'the drops did not reach the pool: ${half2} half used, ${whole2} free whole'
	assert changed(h) == 0, 'a live span changed'
	wrong, _ := vgc_pair_check()
	assert wrong == 0, '${wrong} pooled one-page spans are on the wrong list'
	if os.getenv('VGC_PAIR_FIRST') == '0' {
		assert half3 >= 900, 'VGC_PAIR_FIRST=0 is the head, yet only ${half3} hardware pages stay half used'
		return
	}
	assert half3 <= 16, '${half3} hardware pages stay half used after ${n} spans were taken with ${half2} lone halves free'
	assert whole3 >= 984, '${whole3} hardware pages are free whole after ${n} spans were taken with ${half2} lone halves free'
}

// churn keeps a window of buffers of one to five vgc pages, replaced in a
// scrambled order, each filled with its own byte and read back as it goes.
fn churn(seed u32, rounds int) int {
	sizes := [8000, 200, 2000, 16000, 24000, 40000]!
	mut win := [][]u8{len: 600}
	mut x := seed
	mut bad := 0
	for r in 0 .. rounds {
		x = x * 1664525 + 1013904223
		k := int((x >> 8) % 600)
		w := win[k]
		if w.len > 0 && (w[0] != w[w.len - 1] || w[0] != w[w.len / 2]) {
			bad++
		}
		win[k] = []u8{len: sizes[int((x >> 20) % 6)], init: u8(r % 251)}
	}
	return bad
}

fn test_every_pooled_span_is_on_its_own_list() {
	mut most := u64(0)
	for round in 0 .. 12 {
		mut ts := []thread int{}
		for t in 0 .. 4 {
			ts << spawn churn(u32(round * 4 + t + 1), 20000)
		}
		// read beside the running threads too
		for _ in 0 .. 5 {
			wrong, lone := vgc_pair_check()
			assert wrong == 0, 'round ${round}, threads running: ${wrong} pooled one-page spans on the wrong list (${lone} lone)'
			if lone > most {
				most = lone
			}
			pace(1)
		}
		bad := ts.wait()
		assert bad == [0, 0, 0, 0], 'live buffers changed: ${bad}'
		if round % 4 == 3 {
			gc_collect()
		}
		wrong, lone := vgc_pair_check()
		assert wrong == 0, 'round ${round}: ${wrong} pooled one-page spans on the wrong list (${lone} lone)'
	}
	println('vgc_pair_check: at most ${most} lone spans, none on the wrong list')
	if C.getpagesize() == 2 * int(vpage) && os.getenv('VGC_PAIR_FIRST') != '0' {
		assert most > 0, 'the churn never pooled a lone span: nothing was checked'
	}
}
