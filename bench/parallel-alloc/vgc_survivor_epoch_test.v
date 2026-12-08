// vgc_survivor_epoch_test.v — the SURVIVOR epoch (cx-core-code#392 K3): when
// marked - permanent has stood within 10 % for 16 fulls (>= 1 MB, marked under
// 32 MB), the collector snapshots and promotes 16 collections later what is
// still marked, if it is at most a quarter of the permanent set. Today a
// stable set born after the start-up epoch is traced by every collection (the
// kit walker row's drain: ~1.8 MB of 1.96 MB a cycle).
//
// permanent/survivor.v: an 8 MB start-up epoch, then 1.5 MB of records born
// after it, one full a step; `traced_kb` is marked - permanent of each full.
//
// Run: ./v -gc e -cc cc test bench/parallel-alloc/vgc_survivor_epoch_test.v
module main

import os

fn build(extra string) string {
	src := os.join_path(@DIR, 'permanent', 'survivor.v')
	exe := os.join_path(os.vtmp_dir(),
		'vgc_survivor_${os.getpid()}${extra.replace(' ', '_').replace('-', '')}')
	r :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -cc cc -enable-globals ${extra} -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, r.output
	return exe
}

struct Run {
	out    string
	traced []u64
	done   string
}

fn run(exe string, env string) Run {
	r := os.execute('${env} VGC_GCTRACE=1 ${os.quoted_path(exe)}')
	assert r.exit_code == 0, '${env}: ${r.output#[-3000..]}'
	mut traced := []u64{}
	mut done := ''
	for l in r.output.split_into_lines() {
		if l.starts_with('step=') {
			traced << l.all_after(' traced_kb=').all_before(' ').u64()
		} else if l.starts_with('done ') {
			done = l
		}
	}
	assert done.contains(' bad=0 ') && done.contains(' missed=0'), '${env}: ${r.output#[-3000..]}'
	return Run{
		out:    r.output
		traced: traced
		done:   done
	}
}

fn field(l string, k string) u64 {
	return l.all_after(' ${k}=').all_before(' ').u64()
}

fn span_max(xs []u64, from int, to int) u64 {
	mut m := u64(0)
	for x in xs[from..to] {
		if x > m {
			m = x
		}
	}
	return m
}

fn span_min(xs []u64, from int, to int) u64 {
	mut m := u64(1) << 62
	for x in xs[from..to] {
		if x < m {
			m = x
		}
	}
	return m
}

// (a) a stable 1.5 MB set born after the epoch: one survivor epoch, promoted
// by step 40, then a full traces <= 200 KB (the young records stored into
// promoted ones from step 70 included, read back intact). RED under
// VGC_SURVIVOR_EPOCH=0: >= 1,400 KB every full to the end.
fn test_a_a_stable_set_is_promoted_once() {
	exe := build('')
	defer {
		os.rm(exe) or {}
	}
	k3 := run(exe, 'VGC_CM=0')
	assert k3.traced.len == 110
	assert field(k3.done, 'epochs') == 1, k3.done
	assert field(k3.done, 'promoted_kb') >= 1300, k3.done
	mx := span_max(k3.traced, 40, 110)
	assert mx <= 200, 'K3: a full traced ${mx} KB after the epoch (<= 200)'
	assert k3.out.contains('survivor epoch promote '), k3.out#[-2000..]
	old := run(exe, 'VGC_CM=0 VGC_SURVIVOR_EPOCH=0')
	assert field(old.done, 'epochs') == 0, old.done
	mn := span_min(old.traced, 40, 110)
	assert mn >= 1400, 'VGC_SURVIVOR_EPOCH=0 traced ${mn} KB (>= 1,400: the RED)'
	println('survivor: traced after ${mx} KB / ${mn} KB, promoted ${field(k3.done, 'promoted_kb')} KB')
}

// (b) a window that turns over every 8 collections: none of its records lives
// 16, so none is promoted (the permanent set rises by at most its own
// long-lived array, not the 1,440 KB window)
fn test_b_a_turning_window_is_not_promoted() {
	exe := build('')
	defer {
		os.rm(exe) or {}
	}
	r := run(exe, 'VGC_CM=0 ARM=turn')
	rise := field(r.done, 'perm_kb') - field(r.done, 'perm0_kb')
	assert rise <= 300, 'the turning window raised the permanent set by ${rise} KB: ${r.done}'
	assert span_min(r.traced, 60, 110) >= 1000, 'the window left the trace: ${r.done}'
}

// (c) 40 MB marked: no epoch
fn test_c_a_heap_over_32_mb_takes_no_epoch() {
	exe := build('')
	defer {
		os.rm(exe) or {}
	}
	r := run(exe, 'VGC_CM=0 ARM=big STEPS=50')
	assert field(r.done, 'epochs') == 0, r.done
}

// (d) records freed explicitly inside the window and fresh ones allocated in
// their place: the fresh ones are born after the snapshot, none is promoted
fn test_d_freed_candidates_leave_the_epoch() {
	exe := build('')
	defer {
		os.rm(exe) or {}
	}
	r := run(exe, 'VGC_CM=0 ARM=free')
	rise := field(r.done, 'perm_kb') - field(r.done, 'perm0_kb')
	assert rise <= 300, 'fresh records were promoted: +${rise} KB: ${r.done}'
}

// (e) no verifier miss: every arm, the stop-the-world, concurrent and adaptive
// collectors
fn test_e_no_verifier_miss() {
	exe := build('-d vgc_cm_verify')
	defer {
		os.rm(exe) or {}
	}
	for arm in ['stable', 'turn', 'free'] {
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

// (f) the survivor epoch is one of the quiet epochs (RULING (DISPATCHER,
// DECIDE-1) 14:21 ET 12-08: the second of the two a process): with the cap at
// 0 (VGC_QUIET_EPOCH=0) none is taken
fn test_f_the_survivor_epoch_counts_against_the_quiet_cap() {
	exe := build('')
	defer {
		os.rm(exe) or {}
	}
	r := run(exe, 'VGC_CM=0 VGC_QUIET_EPOCH=0 STEPS=60')
	assert field(r.done, 'epochs') == 0, r.done
	assert span_min(r.traced, 40, 60) >= 1400, r.done
}
