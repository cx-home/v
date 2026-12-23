// vgc_trim_1p_test.v — https://github.com/cx-home/v/issues/143 S2 (S11 of
// https://github.com/cx-home/cx-platform-store/issues/224): free one-page spans do not stay resident as the heap frees them.
//
// vgc_pool_trim ages a pooled span two full cycles and returns at most 128
// spans a cycle, and a one-page span trimmed alone returns nothing where the
// hardware page is two vgc pages (16 KB arm64). A heap that frees more
// one-page spans than it takes back keeps them resident meanwhile: the store's
// journal row read +1.84 MB of free vgc spans resident from 3 M to 12 M
// records (issuecomment-7887109113: pooled and committed +1.34 MB, 298 of 302
// spans one page; flagged cold and still resident +0.50 MB, 93 of 134 lone
// 8 KB halves).
//
// The shape: about 4,000 one-page spans of 208 B objects, the objects of the
// even vgc pages held by one array and those of the odd pages by another, so
// every 16 KB hardware page has one half in each. The even half is dropped and
// two collections run at the pacer's own trigger (large garbage drives it, not
// gc_collect(), whose sweep trims the whole pool): every hardware page of the
// range is now half free, half live, and the live half must read as written.
// Then the odd half is dropped and two more paced collections run. The
// hardware pages that held the objects must be out of core but for the
// reserve: 64 spans, which are 32 whole hardware pages (vgc_pair_first), and
// 64 KB for a span a stale word keeps. At most 512 + 64 KB resident (RED on
// 1a018eb4ff: all of them stay resident, 32,064 KB on pbm1).
// Then 500 spans are taken back, most of them cold. A cold span's first touch
// faults its whole hardware page in, so its other half must be the next span
// taken, not stay behind resident under a cold flag: at most 16 hardware pages
// half used, and no cold half with its bytes in core beside a half in use.
// VGC_TRIM_1P=0 is the head on the same binary: this test then demands the
// head's reading (more than 8 MB resident), so the switch is shown to be the
// lever.
//
// Run: ./v -gc e test bench/parallel-alloc/vgc_trim_1p_test.v
//      VGC_TRIM_1P=0 ./v -gc e test bench/parallel-alloc/vgc_trim_1p_test.v
module main

import os

#include <sys/mman.h>
#include <unistd.h>

fn C.mincore(addr voidptr, len usize, vec &char) int
fn C.getpagesize() int

const mask = usize(0x5a5a_5a5a_5a5a_5a5a)
const vpage = usize(8192) // vgc's page
const osz = 200
const nobj = 156000 // 39 objects of the 208 B class a page: 4,000 pages
const reserve_kb = 512
const slack_kb = 64

struct Bounds {
	lo usize
	hi usize
}

@[heap]
struct Halves {
mut:
	even [][]u8
	odd  [][]u8
}

@[noinline]
fn scrub_stack() u64 {
	mut buf := [8192]u64{}
	for i in 0 .. buf.len {
		buf[i] = u64(i) ^ 0x3c3c
	}
	return buf[8191]
}

// fill allocates nobj objects of one size class, files each by the parity of
// its vgc page and returns their address range masked, so no word on the stack
// still reads as a pointer into them once they are dropped.
@[noinline]
fn fill(mut h Halves) Bounds {
	mut lo := usize(max_u64)
	mut hi := usize(0)
	for i in 0 .. nobj {
		a := []u8{len: osz, init: u8(i % 251)}
		p := usize(a.data)
		if p < lo {
			lo = p
		}
		if p + osz > hi {
			hi = p + osz
		}
		if (p / vpage) & 1 == 0 {
			h.even << a
		} else {
			h.odd << a
		}
	}
	return Bounds{lo ^ mask, hi ^ mask}
}

// held_pages marks the hardware pages of the range whose every vgc page holds
// an object of h: the range has other tenants (the two arrays' own buffers and
// the pacing buffers among them), a hardware page shared with one of those
// leaves core with it, and the reading is of the one-page spans alone.
@[noinline]
fn held_pages(h &Halves, b Bounds) []u8 {
	pg := usize(C.getpagesize())
	lo := (b.lo ^ mask) & ~(pg - 1)
	hi := ((b.hi ^ mask) + pg - 1) & ~(pg - 1)
	unit := if pg < vpage { pg } else { vpage }
	mut u := []u8{len: int((hi - lo) / unit)}
	for half in [h.even, h.odd] {
		for a in half {
			u[(usize(a.data) - lo) / unit] = 1
			u[(usize(a.data) + osz - 1 - lo) / unit] = 1
		}
	}
	mut m := []u8{len: int((hi - lo) / pg), init: 1}
	for i, v in u {
		if v == 0 {
			m[usize(i) * unit / pg] = 0
		}
	}
	return m
}

// cold_halves counts the vgc pages of the range that are flagged cold beside a
// half in use while their hardware page is in core.
fn cold_halves(b Bounds) int {
	pg := usize(C.getpagesize())
	lo := (b.lo ^ mask) & ~(pg - 1)
	hi := ((b.hi ^ mask) + pg - 1) & ~(pg - 1)
	mut vec := []u8{len: int((hi - lo) / pg)}
	if C.mincore(voidptr(lo), hi - lo, &char(vec.data)) != 0 {
		return -1
	}
	mut n := 0
	for i, v in vec {
		if v & 1 == 0 {
			continue
		}
		for h in 0 .. int(pg / vpage) {
			if vgc_pair_cold_half(voidptr(lo + usize(i) * pg + usize(h) * vpage)) {
				n++
			}
		}
	}
	return n
}

// resident_kb: the bytes of the held hardware pages in core, and of all of them.
fn resident_kb(b Bounds, held []u8) (int, int) {
	pg := usize(C.getpagesize())
	lo := (b.lo ^ mask) & ~(pg - 1)
	hi := ((b.hi ^ mask) + pg - 1) & ~(pg - 1)
	n := int((hi - lo) / pg)
	mut vec := []u8{len: n}
	if C.mincore(voidptr(lo), hi - lo, &char(vec.data)) != 0 {
		return -1, 0
	}
	mut r := 0
	mut all := 0
	for i, v in vec {
		if held[i] == 0 {
			continue
		}
		all++
		if v & 1 != 0 {
			r++
		}
	}
	return r * int(pg / 1024), all * int(pg / 1024)
}

// pace runs n collections at the pacer's own trigger: 256 KB buffers, dropped
// at once (spans of 33 pages: no one-page span is taken for them).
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

@[noinline]
fn check_odd(h &Halves) int {
	mut bad := 0
	for a in h.odd {
		if a.len != osz {
			bad++
			continue
		}
		v := a[0]
		for j in 0 .. osz {
			if a[j] != v {
				bad++
				break
			}
		}
	}
	return bad
}

fn test_free_one_page_spans_leave_core_as_the_heap_frees_them() {
	$if windows {
		return
	}
	head := os.getenv('VGC_TRIM_1P') == '0'
	mut h := &Halves{}
	b := fill(mut h)
	n_even := h.even.len
	n_odd := h.odd.len
	assert n_even > nobj / 3 && n_odd > nobj / 3, 'the fill did not land on both page parities: ${n_even} even, ${n_odd} odd'
	// the reserve is the largest demand of the last 4 epochs: one collection
	// more puts the fill's own demand out of that window at the last reading
	pace(1)
	held := held_pages(h, b)
	before, range_kb := resident_kb(b, held)
	assert before >= 0
	// the even half goes: every hardware page keeps a live half
	h.even = [][]u8{}
	_ := scrub_stack()
	g1 := pace(2)
	mid, _ := resident_kb(b, held)
	bad := check_odd(h)
	assert bad == 0, '${bad} of ${n_odd} live objects changed beside their trimmed neighbours'
	// the odd half goes: the whole range is free
	h.odd = [][]u8{}
	_ := scrub_stack()
	g2 := pace(2)
	after, _ := resident_kb(b, held)
	runs, sent, hot := vgc_trim_1p_stats()
	println('vgc_trim_1p: ${range_kb} KB of hardware pages hold the ${n_even} + ${n_odd} objects, resident ${before} KB after the fill, ${mid} KB after the even half was dropped and 2 paced collections (${g1 >> 20} MB of garbage), ${after} KB after the odd half was dropped and 2 more (${g2 >> 20} MB); bound ${reserve_kb} + ${slack_kb} KB; the one-page trim sent ${sent} spans cold in ${runs} runs, ${hot} hot one-page spans pooled; head arm ${head}')
	if head {
		assert sent == 0, 'VGC_TRIM_1P=0 is the head, yet the one-page trim sent ${sent} spans cold'
		assert after > 8 * 1024, 'VGC_TRIM_1P=0 is the head, yet the free one-page spans left core: ${after} KB resident of ${range_kb}'
		return
	}
	// the hot one-page pool is the reserve: 64 spans, and one more where a
	// hardware page's other half came with it
	assert hot * 8 <= reserve_kb + 16, 'the hot one-page pool holds ${hot} spans 2 paced collections after the drop (reserve ${reserve_kb} KB + 16 KB)'
	assert after <= reserve_kb + slack_kb, 'free one-page spans stay resident: ${after} KB of their ${range_kb} KB in core 2 paced collections after they were dropped (bound ${reserve_kb} + ${slack_kb} KB)'
	if C.getpagesize() != 2 * int(vpage) {
		return
	}
	// two passes, the second with one hot span fewer or more in the pool: the
	// spans come four at a time (vgc_tpool_batch), so a pair is split at the
	// hot list's end only when the hot spans do not fill the batches evenly
	mut left := 0
	mut half := u64(0)
	for pass in 0 .. 2 {
		h.odd = [][]u8{cap: 500 * 39}
		_ := scrub_stack()
		pace(6)
		if pass == 1 {
			// one lone half: its other half holds the only span kept so far
			h.even << []u8{len: osz, init: u8(7)}
			pace(1)
		}
		for i in 0 .. 500 * 39 {
			h.odd << []u8{len: osz, init: u8(i % 251)}
			if i % 39 == 0 {
				n := cold_halves(b)
				if n > left {
					left = n
				}
			}
		}
		hf, _ := vgc_pair_probe()
		if hf > half {
			half = hf
		}
	}
	println('vgc_trim_1p: 500 spans taken back, twice: at most ${half} hardware pages half used, ${left} halves flagged cold beside one in use with their page in core')
	assert check_odd(h) == 0
	wrong, _ := vgc_pair_check()
	assert wrong == 0, '${wrong} pooled one-page spans are on the wrong list'
	assert half <= 16, '${half} hardware pages stay half used after 500 spans were taken back'
	assert left == 0, '${left} free halves are resident under a cold flag beside a half in use'
}
