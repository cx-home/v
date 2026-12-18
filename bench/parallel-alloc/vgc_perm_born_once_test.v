// vgc_perm_born_once_test.v — a born-permanent object is read once at the
// stop after its birth (https://github.com/cx-home/v/issues/134 slice V5):
// the stop that drops its hold reads it in full, and the walk of the same
// stop does not read it a second time for the dirt its own initialising
// stores left. Red before the slice (and with VGC_PBORN_ONCE=0): the walk
// reads every one of the 32,768 born bodies again.
//
// Run: ./v -gc e -cc cc test bench/parallel-alloc/vgc_perm_born_once_test.v
module main

import os

fn build(extra string) string {
	src := os.join_path(@DIR, 'permanent', 'perm_born_once.v')
	exe := os.join_path(os.vtmp_dir(),
		'vgc_perm_born_once_${os.getpid()}${extra.replace(' ', '_').replace('-', '')}')
	r :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -cc cc -enable-globals ${extra} -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, r.output
	return exe
}

struct Row {
	born    u64
	dropped u64
	dirt    u64
	bad     u64
	missed  u64
	out     string
}

fn run(exe string, env string) Row {
	r := os.execute('${env} ${os.quoted_path(exe)}')
	assert r.exit_code == 0, '${env}: ${r.output#[-3000..]}'
	mut row := Row{
		out: r.output
	}
	for l in r.output.split_into_lines() {
		if l.starts_with('once ') {
			row = Row{
				...row
				born:    l.all_after(' born_objs=').all_before(' ').u64()
				dropped: l.all_after(' dropped=').all_before(' ').u64()
				dirt:    l.all_after(' dirt_objs=').all_before(' ').u64()
			}
		} else if l.starts_with('done ') {
			row = Row{
				...row
				bad:    l.all_after(' bad=').all_before(' ').u64()
				missed: l.all_after(' missed=').all_before(' ').u64()
			}
		}
	}
	eprintln('BORN ONCE ${env}: born ${row.born} dropped ${row.dropped} walk dirt ${row.dirt} bad ${row.bad} missed ${row.missed}')
	return row
}

fn test_a_the_walk_does_not_read_a_born_object_again() {
	exe := build('')
	defer {
		os.rm(exe) or {}
	}
	// no collection of the pacer's during the build: the one stop after it
	// drops every hold
	r := run(exe, 'VGC_NEXT_GC_MB=6000')
	assert r.bad == 0, r.out#[-2000..]
	// every hold dropped at the one stop after the build
	assert r.dropped * 10 >= r.born * 9, r.out#[-2000..]
	// the stop reads at most 1.15 times the born objects: the hold drops' one
	// read each, and at most 0.15 more by the walk
	assert r.dirt * 100 <= r.born * 15, 'the walk read ${r.dirt} of ${r.born} born objects again: ${r.out#[-2000..]}'
}

fn test_b_control_the_switch_off_reads_them_twice() {
	exe := build('')
	defer {
		os.rm(exe) or {}
	}
	r := run(exe, 'VGC_NEXT_GC_MB=6000 VGC_PBORN_ONCE=0')
	assert r.bad == 0, r.out#[-2000..]
	// the control: the program does dirty its born spans
	assert r.dirt * 10 >= r.born * 8, r.out#[-2000..]
}

fn test_d_a_born_spans_pages_are_settled_pages_from_its_birth() {
	exe := build('')
	defer {
		os.rm(exe) or {}
	}
	// the switch is off by default (one window is open: vgc_pborn_pages' doc)
	r := run(exe, 'VGC_PBORN_PAGES=1')
	assert r.out.contains('pages born_settled=1 '), r.out#[-2000..]
	// off: the byte is left to the first sweep
	c := run(exe, '')
	assert c.out.contains('pages born_settled=0 '), c.out#[-2000..]
	assert r.bad == 0 && c.bad == 0, r.out#[-2000..]
}

fn test_c_no_verifier_miss() {
	exe := build('-d vgc_cm_verify')
	defer {
		os.rm(exe) or {}
	}
	for cm in ['VGC_CM=0', 'VGC_CM=1'] {
		for once in ['VGC_PBORN_ONCE=1', 'VGC_PBORN_ONCE=0', 'VGC_PBORN_PAGES=1'] {
			r := run(exe, '${cm} ${once}')
			assert r.bad == 0 && r.missed == 0, '${cm} ${once}: ${r.out#[-2000..]}'
		}
	}
}
