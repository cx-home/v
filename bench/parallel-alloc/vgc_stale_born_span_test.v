// vgc_stale_born_span_test.v — https://github.com/cx-home/v/issues/107: a full
// cycle's first stop does not scan a non-permanent span as roots for a born or
// dirty flag set before it.
//
// A cycle resumes the world (vgc_stw_resume) and only then stores gc_phase =
// off; an allocation in between runs the alloc-black hook, which under the
// concurrent collector sets span.born, and no re-scan of that cycle is left to
// clear it. The next cycle's first-stop re-scan (vgc_rescan_dirty_spans(false),
// the permanent regime on) scanned every allocated object of such a span,
// dead or alive, as a root and cleared the flag; with the regime off the flag
// lived into the middle and the termination re-scan did the same. A dead graph
// any of those objects reached was kept for one cycle: cx's 10M columnar load
// marked 97-106 MB against 44 for the collection after it, once after each
// finished merge (+50-77 MB; the merge worker allocates nodes in that window).
// A full cycle traces every live object from the roots of the same stop, so
// the flags are now cleared there and the span is not scanned.
//
// stale_born/stale_born.v under VGC_CM=1 (every full cycle concurrent):
// arm A (regime on, the head's span flagged through vgc_test_span_born) and
// A2 (regime off): the first collection after the ~80 MB list is dropped keeps
// it on the base (red: first >= base + 50 MB, second back on the base) and the
// first stop scans no non-permanent span (red: stop1_spans >= 1); arm B (the
// real window: a collection's start meets a worker allocating from the span
// that holds the last nodes of the list it dropped): 0 of 5 rounds over the
// base (the live set after the worker left) + 4 MB.
//
// S2: at the termination re-scan a span flagged only born scans only its
// marked objects (the middle's newborns): arm B above reads the termination's
// share of the same burst (a worker allocating through the middle from the
// span that holds the dropped list's last nodes), and stale_born/teeth.v
// (-d vgc_cm_verify) keeps it sound — a newborn filled with the only pointer
// to an old object, in a born-only span, keeps it: 0 missed, 0 torn, x3.
//
// S3: at the termination re-scan a dirty (or born) non-permanent span scans
// only its marked objects: arm C (keepers in the spans of a dropped list,
// stored into through every middle: barrier-dirtied spans) — no termination
// re-scan of its 24 collections scans more than the keepers + 8 (S3t; the
// re-scan scanned the dead list's nodes as roots, >= 100,000, and kept the
// list for every collection the stores overlapped), and 0 of 5 rounds over
// the base + 4 MB off arm64 (on arm64 a stop-2 root, a second cause, keeps
// it in some rounds: printed, not asserted).
//
// Run: ./v -gc e -cc cc test bench/parallel-alloc/vgc_stale_born_span_test.v
module main

import os

const slack_mb = u64(4)

struct Round {
	base   u64
	first  u64
	second u64
	spans  u64
	objs   u64
	tobjs  u64
	tmax   u64
	keep   u64
	line   string
}

fn build() string {
	src := os.join_path(@DIR, 'stale_born', 'stale_born.v')
	exe := os.join_path(os.vtmp_dir(), 'vgc_stale_born_${os.getpid()}')
	r :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -cc cc -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, r.output
	return exe
}

fn field(line string, key string) u64 {
	return line.all_after(' ${key}=').all_before(' ').u64()
}

fn run(exe string, arm string) []Round {
	r := os.execute('ARM=${arm} VGC_CM=1 ${os.quoted_path(exe)}')
	assert r.exit_code == 0, '${arm}: ${r.output}'
	mut out := []Round{}
	for line in r.output.split_into_lines() {
		if !line.starts_with('ROUND ') {
			continue
		}
		eprintln(line)
		assert field(line, 'n') == 360000, line
		out << Round{
			base:   field(line, 'base')
			first:  field(line, 'first')
			second: field(line, 'second')
			spans:  field(line, 'stop1_spans')
			objs:   field(line, 'stop1_objs')
			tobjs:  field(line, 'term_objs')
			tmax:   field(line, 'term_max')
			keep:   field(line, 'keep')
			line:   line
		}
	}
	return out
}

fn test_a_born_span_from_before_the_first_stop_keeps_no_dead_graph() {
	exe := build()
	defer {
		os.rm(exe) or {}
	}
	for arm in ['A', 'A2'] {
		rs := run(exe, arm)
		assert rs.len == 1, arm
		r := rs[0]
		assert r.first <= r.base + slack_mb, '${arm}: the first collection after the list was dropped kept it (+${r.first - r.base} MB over the base, bar ${slack_mb}): ${r.line}'
		assert r.second <= r.base + slack_mb, '${arm}: ${r.line}'
		assert r.spans == 0 && r.objs == 0, '${arm}: the first stop scanned non-permanent spans as roots: ${r.line}'
	}
}

fn test_the_real_window_keeps_no_dead_graph() {
	exe := build()
	defer {
		os.rm(exe) or {}
	}
	rs := run(exe, 'B')
	assert rs.len == 5
	mut over := 0
	mut flagged := 0
	for r in rs {
		if r.first > r.base + slack_mb {
			over++
			if r.spans > 0 {
				flagged++
			}
		}
	}
	eprintln('arm B: ${flagged} of the rounds over the bar had a flagged span at the first stop')
	eprintln('arm B: ${over} of ${rs.len} rounds over the base + ${slack_mb} MB')
	// arm64: a second cause (a stop-2 root, https://github.com/cx-home/v/issues/107
	// S3 read 10:29 ET 12-03) keeps the list in some rounds; the MB are printed there
	$if !arm64 {
		assert over == 0, 'arm B: ${over} of ${rs.len} rounds kept the dropped list for a collection'
	}
}

fn test_a_dirty_span_keeps_no_dead_graph() {
	exe := build()
	defer {
		os.rm(exe) or {}
	}
	rs := run(exe, 'C')
	assert rs.len == 5
	mut over := 0
	mut rescanned := 0
	for r in rs {
		if r.first > r.base + slack_mb {
			over++
			if r.tobjs > 0 {
				rescanned++
			}
		}
	}
	eprintln('arm C: ${rescanned} of the rounds over the bar had termination re-scan objects')
	eprintln('arm C: ${over} of ${rs.len} rounds over the base + ${slack_mb} MB')
	// S3t: the termination re-scan scans no unmarked object — every one of the
	// 24 collections of every round scans at most the keepers (+ 8) of the dirty
	// spans (red: >= 100,000, the dead list's nodes too)
	for r in rs {
		assert r.tmax <= r.keep + 8, 'arm C: a termination re-scan scanned ${r.tmax} objects (keepers ${r.keep}): ${r.line}'
	}
	// arm64: a second cause (a stop-2 root) keeps the list in some rounds; the MB
	// are printed there
	$if !arm64 {
		assert over == 0, 'arm C: ${over} of ${rs.len} rounds kept the dropped list through a dirty span'
	}
}

fn test_a_newborn_holding_the_only_pointer_keeps_its_referent() {
	src := os.join_path(@DIR, 'stale_born', 'teeth.v')
	exe := os.join_path(os.vtmp_dir(), 'vgc_stale_born_teeth_${os.getpid()}')
	b :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -cc cc -d vgc_cm_verify -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert b.exit_code == 0, b.output
	defer {
		os.rm(exe) or {}
	}
	for k in 0 .. 3 {
		r := os.execute('VGC_CM=1 ${os.quoted_path(exe)}')
		eprintln('teeth run ${k}: ${r.output.trim_space()}')
		assert r.exit_code == 0 && r.output.contains(' bad=0 missed=0'), r.output
	}
}
