// An old object's word whose target the program freed itself is not a reference to the
// slot's next occupant (https://github.com/cx-home/v/issues/121 S1's gate; the verifier's
// shadow of https://github.com/cx-home/v/issues/150): young/freed_word.v keeps, in 20,000
// old holders, a word that named an old child, frees the child with `unsafe { free() }`
// and leaves the word; young junk takes the slots and minors run. -d vgc_cm_verify held 1
// in the word's shadow (it named an allocated object at the holder's last scan), so the
// re-mark followed the word to the newcomer and counted it missed: 31,253 on V main
// db9a2f6bdd, every run (eval_nest_test: 3 runs of 40 on the slice's head).
// https://github.com/cx-home/v/issues/121 slice S1f (DESIGN-121 (5) ruling 10), in the
// verifier's build only: an explicit free puts the slot on hold until the sweep of the next
// cycle whose re-mark has run, and the re-mark, at a shadow-1 word that names a held slot,
// writes the shadow as a scan would and follows nothing (vgc_cmv_fh_take doc).
// Green: ARM=freed missed=0 and bad=0 in 20 of 20 runs, VGC_CM 0 and 1; red again on the
// same binary with VGC_VERIFY_FREE_HOLD=0. The teeth stay, each missed above 0 in 20 of
// 20: ARM=raw (the word then written as an integer, no gate, with the address of a young
// child born before the free) and ARM=rawafter (free, then at once the address of a child
// born after it). The shipped build holds nothing: ARM=reuse, built without the verifier,
// takes freed slots again before any cycle (reused of at least 1,900 of 2,000, held=0); the verifier's build
// reads reused=0 with every free on hold.
// What the verifier cannot see after this: a word left naming a freed slot across a whole
// cycle and THEN written, with no gate, with the address of the slot's new occupant.
//
//   ../../v -gc e -cc cc test bench/parallel-alloc/vgc_young_freed_word_test.v
module main

import os

fn exe_path(verify bool) string {
	return os.join_path(os.vtmp_dir(), 'vgc_young_freed_word_${os.getpid()}_${verify}')
}

fn build(verify bool) string {
	src := os.join_path(@DIR, 'young', 'freed_word.v')
	exe := exe_path(verify)
	if os.exists(exe) {
		return exe
	}
	d := if verify { '-d vgc_cm_verify' } else { '' }
	r :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -cc cc -enable-globals ${d} -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, r.output
	return exe
}

fn num(out string, key string) u64 {
	return out.all_after(' ${key}=').all_before(' ').trim_space().u64()
}

fn line(out string) string {
	return 'freed_word:' + out.all_after_last('freed_word:').all_before('\n')
}

fn runs(arm string, env string, n int) []string {
	exe := build(true)
	mut lines := []string{}
	for run in 0 .. n {
		cm := if run % 2 == 0 { '0' } else { '1' }
		o := os.execute('ARM=${arm} VGC_YOUNG=1 VGC_CM=${cm} ${env} ${os.quoted_path(exe)}')
		assert o.exit_code == 0 && o.output.contains('freed_word: arm=${arm} '), o.output#[-400..]
		lines << 'cm=${cm} ' + line(o.output)
	}
	println('${arm:-8} ${env} ${lines[0]}')
	return lines
}

// the teeth: a store no barrier covered is still counted
fn test_a_raw_store_over_the_freed_word_is_counted() {
	mut red := []string{}
	for arm in ['raw', 'rawafter'] {
		for l in runs(arm, '', 20) {
			if num(l, 'missed') == 0 || num(l, 'minors') < 10 || num(l, 'held') == 0 {
				red << '${arm} ${l}'
			}
		}
	}
	assert red.len == 0, red.join('\n')
}

// the red, kept readable on the binary: with no hold the newcomer is counted
fn test_without_the_hold_the_freed_word_is_followed() {
	for l in runs('freed', 'VGC_VERIFY_FREE_HOLD=0', 2) {
		assert num(l, 'missed') > 0 && num(l, 'held') == 0, l
	}
}

fn test_a_word_left_naming_a_freed_object_is_not_a_miss() {
	mut red := []string{}
	for l in runs('freed', '', 20) {
		if num(l, 'missed') != 0 || num(l, 'bad') != 0 || num(l, 'minors') < 10
			|| num(l, 'held') == 0 {
			red << l
		}
	}
	assert red.len == 0, red.join('\n')
}

// the hold is the verifier's alone: the shipped build takes a freed slot again at once
fn test_the_shipped_build_takes_freed_slots_again() {
	held := runs('reuse', '', 1)[0]
	assert num(held, 'reused') == 0 && num(held, 'held') >= 2000, held
	os.rm(exe_path(true)) or {}
	exe := build(false)
	defer {
		os.rm(exe) or {}
	}
	for young in ['0', '1'] {
		o := os.execute('ARM=reuse VGC_YOUNG=${young} ${os.quoted_path(exe)}')
		l := line(o.output)
		println('shipped young=${young} ${l}')
		assert o.exit_code == 0 && num(l, 'reused') >= 1900 && num(l, 'held') == 0, o.output
	}
}
