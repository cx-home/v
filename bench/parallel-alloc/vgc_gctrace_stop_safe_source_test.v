// vgc_gctrace_stop_safe_source_test.v — https://github.com/cx-home/v/issues/117: the collector's
// cycle code (vlib/builtin/vgc_gc_d_vgc.c.v) writes its trace lines through its own writer
// (vgc__ws / vgc__wdec: write(2), no lock), never libc's formatted output. Its trace lines are
// written while the world is stopped, and fprintf / dprintf / printf take libc's locale lock
// (localeconv_l); a mutator stopped inside snprintf holds that lock and the collector waits on it
// for good (cx-home/v#62). cx-core-code#392 M0 put three dprintf lines (drain / ptr / instr) back
// under the stop and vgc_gctrace_stop_safe_test hung at its 60 s deadline (v#117: the collector in
// dprintf -> localeconv_l -> os_unfair_lock, seven workers in snprintf -> localeconv_l). The
// runtime test catches only the lines its fixture reaches; this one reads every site.
//
// The one exception: the -d vgc_own_stats diagnostic (a debug build's own line).
//
// Run: ./v test bench/parallel-alloc/vgc_gctrace_stop_safe_source_test.v
module main

import os

fn test_the_cycle_code_writes_no_libc_formatted_output() {
	path := os.join_path(@VEXEROOT, 'vlib', 'builtin', 'vgc_gc_d_vgc.c.v')
	lines := os.read_lines(path) or { panic(err) }
	mut bad := []string{}
	for i, l in lines {
		t := l.trim_space()
		if t.starts_with('//') {
			continue
		}
		if !(t.contains('C.fprintf(') || t.contains('C.dprintf(') || t.contains('C.printf(')) {
			continue
		}
		mut own_stats := false
		for k in 1 .. 4 {
			if i - k >= 0 && lines[i - k].contains('\$if vgc_own_stats') {
				own_stats = true
			}
		}
		if !own_stats {
			bad << '${i + 1}: ${t#[..120]}'
		}
	}
	assert bad.len == 0, 'libc formatted output in the collector cycle code (a stop-time trace line must go through vgc__ws / vgc__wdec):\n${bad.join('\n')}'
}
