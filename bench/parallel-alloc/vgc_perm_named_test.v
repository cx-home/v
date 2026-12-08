// vgc_perm_named_test.v — NAMED PERMANENT (cx-core-code#392 K2): a deferred
// candidate (cx-home/v#115) that a stack word names at 8 consecutive deferred
// passes is promoted and kept on a short list that every stop scans whole
// while a word names it. Without it, a buffer a frame holds for good stays
// young: every permanent object pointing at it is a young_bits holder
// re-scanned whole each cycle, and the drain traces the buffer each cycle (the
// kit walker row: 6.4 k holders, 2 MB a cycle, from three such objects).
//
// permanent/perm_named.v: a 100,000-pointer buffer held by a local across an
// epoch, 20,000 permanent nodes pointing at it, raw (no-barrier) stores of a
// fresh leaf into it every cycle once it is a named permanent, read back by
// tag. The holders are the program's `holders=`; the drain's KB the
// VGC_GCTRACE=2 drain line's `KB=`.
//
// Run: ./v -gc e -cc cc test bench/parallel-alloc/vgc_perm_named_test.v
module main

import os

fn build(extra string) string {
	src := os.join_path(@DIR, 'permanent', 'perm_named.v')
	exe := os.join_path(os.vtmp_dir(),
		'vgc_perm_named_${os.getpid()}${extra.replace(' ', '_').replace('-', '')}')
	r :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -cc cc -enable-globals ${extra} -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, r.output
	return exe
}

struct Cyc {
	holders  u64
	named    u64
	named_kb u64
}

struct Run {
	out   string
	cycs  []Cyc
	drain []u64 // the drain's KB a collection, in order
}

fn run(exe string, env string) Run {
	r := os.execute('${env} VGC_GCTRACE=2 ${os.quoted_path(exe)}')
	assert r.exit_code == 0, '${env}: ${r.output#[-3000..]}'
	mut cycs := []Cyc{}
	mut drain := []u64{}
	for l in r.output.split_into_lines() {
		if l.starts_with('cyc=') {
			cycs << Cyc{
				holders:  l.all_after(' holders=').all_before(' ').u64()
				named:    l.all_after(' named=').all_before(' ').u64()
				named_kb: l.all_after(' named_kb=').u64()
			}
		} else if l.contains('] drain objs=') {
			drain << l.all_after(' KB=').all_before(' ').u64()
		}
	}
	return Run{
		out:   r.output
		cycs:  cycs
		drain: drain
	}
}

fn max_holders(r Run, from int, to int) u64 {
	mut m := u64(0)
	for c in r.cycs[from..to] {
		if c.holders > m {
			m = c.holders
		}
	}
	return m
}

fn min_drain_tail(r Run) u64 {
	// the collections of the held phase's second half (the drain lines run
	// ahead of the cyc lines by the start-up collections)
	n := r.drain.len
	mut m := u64(1) << 62
	for k in n - 26 .. n - 8 {
		if r.drain[k] < m {
			m = r.drain[k]
		}
	}
	return m
}

fn max_drain_tail(r Run) u64 {
	n := r.drain.len
	mut m := u64(0)
	for k in n - 26 .. n - 8 {
		if r.drain[k] > m {
			m = r.drain[k]
		}
	}
	return m
}

// (a) the held buffer: after 8 passes it is a named permanent — the holders
// go, it leaves the drain, the list holds it, every raw store into it is
// found; when its frame returns it leaves the list. VGC_PERM_NAMED=0 reads
// today's numbers (the RED).
fn test_a_buffer_named_for_good_becomes_a_named_permanent() {
	exe := build('')
	defer {
		os.rm(exe) or {}
	}
	k2 := run(exe, 'VGC_CM=0')
	assert k2.out.contains('done arm=hold bad=0 '), k2.out#[-1500..]
	assert k2.cycs.len == 46, k2.out#[-1500..]
	h := max_holders(k2, 10, 40)
	assert h <= 200, 'K2: ${h} holders a cycle with the buffer named (<= 200)'
	assert k2.cycs[39].named_kb >= 781, 'K2: the list holds ${k2.cycs[39].named_kb} KB (>= the 781 KB buffer)'
	d := max_drain_tail(k2)
	assert d <= 100, 'K2: the drain read ${d} KB a cycle (<= 100: the buffer left it)'
	assert k2.cycs[45].named_kb < 100, 'K2: ${k2.cycs[45].named_kb} KB still listed after the frame returned'
	assert k2.cycs[45].holders <= 200, k2.out#[-1500..]
	old := run(exe, 'VGC_CM=0 VGC_PERM_NAMED=0')
	assert old.out.contains('done arm=hold bad=0 '), old.out#[-1500..]
	oh := max_holders(old, 10, 40)
	assert oh >= 20000, 'VGC_PERM_NAMED=0: ${oh} holders (>= 20,000: the RED)'
	od := min_drain_tail(old)
	assert od >= 781, 'VGC_PERM_NAMED=0: the drain read ${od} KB (>= 781: the RED)'
	assert old.cycs[39].named == 0
	println('named: holders ${h} / ${oh}, drain ${d} / ${od} KB, listed ${k2.cycs[39].named_kb} KB, after return ${k2.cycs[45].named_kb} KB')
}

// (b) an entry freed explicitly while listed leaves the list; its slot's next
// occupants are young and survive while held
fn test_b_a_freed_named_permanent_leaves_the_list() {
	exe := build('')
	defer {
		os.rm(exe) or {}
	}
	r := run(exe, 'VGC_CM=0 ARM=free')
	assert r.out.contains('done arm=free bad=0 '), r.out#[-1500..]
	before := r.out.all_after('named_before=').all_before(' ').u64()
	after := r.out.all_after('named_after_free=').all_before('\n').u64()
	assert before >= 2 && after == before - 1, r.out#[-1500..]
}

// (c) no verifier miss, every arm, the stop-the-world, concurrent and adaptive
// collectors
fn test_c_no_verifier_miss() {
	exe := build('-d vgc_cm_verify')
	defer {
		os.rm(exe) or {}
	}
	for arm in ['hold', 'free'] {
		for cm in ['VGC_CM=0', 'VGC_CM=1', ''] {
			r := os.execute('${cm} ARM=${arm} VGC_GCTRACE=1 ${os.quoted_path(exe)}')
			assert r.exit_code == 0, '${cm} ${arm}: ${r.output#[-2000..]}'
			assert r.output.contains(' bad=0 ') && r.output.contains(' missed=0'), '${cm} ${arm}: ${r.output#[-2000..]}'
			for l in r.output.split_into_lines() {
				if l.contains(' missed=') && !l.contains(' missed=0') {
					assert false, '${cm} ${arm}: ${l}'
				}
			}
		}
	}
}

// (d) the teeth: built with the named list's scan off, the raw stores into the
// named buffer are lost
fn test_d_the_named_scan_is_what_finds_the_raw_stores() {
	exe := build('-d vgc_perm_named_noscan')
	defer {
		os.rm(exe) or {}
	}
	r := os.execute('VGC_CM=0 ${os.quoted_path(exe)}')
	bad := r.output.all_after(' bad=').all_before(' ').int()
	assert bad > 0, 'the scan off lost nothing: ${r.output#[-1500..]}'
	println('teeth: bad=${bad}')
}
