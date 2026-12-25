// old_grow.v — a loop whose every minor leaves garbage in the old part
// (https://github.com/cx-home/v/issues/121 S2, `-gc e`; the doc at
// vgc_young_cost_share in vlib/builtin/vgc_d_vgc.c.v). A page of ROWS rows
// stays live (about 1.6 MB at 3,200); every call builds one answer of ROWS
// short strings (about 80 KB) and keeps the last HOLD of them (12: about 1 MB),
// so an answer is alive at the minor after its call, is kept as old there and
// dies HOLD calls later: the sticky marked set grows by what the ring turned
// over since the last cycle, and only a full cycle gives it back. A run whose
// widened share carried minor after minor to the full cycle's goal without a
// closing full would grow the heap with CALLS. Prints calls=, bad=, peak_kb=
// (the largest heap size read after any call), minors= and alloc_mb=; the test
// reads the peak at CALLS, 4 x CALLS and 16 x CALLS.
module main

import os

@[heap]
struct Row {
mut:
	id   string
	at   string
	kids []string
}

@[heap]
struct Page {
mut:
	rows []&Row
}

fn mk_page(n int) &Page {
	mut p := &Page{
		rows: []&Row{cap: n}
	}
	for k in 0 .. n {
		p.rows << &Row{
			id:   'o-${k}'
			at:   '2026-09-13T09:00:00Z-${k}'
			kids: ['id-${k}', 'at-${k}', 'row-${k}', 'pad-${k}-${k}']
		}
	}
	return p
}

fn answer(p &Page) []string {
	mut a := []string{cap: p.rows.len}
	for r in p.rows {
		a << '${r.id}${r.at}'
	}
	return a
}

fn main() {
	rows := os.getenv_opt('ROWS') or { '3200' }.int()
	calls := os.getenv_opt('CALLS') or { '200' }.int()
	hold := os.getenv_opt('HOLD') or { '12' }.int()
	page := mk_page(rows)
	gc_collect()
	mut ring := [][]string{len: hold}
	mut bad := 0
	mut peak := usize(0)
	mut total := u64(0)
	for c in 0 .. calls {
		ring[c % hold] = answer(page)
		last := ring[c % hold]
		if last.len != rows || last[rows - 1] != 'o-${rows - 1}2026-09-13T09:00:00Z-${rows - 1}' {
			bad++
		}
		// the oldest answer the ring still holds is whole
		old := ring[(c + 1) % hold]
		if old.len != 0 && (old.len != rows || old[0] != 'o-02026-09-13T09:00:00Z-0') {
			bad++
		}
		total += u64(last[c % rows].len)
		u := gc_heap_usage()
		if u.heap_size > peak {
			peak = u.heap_size
		}
	}
	if page.rows.len != rows || page.rows[rows - 1].kids[3] != 'pad-${rows - 1}-${rows - 1}' {
		bad++
	}
	println('done calls=${calls} bad=${bad} total=${total} peak_kb=${peak / 1024} minors=${vgc_minor_cycles_count()} alloc_mb=${gc_total_allocated() / (1024 * 1024)}')
}
