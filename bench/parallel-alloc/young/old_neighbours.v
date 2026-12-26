// old_neighbours.v — https://github.com/cx-home/v/issues/155 slice 1: a minor cycle reads the old
// objects something was stored into, not the ones that lie beside a young object (`-gc e`; the doc
// at vgc_minor_cards in vlib/builtin/vgc_gc_d_vgc.c.v). N records of 112 bytes and N of 80 are
// allocated and every other one dropped; a full cycle (gc_collect) makes the kept ones old, with
// the dropped ones' slots free between them. Then STORES young records are stored into STORES kept
// ones, and young records nothing keeps are allocated into those slots, each linked to the one
// before (a store into it while young), until a minor cycle runs. An 80- or 112-byte old record
// ends in a 64-byte granule the next slot's record often begins in, so the young record's store
// marks a granule both lie in. Prints the minor's walk: old_objs= (the old objects it read whole;
// those of which it read only the words in such a last granule are tails= on the VGC_GCTRACE=2
// cards line) and bad= (0: every stored record and every kept one reads as written). PERM=1 makes the kept records permanent first and
// lets a second set of old ones take half the free slots: what the permanent re-scan reads is
// dirty_objs= on the VGC_GCTRACE=2 perm line. BIG=<len> adds an old list of <len> references that is
// pushed to: what the minor reads of it is in KB= on the cards line; MAP=1 with
// it a map of <len> entries that one is inserted into.
module main

import os

struct Tail {
mut:
	last &R112 = unsafe { nil }
}

@[heap]
struct R112 {
mut:
	next &R112 = unsafe { nil }
	v    u64
	pad  [11]u64
	end  Tail
}

@[heap]
struct R80 {
mut:
	next &R80 = unsafe { nil }
	v    u64
	pad  [7]u64
	last &R112 = unsafe { nil }
}

fn mk112(v u64) &R112 {
	return &R112{
		v: v
	}
}

fn mk80(v u64) &R80 {
	return &R80{
		v: v
	}
}

// set stores through the address of a struct inside the record: for a 112-byte record it lies in
// the record's last granule
@[noinline]
fn (mut t Tail) set(r &R112) {
	t.last = unsafe { r }
}

fn main() {
	n := os.getenv_opt('N') or { '20000' }.int()
	stores := os.getenv_opt('STORES') or { '10' }.int()
	perm := os.getenv_opt('PERM') or { '0' }.int() != 0
	mut k112 := []&R112{len: n / 2, init: unsafe { nil }}
	mut k80 := []&R80{len: n / 2, init: unsafe { nil }}
	for i in 0 .. n {
		a := mk112(u64(i))
		b := mk80(u64(i))
		if i % 2 == 0 {
			k112[i / 2] = a
			k80[i / 2] = b
		}
	}
	if perm {
		vgc_set_permanent()
	}
	gc_collect()
	mut o112 := []&R112{}
	if perm {
		for i in 0 .. n / 4 {
			o112 << mk112(u64(1_000_000 + i))
		}
		gc_collect() // old, beside the permanent ones
	}
	// BIG=<len>: an old list of that many references, pushed to once below
	big := os.getenv_opt('BIG') or { '0' }.int()
	mut list := []&R112{cap: big + 16}
	by_key := os.getenv_opt('MAP') or { '0' }.int() != 0 // and an old map of as many entries
	mut index := map[string]&R112{}
	if big > 0 {
		for i in 0 .. big {
			list << k112[i % k112.len]
		}
		if by_key {
			for i in 0 .. big {
				index['k${i}'] = k112[i % k112.len]
			}
		}
		gc_collect()
		list << mk112(8_000_000)
		list << mk112(8_000_001)
		if by_key {
			index['new'] = mk112(8_000_002)
		}
	}
	step := (n / 2) / stores
	for s in 0 .. stores {
		match s % 3 {
			0 { k112[s * step].next = mk112(7_000_000 + u64(s)) }
			1 { k112[s * step].end.set(mk112(7_000_000 + u64(s))) }
			else { k80[s * step].last = mk112(7_000_000 + u64(s)) }
		}
	}
	minors0 := vgc_minor_cycles_count()
	mut g := mk112(0)
	mut h := mk80(0)
	mut made := u64(0)
	for vgc_minor_cycles_count() == minors0 && made < 16_000_000 {
		mut a := mk112(made)
		a.next = g
		a.end.last = g
		g = a
		mut b := mk80(made)
		b.next = h
		h = b
		made++
		if made % 64 == 0 {
			g = mk112(0)
			h = mk80(0)
		}
	}
	minors := vgc_minor_cycles_count() - minors0
	_, spans, objs := vgc_minor_last_walk()
	mut bad := 0
	for s in 0 .. stores {
		r := match s % 3 {
			0 { k112[s * step].next }
			1 { k112[s * step].end.last }
			else { k80[s * step].last }
		}

		if r == unsafe { nil } || r.v != 7_000_000 + u64(s) {
			bad++
		}
	}
	for i in 0 .. n / 2 {
		if k112[i].v != u64(2 * i) || k80[i].v != u64(2 * i) {
			bad++
		}
	}
	if big > 0 && (list[big].v != 8_000_000 || list[big + 1].v != 8_000_001) {
		bad++
	}
	if big > 0 && by_key {
		r := index['new'] or { mk112(0) }
		if r.v != 8_000_002 || index.len != big + 1 {
			bad++
		}
	}
	for i, r in o112 {
		if r.v != u64(1_000_000 + i) {
			bad++
		}
	}
	println('done bad=${bad} minors=${minors} stores=${stores} card_spans=${spans} old_objs=${objs} made=${made} last=${
		g.v + h.v}')
}
