// vgc_perm_obj_dirty_test.v — the permanent generation's dirty mark at object
// grain (cx-core-code#392 K1): one bit for 64 B of heap (vgc_wb_gran_shift)
// replaces the byte for an 8 KB page, and a plain stop-the-world cycle
// re-scans only the permanent objects that overlap a set bit plus those
// young_bits names. With the page byte, one store into any object of a
// permanent span — or a young object's own first stores in one of the span's
// free slots — re-scanned every permanent object of the span: the design's
// probe re-scanned 63,679 of 80,000 permanent objects a cycle with NO store
// into a permanent object at all, and 15,594 for 500 stores.
//
// permanent/obj_dirty.v: 80,000-100,000 permanent nodes, young nodes churned
// every cycle (into the permanent spans' free slots on the HOLE arms), true
// stores of a fresh young node into permanent ones (the only reference), and
// interior stores (an element slot past a permanent buffer's first 64 B, a
// field at offset 96 of a permanent record); every held young node is read
// back by its tag at the end, and the churned nodes the ring holds after
// every cycle. The counts read are the `dirty_objs=` of the
// VGC_GCTRACE=2 perm line (the permanent objects re-scanned because of a
// dirty mark), the maximum over the second half of the run's collections.
// VGC_PERM_OBJ_DIRTY=0 keeps the whole-span selection on the same bit table:
// the RED numbers below are read from it. The counting arms run VGC_CM=0:
// K1 narrows the stop-the-world cycle only, and the adaptive collector
// (VGC_CM=2) sometimes runs every cycle of this program concurrently (85 of
// 87 in one run), where both rules read nothing. The verifier arm runs the
// adaptive collector and VGC_CM=1 as well.
//
// Run: ./v -gc e -cc cc test bench/parallel-alloc/vgc_perm_obj_dirty_test.v
module main

import os

fn build(extra string) string {
	src := os.join_path(@DIR, 'permanent', 'obj_dirty.v')
	exe := os.join_path(os.vtmp_dir(),
		'vgc_perm_obj_dirty_${os.getpid()}${extra.replace(' ', '_').replace('-', '')}')
	r :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -cc cc -enable-globals ${extra} -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, r.output
	return exe
}

struct Run {
	out    string
	steady u64 // the most permanent objects re-scanned by dirt in one collection, second half
	cycles int
	missed bool // a perm line read missed != 0
}

// run_slots runs a free-slot arm until the allocator put young nodes in the
// permanent spans' free slots (`in_perm=` >= 1,000 of the last cycle's 4,096:
// it does not on every run — about one in six reuses none, and then the arm
// would read nothing under either rule), at most five runs
fn run_slots(exe string, env string) Run {
	mut r := Run{}
	for _ in 0 .. 5 {
		r = run(exe, env)
		if r.out.all_after(' in_perm=').all_before(' ').int() >= 1000 {
			return r
		}
	}
	assert false, '${env}: no run put young nodes in the permanent free slots: ${r.out#[-500..]}'
	return r
}

fn run(exe string, env string) Run {
	r := os.execute('${env} VGC_GCTRACE=2 ${os.quoted_path(exe)}')
	assert r.exit_code == 0, '${env}: ${r.output#[-3000..]}'
	assert r.output.contains(' bad=0 '), '${env}: a held young node was lost: ${r.output#[-3000..]}'
	lines := r.output.split_into_lines().filter(it.contains('] perm spans='))
	assert lines.len >= 20, '${env}: ${r.output#[-3000..]}'
	mut m := u64(0)
	mut missed := false
	for i, l in lines {
		d := l.all_after(' dirty_objs=').all_before(' ').u64()
		if i >= lines.len / 2 && d > m {
			m = d
		}
		if l.contains(' missed=') && !l.contains(' missed=0 ') {
			missed = true
		}
	}
	return Run{
		out:    r.output
		steady: m
		cycles: lines.len
		missed: missed
	}
}

// (a) a 128 B class, every fifth slot of the permanent spans free and young
// nodes allocated there, no store into a permanent object: a young node's
// granules are its own, so (almost) no permanent object is selected
fn test_free_slots_of_a_128_byte_class_select_no_permanent_object() {
	exe := build('-d obj128')
	defer {
		os.rm(exe) or {}
	}
	k1 := run_slots(exe, 'VGC_CM=0 HOLE=5')
	assert k1.out.contains('done size=128 '), k1.out#[-500..]
	assert k1.steady <= 800, 'K1 re-scanned ${k1.steady} permanent objects a cycle (<= 800)'
	old := run_slots(exe, 'VGC_CM=0 HOLE=5 VGC_PERM_OBJ_DIRTY=0')
	assert old.steady >= 60000, 'the whole-span rule read ${old.steady} (>= 60,000: the RED)'
	println('128 B free slots: K1 ${k1.steady} / whole span ${old.steady}')
}

// (b) the 96 B class: every second young node's base granule also covers
// its permanent neighbour's tail (the overlap rule an interior store needs),
// so at most one neighbour a young node is selected
fn test_free_slots_of_a_96_byte_class_select_at_most_a_neighbour() {
	exe := build('')
	defer {
		os.rm(exe) or {}
	}
	k1 := run_slots(exe, 'VGC_CM=0 HOLE=5')
	assert k1.out.contains('done size=96 '), k1.out#[-500..]
	assert k1.steady <= 9000, 'K1 re-scanned ${k1.steady} permanent objects a cycle (<= 9,000)'
	old := run_slots(exe, 'VGC_CM=0 HOLE=5 VGC_PERM_OBJ_DIRTY=0')
	assert old.steady >= 28455, 'the whole-span rule read ${old.steady} (>= 28,455: the RED)'
	println('96 B free slots: K1 ${k1.steady} / whole span ${old.steady}')
}

// (c) 500 true stores a cycle into permanent objects, each the only
// reference to a fresh young node: about one object a store is re-scanned
// (the stored-into one; at 96 B sometimes its neighbour), and every node
// stored is read back intact after 40 cycles
fn test_500_stores_rescan_the_stored_objects_and_keep_their_referents() {
	exe := build('')
	defer {
		os.rm(exe) or {}
	}
	k1 := run(exe, 'VGC_CM=0 STORES=500')
	assert k1.steady <= 1100, 'K1 re-scanned ${k1.steady} permanent objects a cycle (<= 1,100)'
	held := k1.out.all_after(' held=').all_before(' ').int()
	assert held >= 15000, 'the stored referents were not held: ${held}'
	old := run(exe, 'VGC_CM=0 STORES=500 VGC_PERM_OBJ_DIRTY=0')
	assert old.steady >= 15000, 'the whole-span rule read ${old.steady} (>= 15,000: the RED)'
	println('500 stores: K1 ${k1.steady} / whole span ${old.steady}, ${held} referents read back')
}

// (d) the verifier (-d vgc_cm_verify re-marks every cycle from zero) counts
// no miss on every arm, under the stop-the-world collector K1 narrows and
// under the concurrent one (VGC_CM=1, which keeps the whole-span rule)
fn test_the_verifier_counts_no_miss() {
	exe := build('-d vgc_cm_verify')
	defer {
		os.rm(exe) or {}
	}
	for env in ['HOLE=5', 'STORES=500', 'HOLE=5 STORES=500', 'VGC_CM=1 STORES=500'] {
		r := run(exe, 'CYC=24 ${env}')
		assert r.out.contains(' missed=0 '), '${env}: no verifier line: ${r.out#[-2000..]}'
		assert !r.missed, '${env}: the verifier counted a miss: ${r.out#[-3000..]}'
	}
	exe128 := build('-d obj128 -d vgc_cm_verify')
	defer {
		os.rm(exe128) or {}
	}
	r := run(exe128, 'CYC=24 HOLE=5 STORES=500')
	assert !r.missed, 'obj128: the verifier counted a miss: ${r.out#[-3000..]}'
}

// (e) the teeth: built with -d vgc_cm_nobarrier (the re-scan skipped) the
// same program loses the young nodes only permanent objects hold — the
// read-back is what the green arms pass
fn test_without_the_rescan_the_stored_referents_are_lost() {
	exe := build('-d obj128 -d vgc_cm_nobarrier')
	defer {
		os.rm(exe) or {}
	}
	r := os.execute('STORES=500 ${os.quoted_path(exe)}')
	assert r.exit_code != 0 || !r.output.contains(' bad=0 '), 'no teeth: ${r.output#[-500..]}'
}
