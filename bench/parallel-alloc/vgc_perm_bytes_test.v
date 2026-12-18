// vgc_perm_bytes_test.v — the permanent byte count (vgc_last_full_probe's
// third value, vgc_perm_bytes) holds every permanent byte once after any
// promotion (https://github.com/cx-home/v/issues/138). Red before the fix: a
// vgc_set_permanent epoch after born-permanent objects dropped every born
// byte from the count (arm born_epoch read 1,399 KB for 2,423 KB permanent),
// which feeds the survivor-epoch decision, the named cap and the embedder's
// "traced = marked less permanent" reads (cx's module_def_build_epoch_test).
//
// permanent/perm_bytes.v: 1 MB of 64 B objects and 1 MB of 256 B objects.
//
// Run: ./v -gc e -cc cc test bench/parallel-alloc/vgc_perm_bytes_test.v
module main

import os

fn build() string {
	src := os.join_path(@DIR, 'permanent', 'perm_bytes.v')
	exe := os.join_path(os.vtmp_dir(), 'vgc_perm_bytes_${os.getpid()}')
	r :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -cc cc -enable-globals -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, r.output
	return exe
}

struct Row {
	born   u64
	p0     u64
	p1     u64
	p2     u64
	marked u64
	out    string
}

fn run(exe string, arm string, env string) Row {
	r := os.execute('${env} ${os.quoted_path(exe)} ${arm}')
	assert r.exit_code == 0, '${env} ${arm}: ${r.output#[-3000..]}'
	mut row := Row{
		out: r.output
	}
	for l in r.output.split_into_lines() {
		if l.starts_with('row ') {
			p := l.all_after(' perm_kb=').all_before(' ').split('->')
			assert p.len == 3, l
			row = Row{
				...row
				born:   l.all_after(' born_kb=').all_before(' ').u64()
				p0:     p[0].u64()
				p1:     p[1].u64()
				p2:     p[2].u64()
				marked: l.all_after(' marked_kb=').all_before(' ').u64()
			}
		}
	}
	eprintln('PERM BYTES ${arm} ${env}: born ${row.born} KB perm ${row.p0} -> ${row.p1} -> ${row.p2} KB marked ${row.marked} KB')
	return row
}

fn test_a_born_bytes_stay_counted_after_an_epoch() {
	exe := build()
	defer {
		os.rm(exe) or {}
	}
	r := run(exe, 'born_epoch', '')
	assert r.born >= 1000, r.out
	assert r.p1 >= r.born, r.out
	// the epoch promoted the 1 MB of young objects: the count grows by them
	// and keeps the born megabyte
	assert r.p2 >= r.p1 + 900, 'the count after the epoch lost the born bytes: ${r.out}'
	assert r.p2 <= r.marked, r.out
}

fn test_b_an_earlier_epochs_bytes_stay_counted() {
	exe := build()
	defer {
		os.rm(exe) or {}
	}
	r := run(exe, 'two_epochs', '')
	assert r.p1 >= r.p0 + 900, r.out
	assert r.p2 >= r.p1 + 900, r.out
	assert r.p2 <= r.marked, r.out
}

fn test_c_born_bytes_are_counted_once_without_an_epoch() {
	exe := build()
	defer {
		os.rm(exe) or {}
	}
	for env in ['', 'VGC_PERM_CYCLE=2'] {
		r := run(exe, 'born_only', env)
		assert r.born >= 1000, r.out
		// once: the born megabyte and nothing twice
		assert r.p1 >= r.p0 + r.born && r.p1 <= r.p0 + r.born + 64, '${env}: ${r.out}'
		assert r.p2 == r.p1, '${env}: ${r.out}'
		assert r.p2 <= r.marked, '${env}: ${r.out}'
		e := run(exe, 'born_epoch', env)
		assert e.p2 >= e.p1 + 900 && e.p2 <= e.marked, '${env}: ${e.out}'
	}
}
