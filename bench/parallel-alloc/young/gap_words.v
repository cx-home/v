// gap_words.v — a live page whose objects hold words that name no arena but
// lie inside the arena bounds (https://github.com/cx-home/v/issues/121 S5b,
// `-gc e`; the doc at vgc_gap_lo in vlib/builtin/vgc_d_vgc.c.v). Under
// VGC_YOUNG=1 the bounds are the hull of the general arenas and the nursery's
// reserve; the page's ROWS objects each hold six integers from the gap between
// them (addresses of the main thread's stack, as a program's objects hold
// stack, malloc and system library addresses), and CALLS calls each drop an answer, so the full cycles
// mark the page again and again. Prints done calls= bad= gap_bytes= skipped=;
// the test reads the full cycles' mark= instructions from VGC_GCTRACE=2.
module main

import os

@[heap]
struct Row {
mut:
	id   string
	w0   usize
	next &Row = unsafe { nil }
	w1   usize
	w2   usize
	w3   usize
	w4   usize
	w5   usize
}

fn mk_page(n int, base usize) []&Row {
	mut rows := []&Row{cap: n}
	mut prev := &Row(unsafe { nil })
	for k in 0 .. n {
		b := base + usize(k) * 8
		r := &Row{
			id:   'o-${k}'
			w0:   b + 8
			next: prev
			w1:   b + 16
			w2:   b + 24
			w3:   b + 32
			w4:   b + 40
			w5:   b + 48
		}
		rows << r
		prev = r
	}
	return rows
}

fn answer(rows []&Row) []string {
	mut a := []string{cap: rows.len}
	for r in rows {
		a << '${r.id}-${r.w0 & 0xff}'
	}
	return a
}

fn main() {
	nrows := os.getenv_opt('ROWS') or { '6000' }.int()
	calls := os.getenv_opt('CALLS') or { '200' }.int()
	// a first allocation and cycle, so the arenas (and the nursery's first) exist
	mut warm := []string{}
	for k in 0 .. 2000 {
		warm << 'w-${k}'
	}
	gc_collect()
	gap := usize(vgc_arena_gap_bytes())
	// the words: addresses of this thread's stack (on macOS the stacks lie
	// above the general arenas and below the nursery's reserve), the same in
	// every arm
	local := 0
	base := (usize(voidptr(&local)) & ~usize(0xfff)) - usize(nrows + 2) * 8
	rows := mk_page(nrows, base)
	mut bad := 0
	mut last := []string{}
	for _ in 0 .. calls {
		last = answer(rows)
		if last.len != nrows || last[nrows - 1] != 'o-${nrows - 1}-${rows[nrows - 1].w0 & 0xff}' {
			bad++
		}
	}
	mut n := 0
	mut r := rows[nrows - 1]
	for r != unsafe { nil } {
		n++
		r = r.next
	}
	if n != nrows || warm.len != 2000 || warm[1999] != 'w-1999' {
		bad++
	}
	println('done calls=${calls} bad=${bad} gap_bytes=${gap} gap_base=${vgc_arena_gap_base()} skipped=${vgc_arena_gap_skipped()} ')
}
