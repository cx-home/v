// vgc_perm_test.v — the permanent generation (cx-home/v#15 lever 2, `-gc e`):
// the live set of the first cycle after the embedder's vgc_set_permanent is
// pre-marked at every later cycle and never traced (there is no automatic
// promotion: permanent/perm_transient.v); a pointer stored into it afterwards is found
// through the span's dirty bit (vgc_wb_store, called before and after every
// pointer store) and the stop's re-scan. permanent/perm_gen.v stores the only
// reference to a fresh record into permanent objects by every path (a field, a
// nested value's field, an array buffer, a fixed array, a regrowing push, a
// map, a store through a pointer, a statement whose right-hand side collects)
// and reads every record back after cycles. The teeth: built with
// -d vgc_cm_nobarrier (the re-scan skipped) the same program reclaims live
// records. The verifier build (-d vgc_cm_verify) re-marks every cycle from
// zero and must count no miss; the teeth built with the verifier must name a
// heap parent for its misses (https://github.com/cx-home/v/issues/132).
//
// Eight process runs (T=4 under every VGC_CM, the verifier under VGC_CM=1, the
// teeth, the teeth under the verifier twice, VGC_PERM=0): the FreeBSD CI VM (4 vCPU) runs the suite's walks-forced
// pass one test at a time, and ten runs of the fixture at a cycle per eighth
// step ran that pass past the job's hour.
//
// Run: ./v -gc e -cc cc test bench/parallel-alloc/vgc_perm_test.v
module main

import os

fn build(extra string) string {
	return build_src('perm_gen.v', extra)
}

fn build_src(name string, extra string) string {
	src := os.join_path(@DIR, 'permanent', name)
	exe := os.join_path(os.vtmp_dir(),
		'vgc_perm_${os.getpid()}_${name.all_before('.')}${extra.replace(' ', '_').replace('-', '')}')
	r :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -cc cc ${extra} -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, r.output
	return exe
}

fn test_every_store_path_into_a_permanent_object_keeps_the_record() {
	exe := build('')
	defer {
		os.rm(exe) or {}
	}
	for cm in ['', 'VGC_CM=1 ', 'VGC_CM=0 '] {
		r := os.execute('${cm}VGC_GCTRACE=2 T=4 STEPS=10000 ${os.quoted_path(exe)}')
		assert r.exit_code == 0, '${cm}T=4: ${r.output}'
		assert r.output.contains(' bad=0'), '${cm}T=4: ${r.output}'
		// the generation is on: the first cycle promoted, and the later
		// cycles re-scanned only the dirtied permanent spans
		assert r.output.contains('promoted=1'), '${cm}T=4: no promotion in ${r.output}'
		assert r.output.contains('] perm spans='), '${cm}T=4: ${r.output}'
	}
}

fn test_the_verifier_counts_no_miss() {
	exe := build('-d vgc_cm_verify')
	defer {
		os.rm(exe) or {}
	}
	// one run, every cycle concurrent (VGC_CM=1): the hardest regime for the
	// re-scan — the stop-the-world shape is the default run above
	r := os.execute('VGC_CM=1 VGC_GCTRACE=2 T=4 STEPS=20000 ${os.quoted_path(exe)}')
	assert r.exit_code == 0, r.output
	assert r.output.contains(' bad=0'), r.output
	lines := r.output.split_into_lines().filter(it.contains('] perm spans='))
	assert lines.len > 0, r.output
	last := lines.last()
	assert last.contains(' missed=0 '), last
}

fn test_without_the_rescan_the_records_are_reclaimed() {
	exe := build('-d vgc_cm_nobarrier')
	defer {
		os.rm(exe) or {}
	}
	r := os.execute('T=4 STEPS=20000 ${os.quoted_path(exe)}')
	assert r.exit_code != 0 || !r.output.contains(' bad=0'), 'no teeth: ${r.output}'
}

// https://github.com/cx-home/v/issues/132: the verifier names what its re-mark
// followed. The teeth build under -d vgc_cm_verify misses the records stored
// into permanent objects (the re-scan skipped), and the pass that follows each
// 0x1910 finds the edge: a word of a heap object the cycle marked — the
// pre-marked permanent parent — a 0x1940 note of kind 8 (its low byte), and
// the root / heap edge totals 0x194a / 0x194b, the heap total not 0. Under
// VGC_VERIFY_FATAL=1 the run still aborts at the miss, after its edges.
fn tag_vals(out string, tag string) []u64 {
	mut vals := []u64{}
	key := 'tag=0x${tag} v=0x'
	for l in out.split_into_lines() {
		if l.contains(key) {
			vals << l.all_after(key).all_before(']').parse_uint(16, 64) or { 0 }
		}
	}
	return vals
}

fn test_the_verifier_names_the_heap_parent_of_a_miss() {
	exe := build('-d vgc_cm_nobarrier -d vgc_cm_verify')
	defer {
		os.rm(exe) or {}
	}
	r := os.execute('VGC_VERIFY_FATAL=0 VGC_CM=1 T=4 STEPS=20000 ${os.quoted_path(exe)}')
	misses := tag_vals(r.output, '0000000000001910')
	assert misses.len > 0, 'no miss, no teeth: ${r.output#[-2000..]}'
	kinds := tag_vals(r.output, '0000000000001940').map(it & 0xff)
	assert 8 in kinds, 'no heap-parent edge (kinds ${kinds}): ${r.output#[-2000..]}'
	root_tot := tag_vals(r.output, '000000000000194a')
	heap_tot := tag_vals(r.output, '000000000000194b')
	assert root_tot.len == misses.len && heap_tot.len == misses.len, 'misses ${misses.len}, totals ${root_tot.len} / ${heap_tot.len}'
	assert heap_tot.any(it > 0), 'heap edge totals ${heap_tot}'
	// https://github.com/cx-home/v/issues/133: the pass leaves nothing in its own
	// words — vgc_bl_side held the freed side table's address, a scanned data word
	left := tag_vals(r.output, '000000000000194e')
	assert left.len == misses.len, 'misses ${misses.len}, 0x194e lines ${left.len}'
	assert left.all(it == 0), 'the blame pass left a word set: ${left.filter(it != 0)}'
	println('blame: misses=${misses.len} kinds=${kinds.len} heap edges=${heap_tot}')
	f := os.execute('VGC_VERIFY_FATAL=1 VGC_CM=1 T=4 STEPS=20000 ${os.quoted_path(exe)}')
	assert f.exit_code != 0, 'a miss under VGC_VERIFY_FATAL=1 did not abort: ${f.output#[-2000..]}'
	assert tag_vals(f.output, '0000000000001910').len == 1, f.output#[-2000..]
	assert tag_vals(f.output, '000000000000194b').len == 1, f.output#[-2000..]
}

fn test_vgc_perm_0_turns_the_generation_off() {
	exe := build('')
	defer {
		os.rm(exe) or {}
	}
	r := os.execute('VGC_PERM=0 VGC_GCTRACE=2 T=2 STEPS=10000 ${os.quoted_path(exe)}')
	assert r.exit_code == 0, r.output
	assert r.output.contains(' bad=0'), r.output
	assert !r.output.contains('] perm spans='), r.output
}

// cx-home/v#15 / cx-private's repr-guard red on fe3095ab6: the first cycle
// promotes nothing unless the program asked (vgc_set_permanent), so ~8 MB held
// across it and dropped after is reclaimed by the next collections. The teeth:
// the program asking (PERM_TEETH=1: vgc_set_permanent before that collection)
// keeps the strings for the life of the process. (VGC_PERM_CYCLE=1, the old
// teeth, no longer keeps them: its promotion is the first pacer cycle inside
// the fill, and it leaves young the array a stack word names —
// https://github.com/cx-home/v/issues/113 — the strings then die with it.)
fn test_no_automatic_promotion_of_the_first_cycles_live_set() {
	exe := build_src('perm_transient.v', '')
	defer {
		os.rm(exe) or {}
	}
	r := os.execute('VGC_GCTRACE=2 ${os.quoted_path(exe)}')
	assert r.exit_code == 0, r.output
	assert !r.output.contains('] perm spans='), 'promoted without a request: ${r.output}'
	held := r.output.all_after('held_kb=').int()
	assert held < 2048, 'the dropped transient stayed live: ${held} KB\n${r.output}'
	t := os.execute('PERM_TEETH=1 ${os.quoted_path(exe)}')
	assert t.exit_code == 0, t.output
	theld := t.output.all_after('held_kb=').int()
	assert theld > 6144, 'no teeth: PERM_TEETH=1 held only ${theld} KB\n${t.output}'
}

// cx-home/v#15: vgc_set_permanent's epoch — the promotion cycle runs while
// ~6 MB of strings allocated AFTER the call is live; only the records built
// before it become permanent, the strings are reclaimed once dropped, and a
// young record stored into each permanent one survives. Also the data-segment
// root scan leaves the permanent range's bounds out: vgc_perm_hi (the end of
// the highest permanent span = the base of the next) rooted the dropped array
// and everything it held (after_kb 10,468 against 1,093 here).
fn test_the_epoch_promotes_only_what_was_allocated_before_the_call() {
	exe := build_src('perm_epoch.v', '')
	defer {
		os.rm(exe) or {}
	}
	r := os.execute('VGC_GCTRACE=2 ${os.quoted_path(exe)}')
	assert r.exit_code == 0, r.output
	assert r.output.contains(' bad=0 '), r.output
	assert r.output.contains('promoted=1'), 'no promotion: ${r.output}'
	ref := os.execute('VGC_PERM=0 ${os.quoted_path(exe)}')
	assert ref.exit_code == 0, ref.output
	after := r.output.all_after('after_kb=').int()
	ref_after := ref.output.all_after('after_kb=').int()
	assert after <= ref_after + 1024, 'the epoch kept ${after} KB live against ${ref_after} KB without the generation\n${r.output}'
	// the generation holds the records (~1 MB), not the strings (~9 MB)
	perm_kb := r.output.all_after('] perm spans=').all_after('KB=').int()
	assert perm_kb > 512 && perm_kb < 4096, 'perm KB=${perm_kb}\n${r.output}'
}
