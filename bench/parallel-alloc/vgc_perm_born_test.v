// vgc_perm_born_test.v — BORN PERMANENT (https://github.com/cx-home/v/issues/134
// slice V3, done-when 5): vgc_malloc_permanent(n) and vgc_perm_route make an
// object permanent and marked at birth, in spans of their own, so a collection
// after the build does not trace it (core's module_def_build_epoch_test row:
// the second collection after the build traces at most a quarter of what the
// build added), and a young object only a born one holds — stored at birth,
// by the struct literal's copy, or later by a field store — is never swept.
//
// permanent/perm_born.v: 20,000 bodies of 64 B, each holding a young leaf.
//
// Run: ./v -gc e -cc cc test bench/parallel-alloc/vgc_perm_born_test.v
module main

import os

fn build(extra string) string {
	src := os.join_path(@DIR, 'permanent', 'perm_born.v')
	exe := os.join_path(os.vtmp_dir(),
		'vgc_perm_born_${os.getpid()}${extra.replace(' ', '_').replace('-', '')}')
	r :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -cc cc -enable-globals ${extra} -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, r.output
	return exe
}

struct Row {
	grew   u64
	traced u64
	bad    u64
	missed u64
	born   u64
	out    string
}

fn run(exe string, arm string, env string) Row {
	r := os.execute('${env} ${os.quoted_path(exe)} ${arm}')
	assert r.exit_code == 0, '${env} ${arm}: ${r.output#[-3000..]}'
	mut row := Row{
		out: r.output
	}
	for l in r.output.split_into_lines() {
		if l.starts_with('built ') {
			row = Row{
				...row
				grew:   l.all_after(' grew_kb=').all_before(' ').u64()
				traced: l.all_after(' traced_kb=').all_before(' ').u64()
			}
		} else if l.starts_with('done ') {
			row = Row{
				...row
				bad:    l.all_after(' bad=').all_before(' ').u64()
				missed: l.all_after(' missed=').all_before(' ').u64()
				born:   l.all_after(' born_kb=').all_before(' ').u64()
			}
		}
	}
	eprintln('BORN ${arm} ${env}: grew ${row.grew} KB traced ${row.traced} KB bad ${row.bad} missed ${row.missed} born ${row.born} KB')
	return row
}

fn test_a_born_bodies_are_not_traced_after_the_build() {
	exe := build('')
	defer {
		os.rm(exe) or {}
	}
	y := run(exe, 'young', '')
	assert y.bad == 0, y.out#[-2000..]
	// the control: young bodies are traced by the collection after the build
	assert y.grew >= 1000 && y.traced * 2 >= y.grew, y.out#[-2000..]
	for arm in ['call', 'route', 'mt'] {
		r := run(exe, arm, '')
		assert r.bad == 0, '${arm}: ${r.out#[-2000..]}'
		assert r.born >= 1250, '${arm}: born ${r.born} KB: ${r.out#[-2000..]}'
		assert r.grew + 64 >= y.grew, '${arm}: ${r.out#[-2000..]}'
		// the young leaves and the defs' arrays are traced as before; of the
		// born bodies at most a quarter is (core's module_def_build_epoch_test
		// bound): what the young arm traced less what this arm traced
		assert y.traced >= r.traced + r.born * 3 / 4, '${arm}: traced ${r.traced} KB against the young arm ${y.traced} KB, ${r.born} KB born: ${r.out#[-2000..]}'
		// no object stays held once the build is over
		assert r.out.contains('cyc=11 ') && r.out.all_after('cyc=11 ').contains(' held=0 '), '${arm}: ${r.out#[-2000..]}'
	}
}

fn test_b_off_switches_fall_back_to_young() {
	exe := build('')
	defer {
		os.rm(exe) or {}
	}
	// VGC_PERM=0: no permanent generation, the bodies are young and sound
	r := run(exe, 'route', 'VGC_PERM=0')
	assert r.bad == 0 && r.born == 0, r.out#[-2000..]
	c := run(exe, 'call', 'VGC_PERM_BORN=0')
	assert c.bad == 0 && c.born == 0, c.out#[-2000..]
}

fn test_e_an_epoch_after_the_build_is_sound() {
	// a vgc_set_permanent epoch after the build: its promotion takes no born
	// span (no candidate row) and the born bodies keep their young leaves.
	// (The stop after the promotion still re-reads every permanent span the
	// stack exclusion dirtied — slice V2's; the dirt is printed, not bounded.)
	exe := build('-d vgc_cm_verify')
	defer {
		os.rm(exe) or {}
	}
	for arm in ['call', 'route'] {
		r := run(exe, arm, 'PERM_BORN_EPOCH=1')
		assert r.bad == 0 && r.missed == 0, '${arm}: ${r.out#[-2000..]}'
		assert r.out.contains('epoch dirt_objs='), '${arm}: ${r.out#[-2000..]}'
		eprintln('BORN ${arm} epoch: ${r.out.all_after('epoch ').all_before('\n')}')
	}
}

fn test_d_teeth_a_born_object_not_scanned_at_its_first_stop_loses_its_leaf() {
	// -d vgc_pborn_teeth: no young_bits bit and no hold at birth — the leaf
	// stored by the struct literal's copy is found by no stop
	exe := build('-d vgc_pborn_teeth')
	defer {
		os.rm(exe) or {}
	}
	r := run(exe, 'route', '')
	// in a -d vgc_cm_verify suite run (VFLAGS) the teeth build is a verifier
	// build too: its re-mark from zero keeps the leaves alive and counts them
	// as missed instead
	assert r.bad > 0 || r.missed > 0, r.out#[-2000..]
}

fn test_c_no_verifier_miss() {
	exe := build('-d vgc_cm_verify')
	defer {
		os.rm(exe) or {}
	}
	for arm in ['call', 'route', 'mt'] {
		for cm in ['VGC_CM=0', 'VGC_CM=1'] {
			r := run(exe, arm, cm)
			assert r.bad == 0 && r.missed == 0, '${cm} ${arm}: ${r.out#[-2000..]}'
		}
	}
}
