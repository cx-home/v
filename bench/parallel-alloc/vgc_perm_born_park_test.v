// vgc_perm_born_park_test.v — a born-permanent object whose builder is frozen
// inside the allocator across a concurrent cycle's first stop is marked in
// that cycle (https://github.com/cx-home/v/issues/134 slice V5b; the keeper's
// read, https://github.com/cx-home/v/issues/134#issuecomment-7855779994).
//
// The freeze: allocation bit set, no mark, permanent bit not set yet. The
// first stop's clear walk starts the span's mark bits from a perm_bits
// without the object, and no scan marks a permanent object afterwards (a word
// that names one is dropped: by vgc_scan_perm_obj's full path, and with
// VGC_PBORN_PAGES by the page test before it). Red before the slice, with the
// page switch on AND off: the cycle's sweep frees the object while its born
// parent names it, and the slot's next owner writes over it.
//
// The program (permanent/perm_born_park.v) is built with -d vgc_pborn_park,
// the knob that holds the builder in that freeze until the stop has passed.
//
// Run: ./v -gc e -cc cc test bench/parallel-alloc/vgc_perm_born_park_test.v
module main

import os

fn build(extra string) string {
	src := os.join_path(@DIR, 'permanent', 'perm_born_park.v')
	exe := os.join_path(os.vtmp_dir(),
		'vgc_perm_born_park_${os.getpid()}${extra.replace(' ', '_').replace('-', '')}')
	r :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -cc cc -enable-globals -d vgc_pborn_park ${extra} -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, r.output
	return exe
}

struct Row {
	formed bool // a first stop passed while the builder was parked, and the builder was done inside the mark
	alloc  int
	mark   int
	perm   int
	bad    int
	missed u64
	rc     int
	out    string
}

fn run1(exe string, env string) Row {
	r := os.execute('${env} VGC_NEXT_GC_MB=6000 ${os.quoted_path(exe)}')
	mut row := Row{
		rc:    r.exit_code
		out:   r.output
		alloc: -1
		bad:   -1
	}
	for l in r.output.split_into_lines() {
		if l.starts_with('park ') {
			row = Row{
				...row
				formed: l.contains(' state=2 ') && l.contains(' done_phase=1 ')
			}
		} else if l.starts_with('x ') {
			row = Row{
				...row
				alloc: l.all_after(' alloc=').all_before(' ').int()
				mark:  l.all_after(' mark=').all_before(' ').int()
				perm:  l.all_after(' perm=').all_before(' ').int()
			}
		} else if l.starts_with('done ') {
			row = Row{
				...row
				bad:    l.all_after(' bad=').all_before(' ').int()
				missed: l.all_after(' missed=').all_before(' ').u64()
			}
		}
	}
	eprintln('BORN PARK ${env}: rc ${row.rc} formed ${row.formed} alloc ${row.alloc} mark ${row.mark} perm ${row.perm} bad ${row.bad} missed ${row.missed}')
	return row
}

// the case must form (the stop inside the freeze, the span filled before the
// cycle's end): a run where it did not is taken again
fn run(exe string, env string) Row {
	mut row := Row{}
	for _ in 0 .. 5 {
		row = run1(exe, env)
		if row.formed || row.rc != 0 {
			break
		}
	}
	return row
}

fn test_a_a_born_object_frozen_across_the_first_stop_is_marked() {
	exe := build('')
	defer {
		os.rm(exe) or {}
	}
	// the page switch on and off: the full path drops the word as the page
	// test does
	for env in ['VGC_CM=1', 'VGC_CM=1 VGC_PBORN_PAGES=1', 'VGC_CM=1 VGC_PBORN_PAGES=0'] {
		r := run(exe, env)
		assert r.rc == 0, '${env}: ${r.out#[-2000..]}'
		assert r.formed, '${env}: the case did not form: ${r.out#[-2000..]}'
		assert r.alloc == 1 && r.perm == 1, '${env}: the cycle freed a live born object: ${r.out#[-2000..]}'
		assert r.mark == 1, '${env}: ${r.out#[-2000..]}'
		assert r.bad == 0, '${env}: the object was written over: ${r.out#[-2000..]}'
	}
}

fn test_b_teeth_without_the_mark_the_object_is_freed() {
	// TEETH: -d vgc_pborn_mark_off takes the slice's mark out again
	exe := build('-d vgc_pborn_mark_off')
	defer {
		os.rm(exe) or {}
	}
	r := run(exe, 'VGC_CM=1 VGC_PBORN_PAGES=0')
	if r.rc != 0 && r.out.contains('1349') {
		// the whole test under VFLAGS='-d vgc_cm_verify': the verifier
		// aborts before the sweep (test c's teeth)
		return
	}
	assert r.rc == 0, r.out#[-2000..]
	assert r.formed, 'the case did not form: ${r.out#[-2000..]}'
	assert r.alloc == 0, 'teeth: the case no longer frees the object without the mark (the test reads nothing): ${r.out#[-2000..]}'
}

fn test_c_no_verifier_miss_and_the_verifier_names_an_unmarked_born_object() {
	exe := build('-d vgc_cm_verify')
	for env in ['VGC_CM=1', 'VGC_CM=1 VGC_PBORN_PAGES=0'] {
		r := run(exe, env)
		assert r.rc == 0 && r.formed, '${env}: ${r.out#[-2000..]}'
		assert r.alloc == 1 && r.mark == 1 && r.bad == 0 && r.missed == 0, '${env}: ${r.out#[-2000..]}'
	}
	os.rm(exe) or {}
	// teeth: without the mark the verifier build aborts before the sweep
	// (0x1349: a permanent object of a born span that is not marked)
	teeth := build('-d vgc_cm_verify -d vgc_pborn_mark_off')
	t := os.execute('VGC_CM=1 VGC_NEXT_GC_MB=6000 ${os.quoted_path(teeth)}')
	os.rm(teeth) or {}
	assert t.exit_code != 0 && t.output.contains('1349'), 'teeth: the verifier build did not abort on an unmarked permanent object of a born span: rc=${t.exit_code} ${t.output#[-1500..]}'
	eprintln('BORN PARK TEETH -d vgc_pborn_mark_off: the verifier build aborts (0x1349)')
}
