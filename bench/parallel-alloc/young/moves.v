// moves.v — the program vgc_young_moves_test.v builds (https://github.com/cx-home/v/issues/155,
// `-gc e`). A minor cycle reads an old object from the lowest 64-byte granule a gate named to its
// end, so an operation that moves a pointer DOWN inside a buffer needs a gate at or below the slot
// it moves it to, in the same buffer.
//
// 64 lists of LEN references (or maps) are made old by a full cycle. Each then takes ONE young
// record, pushed at its end (a push gates the slot it writes; `a[i] = v` would gate the buffer's
// start and the minor would read it all), and OP moves that reference to a slot near the buffer's
// start; nothing else names the record. Garbage is allocated until a minor cycle has run.
// Prints bad= (records that do not read as written), before= (minor cycles between the store and
// the move: 0, or the record was no longer young) and minors=.
//
// OP=bare is the control: the same move by vmemmove and no gate. OP=neg and OP=negfield store
// through a raw pointer with a negative index, below the address the pointer holds.
module main

import arrays
import os

const holders = 64

@[heap]
struct Rec {
mut:
	key int
	v   u64
	pad [6]u64
}

struct Cell {
mut:
	tag int
	rec &Rec = unsafe { nil }
}

@[heap]
struct World {
mut:
	lists [][]&Rec
	cells [][]Cell
	maps  []map[int]&Rec
}

fn want(h int) u64 {
	return 0x5eed0000 + u64(h)
}

@[noinline]
fn mk(key int, v u64) &Rec {
	return &Rec{
		key: key
		v:   v
	}
}

fn by_key(a &&Rec, b &&Rec) int {
	return (*a).key - (*b).key
}

// the only name of the new record is the slot it is stored in
@[noinline]
fn store_young(mut w World, h int) {
	w.lists[h] << mk(-1, want(h))
}

// move brings the reference in slot `from` of list h down and answers the slot it is in now
@[noinline]
fn move(mut w World, h int, op string, from int) int {
	n := w.lists[h].len
	match op {
		'bare' {
			unsafe {
				d := &u8(w.lists[h].data)
				vmemmove(d + 8 * 8, d + from * 8, 8)
				vmemset(d + from * 8, 0, 8)
			}
			return 8
		}
		'insert' {
			// an insert moves the others up; its own value lands low
			w.lists[h].insert(8, mk(-1, want(h)))
			return 8
		}
		'insert_many' {
			w.lists[h].insert(8, [mk(-1, want(h)), mk(-2, 0)])
			return 8
		}
		'delete' {
			// one slot down, out of the granule the push gated (`from` begins one)
			w.lists[h].delete(1)
			return from - 1
		}
		'delete_many' {
			w.lists[h].delete_many(1, from - 9)
			return 9
		}
		'reverse' {
			w.lists[h].reverse_in_place()
			return n - 1 - from
		}
		'sort' {
			w.lists[h].sort(a.key < b.key)
			return 0
		}
		'sort_cmp' {
			w.lists[h].sort_with_compare(by_key)
			return 0
		}
		'rotate_left' {
			arrays.rotate_left(mut w.lists[h], from - 9)
			return 9
		}
		'rotate_right' {
			arrays.rotate_right(mut w.lists[h], n - from + 9)
			return 9
		}
		'copy' {
			unsafe {
				mut dst := w.lists[h][8..9]
				arrays.copy(mut dst, w.lists[h][from..from + 1])
				vmemset(&u8(w.lists[h].data) + from * 8, 0, 8)
			}
			return 8
		}
		else {
			panic('OP=${op}')
		}
	}
}

// the map's last entry takes the record; deleting the first ones compacts the entries
@[noinline]
fn map_store(mut w World, h int, last int) {
	w.maps[h][last] = mk(-1, want(h))
}

@[noinline]
fn map_compact(mut w World, h int, n int) {
	for k in 0 .. n {
		w.maps[h].delete(k)
	}
}

@[noinline]
fn next(mut i []int) int {
	i[0]--
	return i[0]
}

// p names the middle of the buffer, the store lands 100 slots below it
@[noinline]
fn neg_store(mut w World, h int, op string) {
	unsafe {
		mid := w.lists[h].len / 2
		p := &&Rec(&u8(w.lists[h].data) + mid * int(sizeof(voidptr)))
		q := &Cell(&u8(w.cells[h].data) + mid * int(sizeof(Cell)))
		mut i := [-99]
		match op {
			'neg' {
				p[-100] = mk(-1, want(h))
			}
			'negcall' {
				p[next(mut i)] = mk(-1, want(h))
			}
			'negcell' {
				q[-100] = Cell{
					tag: 1
					rec: mk(-1, want(h))
				}
			}
			'negfield' {
				q[-100].rec = mk(-1, want(h))
			}
			else {
				panic('OP=${op}')
			}
		}
	}
}

// overwrite the words the calls above left on the stack
@[noinline]
fn wipe(n int) u64 {
	mut b := [512]u64{}
	for i in 0 .. b.len {
		b[i] = u64(n + i)
	}
	return b[n & 511] + if n > 0 {
		wipe(n - 1)
	} else {
		u64(0)
	}
}

fn good(r &Rec, h int) bool {
	return r != unsafe { nil } && r.key == -1 && r.v == want(h) && r.pad[0] == 0 && r.pad[5] == 0
}

fn main() {
	op := os.getenv('OP')
	n := os.getenv_opt('LEN') or { '4096' }.int()
	neg := op.starts_with('neg')
	mut w := &World{}
	// the lists' filler lies in a block of its own: -d vgc_cm_verify reports every word that names
	// the span of the first missed record
	filler := []Rec{len: 1024, init: Rec{
		key: 1_000_000
	}}
	old := unsafe { &filler[0] }
	for h in 0 .. holders {
		// room for an insert; the references are filled in descending key order
		mut l := []&Rec{len: n, cap: n + 8, init: unsafe { nil }}
		for i in 0 .. n {
			l[i] = old
		}
		w.lists << l
		if neg {
			w.cells << []Cell{len: n}
		}
		if op == 'map' {
			mut m := map[int]&Rec{}
			for i in 0 .. n {
				m[i] = old
			}
			w.maps << m
		}
		_ = h
	}
	gc_collect()
	m0 := vgc_minor_cycles_count()
	from := n // the slot a push takes; LEN is a multiple of 8, so it begins a granule
	mut at := []int{len: holders}
	for h in 0 .. holders {
		data := w.lists[h].data
		if op == 'map' {
			map_store(mut w, h, n - 1)
			map_compact(mut w, h, n - 100)
		} else if neg {
			neg_store(mut w, h, op)
			at[h] = n / 2 - 100
		} else {
			if !op.starts_with('insert') {
				store_young(mut w, h)
			}
			at[h] = move(mut w, h, op, from)
		}
		if w.lists[h].data != data {
			println('list ${h} is in another buffer')
		}
	}
	sink0 := wipe(8)
	before := vgc_minor_cycles_count() - m0
	mut g := mk(0, 0)
	mut made := u64(0)
	for vgc_minor_cycles_count() - m0 == before && made < 64_000_000 {
		g = mk(int(made & 0xffff), made)
		g.pad[0] = 0x7777
		g.pad[5] = made
		made++
	}
	minors := vgc_minor_cycles_count() - m0 - before
	// a swept record's slot is handed out again
	for i in 0 .. 200_000 {
		g = mk(i, 0x7777)
		g.pad[0] = 0x7777
	}
	mut bad := 0
	for h in 0 .. holders {
		r := if op == 'map' {
			w.maps[h][n - 1] or { old }
		} else if op in ['negcell', 'negfield'] {
			w.cells[h][at[h]].rec
		} else {
			w.lists[h][at[h]]
		}
		if !good(r, h) {
			bad++
		}
	}
	println('done bad=${bad} op=${op} len=${n} before=${before} minors=${minors} sink=${sink0 & 1} last=${g.v & 1}')
}
