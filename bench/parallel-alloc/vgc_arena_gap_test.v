// https://github.com/cx-home/v/issues/121 S5b: under VGC_YOUNG=1 the mark's
// word loop passes a word that lies between the general arenas and the
// nursery's reserve by one compare (the doc at vgc_gap_lo in
// vlib/builtin/vgc_d_vgc.c.v). young/gap_words.v keeps a page of objects that
// hold such words; with the bounds alone (VGC_ARENA_GAP=0) each of them pays
// the arena search in every full cycle's mark.
module main

import os

fn build(name string) string {
	src := os.join_path(@DIR, name)
	exe := os.join_path(os.vtmp_dir(),
		'vgc_arena_gap_${os.getpid()}_${os.file_name(name).all_before('.')}')
	r :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -cc cc -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, r.output
	return exe
}

fn num(line string, key string) u64 {
	return line.all_after(key).all_before(' ').u64()
}

struct Read {
	gap      u64
	skipped  u64
	fulls    int
	mark_min u64 // the least mark= of the full cycles after the first two (the count is the process's: what other threads ran is added, never taken away)
}

// VGC_YOUNG_MINORS=1: every cycle is a full one; VGC_CM=0: its mark runs
// under the stop, so each mark= line is the page's whole mark and nothing else
fn read(exe string, env string) Read {
	r := os.execute('${env} VGC_YOUNG_MINORS=1 VGC_CM=0 VGC_GCTRACE=2 ${os.quoted_path(exe)}')
	assert r.exit_code == 0, r.output
	lines := r.output.split_into_lines()
	d := lines.filter(it.starts_with('done calls='))
	assert d.len == 1, r.output
	assert d[0].contains(' bad=0 '), r.output
	mut marks := []u64{}
	for l in lines.filter(it.contains('] instr clear=')) {
		marks << num(l, ' mark=')
	}
	assert marks.len >= 6, r.output
	marks.delete(0)
	marks.delete(0)
	marks.sort()
	return Read{
		gap:      num(d[0], 'gap_bytes=')
		skipped:  num(d[0], 'skipped=')
		fulls:    marks.len
		mark_min: marks[0]
	}
}

fn test_a_word_in_the_gap_costs_the_mark_one_compare() {
	$if !macos {
		// the mark= instruction counts are read on macOS alone (vgc_instr_now)
		return
	}
	exe := build('young/gap_words.v')
	defer {
		os.rm(exe) or {}
	}
	new := read(exe, 'VGC_YOUNG=1')
	assert new.gap > (u64(1) << 30), 'no gap under VGC_YOUNG=1: ${new}'
	// the red: the bounds alone, the same words
	old := read(exe, 'VGC_YOUNG=1 VGC_ARENA_GAP=0')
	// the regime off: one arena range, the words lie outside the bounds
	off := read(exe, 'VGC_YOUNG=0')
	println('gap_words 6000 x 200: bounds alone mark=${old.mark_min} skipped=${old.skipped} fulls=${old.fulls}; gap mark=${new.mark_min} skipped=${new.skipped} gap_bytes=${new.gap} fulls=${new.fulls}; regime off mark=${off.mark_min} fulls=${off.fulls}')
	assert old.gap == 0 && old.skipped == 0
	assert off.gap == 0 && off.skipped == 0
	// the mark's word loop passed words by the gap in every full cycle
	assert new.skipped >= u64(new.fulls) * 6000
	// the green: the mark with the gap is under 93 parts in 100 of the
	// bounds-alone mark (read on dev1, 12-24: 84 to 89; the regime-off arm is
	// printed for the reader)
	assert new.mark_min * 100 <= old.mark_min * 93, 'gap ${new.mark_min} against bounds alone ${old.mark_min}'
}
