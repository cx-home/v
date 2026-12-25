// page_loop.v — a loop of short-lived answers over a large live page
// (https://github.com/cx-home/v/issues/121 S2, `-gc e`; the doc at
// vgc_young_cost_share in vlib/builtin/vgc_d_vgc.c.v). A page of ROWS rows
// (about 1.6 MB at 3,200) stays live; every call builds one answer of ROWS
// short strings (about 80 KB), reads it and drops it at the next call — the
// shape of cx's string value of a page read CALLS times. The collector's work
// a call follows the live page, not the garbage, so what the loop pays is the
// number of collections. SLEEP_US sleeps between two calls (a program whose
// own work dwarfs its minors). Prints calls=, bad=, peak_kb= (the largest heap
// size read after any call), minors= and alloc_mb=; the test counts the cycle
// and `run` lines of VGC_GCTRACE=2.
module main

import os
import time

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
	calls := os.getenv_opt('CALLS') or { '400' }.int()
	sleep_us := os.getenv_opt('SLEEP_US') or { '0' }.int()
	page := mk_page(rows)
	gc_collect()
	mut last := []string{}
	mut bad := 0
	mut peak := usize(0)
	mut total := u64(0)
	for c in 0 .. calls {
		last = answer(page)
		if last.len != rows || last[rows - 1] != 'o-${rows - 1}2026-09-13T09:00:00Z-${rows - 1}' {
			bad++
		}
		total += u64(last[c % rows].len)
		u := gc_heap_usage()
		if u.heap_size > peak {
			peak = u.heap_size
		}
		if sleep_us > 0 {
			time.sleep(sleep_us * time.microsecond)
		}
	}
	if page.rows.len != rows || page.rows[rows - 1].kids[3] != 'pad-${rows - 1}-${rows - 1}' {
		bad++
	}
	println('done calls=${calls} bad=${bad} total=${total} peak_kb=${peak / 1024} minors=${vgc_minor_cycles_count()} alloc_mb=${gc_total_allocated() / (1024 * 1024)}')
}
