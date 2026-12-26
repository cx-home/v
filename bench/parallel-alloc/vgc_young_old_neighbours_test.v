// vgc_young_old_neighbours_test.v — https://github.com/cx-home/v/issues/155 slice 1: what a minor
// cycle reads of the old objects follows what was stored into, not the old heap (`-gc e`; the doc
// at vgc_minor_cards in vlib/builtin/vgc_gc_d_vgc.c.v). young/old_neighbours.v: ten stores into
// 20,000 old records that lie beside young ones. young/server_shape.v: threads that allocate much
// and keep little. The bound is the design's: old objects read whole <= 4 x (objects stored into +
// survivors). Before: 20,012 read for ten stores, and a permanent span's objects all read
// (10,512) when one granule of it was set.
//
// Run: ./v -gc e -cc cc -enable-globals test bench/parallel-alloc/vgc_young_old_neighbours_test.v
module main

import os

fn build(name string, extra string) string {
	src := os.join_path(@DIR, name)
	exe := os.join_path(os.vtmp_dir(),
		'vgc_nb_${os.getpid()}_${os.file_name(name).all_before('.')}${extra.replace(' ', '_').replace('-', '')}')
	r :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -cc cc -enable-globals ${extra} -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, r.output
	return exe
}

const young = 'VGC_YOUNG=1 VGC_YOUNG_LIVE_MB=0 VGC_GCTRACE=2'

// field is the number after `name=` on the last line of out that holds mark
fn field(out string, mark string, name string) int {
	lines := out.split_into_lines().filter(it.contains(mark))
	assert lines.len > 0, 'no ${mark} in:\n${out}'
	assert lines.last().contains(' ${name}='), '${name} in: ${lines.last()}'
	return lines.last().all_after(' ${name}=').int()
}

fn test_a_minor_reads_the_old_objects_stored_into_not_their_neighbours() {
	exe := build('young/old_neighbours.v', '')
	defer {
		os.rm(exe) or {}
	}
	r := os.execute('${young} ${os.quoted_path(exe)}')
	assert r.exit_code == 0, r.output
	assert r.output.contains('done bad=0 minors=1 '), r.output
	stores := field(r.output, 'done bad=', 'stores')
	survivors := field(r.output, '] drain objs=', 'objs')
	objs := field(r.output, '] minor ', 'old_objs')
	assert objs >= stores, 'a record stored into was not read: ${objs}\n${r.output}'
	assert objs <= 4 * (stores + survivors), '${objs} old objects read for ${stores} stores and ${survivors} survivors:\n${r.output}'
}

fn test_a_minor_reads_a_permanent_span_the_same_way() {
	exe := build('young/old_neighbours.v', '')
	defer {
		os.rm(exe) or {}
	}
	r := os.execute('PERM=1 ${young} ${os.quoted_path(exe)}')
	assert r.exit_code == 0, r.output
	assert r.output.contains('done bad=0 minors=1 '), r.output
	stores := field(r.output, 'done bad=', 'stores')
	survivors := field(r.output, '] drain objs=', 'objs')
	objs := field(r.output, '] perm spans=', 'dirty_objs') + field(r.output, '] minor ', 'old_objs')
	assert objs >= stores, 'a record stored into was not read: ${objs}\n${r.output}'
	assert objs <= 4 * (stores + survivors), '${objs} old objects read for ${stores} stores and ${survivors} survivors:\n${r.output}'
}

fn test_a_push_or_an_insert_does_not_read_the_whole_old_buffer() {
	exe := build('young/old_neighbours.v', '')
	defer {
		os.rm(exe) or {}
	}
	r0 := os.execute('${young} ${os.quoted_path(exe)}')
	r1 := os.execute('BIG=200000 ${young} ${os.quoted_path(exe)}')
	assert r0.exit_code == 0 && r1.exit_code == 0, r1.output
	assert r1.output.contains('done bad=0 minors=1 '), r1.output
	// the list is 1.6 MB; before, one push had the next minor read it all
	kb0 := field(r0.output, '] cards ', 'KB')
	kb1 := field(r1.output, '] cards ', 'KB')
	assert kb1 <= kb0 + 100, 'two pushes into a list of 1,600 KB: ${kb1} KB read against ${kb0} without'
	// and a map of 290,000: its key and value buffers hold 298,932 entries, 7,006 KB
	r2 := os.execute('MAP=1 BIG=290000 ${young} ${os.quoted_path(exe)}')
	assert r2.exit_code == 0, r2.output
	assert r2.output.contains('done bad=0 minors=1 '), r2.output
	kb2 := field(r2.output, '] cards ', 'KB')
	assert kb2 <= kb0 + 400, 'one insert into a map of 290,000: ${kb2} KB read against ${kb0} without'
	println('KB read: ${kb0} without, ${kb1} two pushes into a list of 1,600 KB, ${kb2} an insert into a map of 7,006 KB')
}

fn test_the_verifier_counts_no_miss() {
	nb := build('young/old_neighbours.v', '-d vgc_cm_verify')
	sv := build('young/server_shape.v', '-d vgc_cm_verify')
	defer {
		os.rm(nb) or {}
		os.rm(sv) or {}
	}
	for cmd in ['${young} ${os.quoted_path(nb)}', 'PERM=1 ${young} ${os.quoted_path(nb)}',
		'MAP=1 BIG=200000 ${young} ${os.quoted_path(nb)}',
		'BIG=200000 PERM=1 ${young} ${os.quoted_path(nb)}',
		'T=4 REQS=1500 ${young} ${os.quoted_path(sv)}',
		'T=31 REQS=1500 ${young} ${os.quoted_path(sv)}'] {
		r := os.execute(cmd)
		assert r.exit_code == 0, '${cmd}: ${r.output}'
		assert r.output.contains(' bad=0 '), '${cmd}: ${r.output}'
		lines := r.output.split_into_lines().filter(it.contains('] minor '))
		assert lines.len > 0, '${cmd}: no minor cycle'
		for l in lines {
			assert l.contains(' missed=0'), '${cmd}: ${l}'
		}
	}
}

// a stop finds a thread inside its allocation, the object marked at birth and not yet in the
// birth list: it is old, on no list, and its slot holds the last tenant's words. -d
// vgc_young_born_gap holds births there. Without the read of the threads' last births 7 of 8 runs
// counted 21 to 144 missed objects
fn test_a_birth_in_flight_at_a_stop_is_read() {
	exe := build('young/server_shape.v', '-d vgc_cm_verify -d vgc_young_born_gap')
	defer {
		os.rm(exe) or {}
	}
	for _ in 0 .. 3 {
		r := os.execute('T=31 REQS=3000 ${young} ${os.quoted_path(exe)}')
		assert r.exit_code == 0 && r.output.contains(' bad=0 '), r.output#[-400..]
		minors := r.output.split_into_lines().filter(it.contains('] minor '))
		assert minors.len > 20, r.output#[-400..]
		for l in minors {
			assert l.contains(' missed=0'), l
		}
	}
}

fn test_a_servers_minors_read_about_what_survived() {
	exe := build('young/server_shape.v', '')
	defer {
		os.rm(exe) or {}
	}
	for t in [4, 31] {
		r := os.execute('T=${t} REQS=3000 ${young} ${os.quoted_path(exe)}')
		assert r.exit_code == 0, r.output
		assert r.output.contains(' bad=0 '), r.output.all_after_last('done ')
		mut objs := u64(0)
		mut survivors := u64(0)
		mut minors := u64(0)
		mut drained := u64(0)
		for l in r.output.split_into_lines() {
			if l.contains('] drain objs=') {
				drained = l.all_after('objs=').u64()
			} else if l.contains('] minor ') {
				objs += l.all_after('old_objs=').u64()
				survivors += drained
				minors++
			}
		}
		assert minors > 20, 'T=${t}: ${minors} minor cycles'
		assert objs <= 4 * survivors, 'T=${t}: ${objs / minors} old objects read a minor for ${survivors / minors} survivors'
		println('T=${t} minors=${minors} old_objs=${objs / minors} survivors=${survivors / minors} a minor')
	}
}
