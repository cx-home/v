// https://github.com/cx-home/v/issues/121 S5a: the permanent range keeps no
// table sized by its address span. Under VGC_YOUNG=1 the range runs from a
// general arena to the nursery's first arena, and the kernel places the
// nursery's 16 GB reservation far from the general arenas (494 GB on macOS
// arm64): the page bitmap the range kept (one bit a page of the span) was
// 7,534,800 bytes in cx's string-of-page loop, allocated and zeroed whole
// inside the first full cycle's stop — 7 MB of the peak and 400 us of that
// stop — and nothing read it. young/range_bitmap.v promotes a set that lies
// in both; what the range keeps is at most 1 KB a carved arena.
module main

import os

fn run(env string) string {
	src := os.join_path(@DIR, 'young', 'range_bitmap.v')
	exe := os.join_path(os.vtmp_dir(), 'vgc_range_bitmap_${os.getpid()}')
	r :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -cc cc -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, r.output
	defer {
		os.rm(exe) or {}
	}
	p := os.execute('${env} ${os.quoted_path(exe)}')
	assert p.exit_code == 0, p.output
	lines := p.output.split_into_lines().filter(it.starts_with('done bad='))
	assert lines.len == 1, p.output
	return lines[0]
}

fn num(line string, key string) u64 {
	return line.all_after(key).all_before(' ').u64()
}

fn test_the_permanent_range_keeps_no_table_sized_by_its_span_under_the_young_regime() {
	d := run('VGC_YOUNG=1')
	println('range_bitmap VGC_YOUNG=1: ${d}')
	assert d.contains('bad=0 '), d
	// the set lies in both: records in the nursery's range, the buffer in a general arena
	assert num(d, 'nursery=') > 0, d
	assert num(d, 'arenas=') >= 2, d
	assert num(d, 'bytes=') <= 1024 * num(d, 'arenas='), d
}

fn test_the_regime_off_keeps_the_same_bound() {
	d := run('VGC_YOUNG=0')
	println('range_bitmap VGC_YOUNG=0: ${d}')
	assert d.contains('bad=0 '), d
	assert num(d, 'bytes=') <= 1024 * num(d, 'arenas='), d
}
