// vgc_free_epoch_drop_test.v — a free beside the end of an epoch
// (https://github.com/cx-home/v/issues/128).
//
// vgc_free clears the freed slot's bit in the span's candidate row through
// span.perm_cand. The rows of every span live in one slab, and the end of an
// epoch (vgc_perm_cand_drop) handed that slab back to the OS: a thread that
// had read span.perm_cand cleared its bit in unmapped memory (SIGSEGV on the
// loader thread of two cx merge gates, 12-13). Two ways in, an arm each:
//   A  the drop runs on a thread that calls vgc_set_permanent() while another
//      thread frees (no stop)
//   B  the drop runs at a collector stop: the freeing thread is suspended at
//      any instruction (mach thread_suspend, a signal on Linux), also between
//      the read of the row and the clear, and resumes on the unmapped row
//   C  control: no frees
//   D  A with a third thread collecting: the unstopped vgc_set_permanent and
//      the promotion's drop interleave; the fixture then audits every span's
//      row (vgc_perm_cand_audit: none outside the live epoch's slab). A probe
//      of the slab's two writers — 0 of 100 bad on the fix, so no further
//      change was cut for it
// free_epoch_drop/drop.v is the fixture; every run is its own process and a
// run that does not exit 0 is a fault. Red before the fix (dev2, macOS arm64,
// 28 cpus: A 19 of 20 processes of 2 s, B 8 of 10 of 3 s, C 0 of 20).
//
// VGC_FREE_EPOCH_N: processes an arm (20; the issue's bar reads 200).
// VGC_FREE_EPOCH_SECS: seconds a process (1).
//
// Run: ./v -gc e test bench/parallel-alloc/vgc_free_epoch_drop_test.v
module main

import os

fn build_fixture() string {
	src := os.join_path(@DIR, 'free_epoch_drop', 'drop.v')
	exe := os.join_path(os.vtmp_dir(), 'vgc_free_epoch_drop_${os.getpid()}')
	r :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -enable-globals -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, r.output
	return exe
}

fn faults(exe string, arm string) int {
	n := (os.getenv_opt('VGC_FREE_EPOCH_N') or { '20' }).int()
	secs := os.getenv_opt('VGC_FREE_EPOCH_SECS') or { '1' }
	mut bad := 0
	mut first := ''
	for _ in 0 .. n {
		r := os.execute('${os.quoted_path(exe)} ${arm} ${secs}')
		if r.exit_code != 0 || !r.output.contains('arm ${arm} ok') {
			bad++
			if first == '' {
				first = 'exit ${r.exit_code}: ${r.output.trim_space()}'
			}
		}
	}
	println('arm ${arm}: ${bad} of ${n} processes faulted (${secs} s each) ${first}')
	return bad
}

fn test_a_free_beside_the_end_of_an_epoch_never_faults() {
	exe := build_fixture()
	defer {
		os.rm(exe) or {}
	}
	c := faults(exe, 'C')
	a := faults(exe, 'A')
	b := faults(exe, 'B')
	d := faults(exe, 'D')
	assert c == 0, 'control: ${c} processes faulted with no frees'
	assert a == 0, 'arm A: ${a} processes faulted (the drop with no stop)'
	assert b == 0, 'arm B: ${b} processes faulted (the drop at a collector stop)'
	assert d == 0, 'arm D: ${d} processes faulted or named a row outside the epoch (both writers at once)'
}
