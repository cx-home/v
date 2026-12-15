// vgc_safe_region_busy_stop_test.v — https://github.com/cx-home/v/issues/125 V1b: a thread that is busy
// and never allocates reaches no safepoint, so every stop of the world waits on a mach suspend of it
// (the store's cxpack_fold_worker inside digest_pack_into: stw 13.1 ms over 711 cycles of the
// 768,000 row, 18 us a cycle). Inside gc_safe_region_enter / gc_safe_region_exit the collector
// leaves it out of the stop (its roots are the entry-time prefix and register snapshot), so the
// stop costs what a world of one thread costs.
//
// safe_region_busy/busy_fold.v runs the busy thread and 200 collections; the test runs it at
// VGC_GCTRACE=2 twice — the fold outside a region (BUSY_SAFE=0: the shape of today's fold worker)
// and inside one (BUSY_SAFE=1) — and reads each collection's '] fixed' line (stop=, suspends=).
// Inside: stop <= 5 us a collection and at most one suspend in ten collections. Outside: the thread is suspended (the fixture
// has teeth; its stop is printed for the record).
//
// Run: ./v -gc e test bench/parallel-alloc/vgc_safe_region_busy_stop_test.v
module main

import os

fn build_fixture() string {
	src := os.join_path(@DIR, 'safe_region_busy', 'busy_fold.v')
	exe := os.join_path(os.vtmp_dir(), 'vgc_busy_fold_${os.getpid()}')
	r :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, r.output
	return exe
}

struct StopRead {
	cycles   int
	stop_us  u64
	suspends u64
}

fn run_arm(exe string, safe bool) StopRead {
	e := '${exe}.${safe}.err'
	defer {
		os.rm(e) or {}
	}
	r := os.execute("perl -e 'alarm 120; exec @ARGV' env VGC_GCTRACE=2 BUSY_SAFE=${if safe {
		1
	} else {
		0
	}} ${os.quoted_path(exe)} 2> ${os.quoted_path(e)}")
	assert r.exit_code == 0 && r.output.contains('done'), 'safe=${safe}: ${r.output}'
	err := os.read_file(e) or { '' }
	mut n := 0
	mut stop := u64(0)
	mut susp := u64(0)
	for line in err.split_into_lines() {
		if !line.starts_with('[gc ') || !line.contains('] fixed ') {
			continue
		}
		n++
		stop += line.all_after(' stop=').all_before('us').u64()
		susp += line.all_after(' suspends=').all_before(' ').u64()
	}
	return StopRead{n, stop, susp}
}

fn test_a_busy_thread_inside_a_safe_region_is_not_waited_on_by_the_stop() {
	exe := build_fixture()
	defer {
		os.rm(exe) or {}
	}
	out := run_arm(exe, false)
	// the inside arm's best of three: its stop is a few us, and a box loaded by the tests beside
	// it (VJOBS) adds that much again (7.9 us a collection on dev2 with six test jobs running)
	mut inn := run_arm(exe, true)
	for _ in 0 .. 2 {
		if inn.stop_us <= u64(5 * inn.cycles) {
			break
		}
		again := run_arm(exe, true)
		if again.stop_us < inn.stop_us {
			inn = again
		}
	}
	eprintln('busy fold outside a region: ${out.cycles} collections, stop ${out.stop_us} us (${f64(out.stop_us) / f64(out.cycles):.1f} a collection), suspends ${out.suspends}')
	eprintln('busy fold inside a region:  ${inn.cycles} collections, stop ${inn.stop_us} us (${f64(inn.stop_us) / f64(inn.cycles):.1f} a collection), suspends ${inn.suspends}')
	assert out.cycles >= 200 && inn.cycles >= 200, 'collections: ${out.cycles} / ${inn.cycles} (want >= 200 each)'
	assert out.suspends * 2 >= u64(out.cycles), 'the fixture has no teeth: the busy thread outside a region was suspended ${out.suspends} times in ${out.cycles} collections'
	// a stop that lands in the few hundred ns between one fold's exit and the next one's entry
	// still suspends the thread (2 to 8 of 200 on dev2); the bar is the stop's time
	assert inn.suspends * 10 <= u64(inn.cycles), '${inn.suspends} suspends of a thread inside a safe region in ${inn.cycles} collections'
	// the time is read on the product collector (a -d vgc_cm_verify build: VFLAGS reach the
	// fixture's build)
	$if !vgc_cm_verify ? {
		assert inn.stop_us <= u64(5 * inn.cycles), 'stop ${inn.stop_us} us over ${inn.cycles} collections (bar 5 us a collection)'
	}
}
