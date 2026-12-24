// vgc_young_fill_sites_test.v — https://github.com/cx-home/v/issues/121 S1c (DESIGN-121 (3)),
// the size rule: an object of 2 KB or more never takes a pointer store without a card, so a
// minor's age scan leaves such an object out. Each SITE of young/fill_sites.v is one place
// that fills a large buffer without the store barrier while its own loop allocates; minors
// run inside the fill. Red arm (VGC_FILL_CARDS=0: no card after the fill's stores): elements
// are lost. Green: 0 lost in 20 of 20 runs a site. VGC_AGE_SCAN_LARGE=1 with the cards off
// is the scan as it was before the rule: 0 lost.
//
// Run: ./v -gc e -cc cc test bench/parallel-alloc/vgc_young_fill_sites_test.v
module main

import os

const sites = ['adefault', 'mdefault', 'repeat', 'keys', 'mclone', 'conv', 'irepeat', 'sdefault']

fn exe_path() string {
	return os.join_path(os.vtmp_dir(), 'vgc_young_fill_sites_${os.getpid()}')
}

fn build() string {
	src := os.join_path(@DIR, 'young', 'fill_sites.v')
	exe := exe_path()
	if os.exists(exe) {
		return exe
	}
	r :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -cc cc -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, r.output
	return exe
}

fn num(out string, key string) u64 {
	return out.all_after(' ${key}=').all_before(' ').trim_space().u64()
}

// without the card after the fill's stores an element stored after the first
// stop inside the fill is named by an old buffer no minor reads
fn test_a_fill_without_its_cards_loses_elements() {
	exe := build()
	mut not_red := []string{}
	for site in sites {
		o := os.execute('SITE=${site} VGC_YOUNG=1 VGC_FILL_CARDS=0 ${os.quoted_path(exe)}')
		println('red   ${o.output.trim_space()}')
		if o.exit_code == 0 || num(o.output, 'bad') == 0 {
			not_red << '${site}: rc=${o.exit_code} ${o.output.trim_space()}'
		}
	}
	assert not_red.len == 0, not_red.join('\n')
}

fn test_a_fill_keeps_every_element() {
	exe := build()
	mut red := []string{}
	for site in sites {
		mut cards := u64(0)
		for run in 0 .. 20 {
			cm := if run % 2 == 0 { '0' } else { '1' }
			o := os.execute('SITE=${site} VGC_YOUNG=1 VGC_CM=${cm} ${os.quoted_path(exe)}')
			if o.exit_code != 0 || !o.output.contains(' bad=0') {
				red << '${site} run ${run} cm=${cm}: rc=${o.exit_code} ${o.output.trim_space()}'
			}
			cards += num(o.output, 'fill_cards')
			if run == 0 {
				println('green ${o.output.trim_space()}')
			}
		}
		// the fills did set cards: a run where no stop landed inside a fill proves nothing
		assert cards > 0, '${site}: no fill set a card in 20 runs'
	}
	assert red.len == 0, red.join('\n')
}

// the switch back: the age scan reads large named objects whole, as before the rule
fn test_the_whole_age_scan_keeps_every_element_without_cards() {
	exe := build()
	mut red := []string{}
	for site in sites {
		o :=
			os.execute('SITE=${site} VGC_YOUNG=1 VGC_FILL_CARDS=0 VGC_AGE_SCAN_LARGE=1 ${os.quoted_path(exe)}')
		if o.exit_code != 0 || !o.output.contains(' bad=0') {
			red << '${site}: rc=${o.exit_code} ${o.output.trim_space()}'
		}
		assert num(o.output, 'large_skipped') == 0, o.output
	}
	assert red.len == 0, red.join('\n')
}

// a buffer under 2 KB has no card after its fill's stores: the age list keeps it
// while it is half-built, with the list's cut on (S1b) as without it
fn test_a_small_fill_keeps_every_element_under_the_age_cut() {
	exe := build()
	mut red := []string{}
	for run in 0 .. 10 {
		cm := if run % 2 == 0 { '0' } else { '1' }
		cut := if run >= 8 { '0' } else { '1' }
		o :=
			os.execute('SITE=small VGC_YOUNG=1 VGC_CM=${cm} VGC_YOUNG_AGE_CUT=${cut} ${os.quoted_path(exe)}')
		if o.exit_code != 0 || !o.output.contains(' bad=0') || num(o.output, 'minors') < 20 {
			red << 'run ${run} cm=${cm} cut=${cut}: rc=${o.exit_code} ${o.output.trim_space()}'
		}
		if run == 0 || run == 8 {
			println('small ${o.output.trim_space()}')
		}
	}
	assert red.len == 0, red.join('\n')
}

fn testsuite_end() {
	os.rm(exe_path()) or {}
}
