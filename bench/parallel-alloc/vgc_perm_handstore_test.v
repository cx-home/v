// vtest build: !windows
// vgc_perm_handstore_test.v — cx-home/v#120: a store a hand-written barrier
// site of vlib makes into a PERMANENT buffer is recorded even when a stop
// runs between the site's barrier call and its store. The sites (map.set,
// array.v's insert_many / set_unsafe / set / push / push_many, arrays.copy,
// the channel copies) called vgc_wb_store_into before the store and never
// after: the stop took and cleared the card, the store landed unrecorded,
// and the young referent it names was swept while live. Each site now reads
// the stop count before its call (vgc_wb_epoch_read) and calls again after
// the store when a stop ran in between (vgc_wb_store_after), as the
// generated C's second gate does.
//
// The program is permanent/perm_handstore.v; three arms:
//   map1 — one thread, -d vgc_cm_verify (every cycle re-marked from zero):
//          600 permanent string-keyed maps with spare capacity, ONE new
//          64 KB key into each at VGC_NEXT_GC_MB=1 (the key clone allocates
//          between the call and the stores); the verifier counts no miss.
//   map2 — the other thread collecting while 5 new keys go into each of
//          20,000 permanent maps; every value reads back.
//   arr  — the other thread collecting while ONE push_many of 256 fresh
//          objects goes into each of 8,000 permanent arrays; every
//          element reads back.
// Each arm under VGC_CM=0 and VGC_CM=1. On 92a1f7d2e8 (no second call):
// map1 missed=1 in every run (the deterministic red); map2 and arr hit by
// chance (a stop inside a copy a few hundred ns wide): red 19 and 12 of 20
// runs at these sizes. ROUNDS=<r> (perm_handstore.v) repeats an arm for a
// stronger witness run by hand; the suite keeps one round (4 rounds of arr
// took ~7 min under load).
//
// Run: ./v -gc e -cc cc test bench/parallel-alloc/vgc_perm_handstore_test.v
module main

import os

fn build(extra string) string {
	src := os.join_path(@DIR, 'permanent', 'perm_handstore.v')
	exe := os.join_path(os.vtmp_dir(),
		'vgc_perm_handstore_${os.getpid()}${extra.replace(' ', '_').replace('-', '')}')
	r :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -cc cc ${extra} -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, r.output
	return exe
}

fn field(out string, name string) string {
	return out.all_after(' ${name}=').all_before(' ').trim_space()
}

fn run_arm(exe string, env string) {
	r := os.execute('${env} ${os.quoted_path(exe)} 2>/dev/null')
	println('${env}: ${r.output.trim_space()}')
	assert r.output.contains(' perm=true '), 'the holders were not promoted: ${env}: ${r.output}'
	assert field(r.output, 'bad') == '0', 'a value stored into a permanent object was lost: ${env}: ${r.output}'
	assert field(r.output, 'missed') == '0', 'the verifier counted a missed object: ${env}: ${r.output}'
	assert r.exit_code == 0, '${env}: ${r.output}'
}

fn test_one_store_into_each_permanent_map_while_its_key_clone_collects() {
	exe := build('-d vgc_cm_verify')
	defer {
		os.rm(exe) or {}
	}
	for cm in ['0', '1'] {
		run_arm(exe, 'ARM=map1 N=600 VGC_NEXT_GC_MB=1 VGC_CM=${cm}')
	}
}

fn test_stores_into_permanent_maps_and_arrays_while_another_thread_collects() {
	exe := build('')
	defer {
		os.rm(exe) or {}
	}
	for cm in ['0', '1'] {
		run_arm(exe, 'ARM=map2 N=20000 VGC_CM=${cm}')
		run_arm(exe, 'ARM=arr N=8000 VGC_CM=${cm}')
	}
}
