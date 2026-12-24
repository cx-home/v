// vtest build: !windows
// vgc_store_regimes_test.v — a pointer store through a base that is not a pure
// lvalue is recorded outside the young regime too
// (https://github.com/cx-home/v/issues/151): into a PERMANENT holder, and
// during a CONCURRENT MIDDLE. vgc_young_store_shapes_test reads the same
// shapes under VGC_YOUNG=1; this one reads the two regimes the issue left as
// 'not known'. The program is young/store_regimes.v:
//   perm   — the holders are promoted, each takes a fresh object through the
//            shape, two full collections run. A store with no gate sets no card
//            on the permanent object, no later cycle re-reads it, the object is
//            swept: 20,000 of 20,000 lost on V main 38b3c07766 with VGC_YOUNG=0
//            and with VGC_YOUNG=1 (call_index 0: array_set gates the buffer).
//   middle — another thread collects (VGC_CM=1) while the only reference to an
//            old object moves from the far end of a chain into a holder the
//            markers have passed. A store with no gate leaves the holder's span
//            clean, the termination re-scan skips it: 19,074 to 19,749 of
//            20,000 lost on V main, and -d vgc_cm_verify counts them missed.
// SHAPE=direct (a local reference, always gated) is the green control;
// SHAPE=raw (the store written as an integer: no emitter gates it) is the red
// one — it shows the arm can lose an object at all in this run.
//
// Run: ./v -gc e -cc cc test bench/parallel-alloc/vgc_store_regimes_test.v
module main

import os

const shapes = ['call', 'call_inner', 'call_index', 'call_map', 'index_call', 'map_str', 'last',
	'paren_deref', 'if', 'comptime', 'direct']

const middle_env = 'VGC_YOUNG=0 VGC_CM=1 BALLAST=4000000 PAUSE=2000 REGIME=middle'

fn build(defs string) string {
	src := os.join_path(@DIR, 'young', 'store_regimes.v')
	exe := os.join_path(os.vtmp_dir(),
		'vgc_store_regimes_${os.getpid()}${defs.replace(' ', '_').replace('-', '')}')
	r :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -cc cc ${defs} -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, r.output
	return exe
}

fn field(out string, name string) string {
	return out.all_after(' ${name}=').all_before(' ').trim_space()
}

fn row(exe string, env string) string {
	r := os.execute('${env} ${os.quoted_path(exe)} 2>/dev/null')
	lines := r.output.split_into_lines().filter(it.starts_with('regime='))
	assert lines.len == 1, '${env}: ${r.output}'
	return lines[0]
}

fn test_an_object_stored_into_a_permanent_holder_through_such_a_base_is_kept() {
	exe := build('')
	defer {
		os.rm(exe) or {}
	}
	for shape in shapes {
		for young in ['0', '1'] {
			env := 'VGC_YOUNG=${young} REGIME=perm SHAPE=${shape}'
			l := row(exe, env)
			println('${env}: ${l}')
			assert field(l, 'perm') == 'true', 'the holders were not promoted: ${env}: ${l}'
			assert field(l, 'bad') == '0', 'an object stored into a permanent holder was lost: ${env}: ${l}'
		}
	}
}

fn test_an_object_moved_into_a_scanned_holder_during_a_concurrent_middle_is_kept() {
	exe := build('')
	defer {
		os.rm(exe) or {}
	}
	// the teeth: the store no emitter gates loses objects in this arm (3 tries:
	// one run loses ~19,000 of 20,000 on a quiet box)
	mut lost := 0
	for _ in 0 .. 3 {
		l := row(exe, '${middle_env} SHAPE=raw')
		println('${middle_env} SHAPE=raw: ${l}')
		lost = field(l, 'bad').int()
		if lost > 0 {
			break
		}
	}
	assert lost > 0, 'the arm lost nothing through a store with no gate: it reads nothing'
	for shape in shapes {
		l := row(exe, '${middle_env} SHAPE=${shape}')
		println('${middle_env} SHAPE=${shape}: ${l}')
		assert field(l, 'cycles').int() > 0, 'no collection ran during the stores: ${l}'
		assert field(l, 'bad') == '0', 'an object moved during a concurrent middle was lost: ${l}'
	}
}

// -d vgc_cm_verify marks the heap again from zero at every termination and
// counts what the cycle's own mark missed
fn test_no_concurrent_cycle_misses_an_object_moved_through_such_a_base() {
	exe := build('-d vgc_cm_verify')
	defer {
		os.rm(exe) or {}
	}
	for shape in shapes {
		l := row(exe, '${middle_env} SHAPE=${shape}')
		println('verify ${middle_env} SHAPE=${shape}: ${l}')
		assert field(l, 'cycles').int() > 0, 'no collection ran during the stores: ${l}'
		assert field(l, 'missed') == '0', 'a concurrent cycle missed an object: ${l}'
		assert field(l, 'bad') == '0', l
	}
}

// https://github.com/cx-home/v/issues/149 slice S4: the stores that land in a
// sum-type variant's box (a smartcast name or field, an `as` cast) or behind an
// interface's field pointer, in the same two regimes. On bc824551a2 (no gate on
// the box yet) SHAPE=param loses 20,000 of 20,000 in a permanent box and 19,845
// during a concurrent middle. SHAPE=ifacecast is the control that was always gated.
const shapes_149 = ['ascast', 'ascast_local', 'param', 'ifis', 'nested', 'for', 'local', 'holder',
	'iface', 'ifacelocal', 'ifacecast']

fn test_an_object_stored_into_a_permanent_variant_box_or_interface_object_is_kept() {
	exe := build('')
	defer {
		os.rm(exe) or {}
	}
	for shape in shapes_149 {
		for young in ['0', '1'] {
			env := 'VGC_YOUNG=${young} REGIME=perm SHAPE=${shape}'
			l := row(exe, env)
			println('${env}: ${l}')
			assert field(l, 'perm') == 'true', 'the holders were not promoted: ${env}: ${l}'
			assert field(l, 'bad') == '0', 'an object stored into a permanent box was lost: ${env}: ${l}'
		}
	}
}

fn test_an_object_moved_into_a_variant_box_or_interface_object_during_a_concurrent_middle_is_kept() {
	exe := build('')
	defer {
		os.rm(exe) or {}
	}
	for shape in shapes_149 {
		l := row(exe, '${middle_env} SHAPE=${shape}')
		println('${middle_env} SHAPE=${shape}: ${l}')
		assert field(l, 'cycles').int() > 0, 'no collection ran during the stores: ${l}'
		assert field(l, 'bad') == '0', 'an object moved during a concurrent middle was lost: ${l}'
	}
}

fn test_no_concurrent_cycle_misses_an_object_moved_into_a_variant_box_or_interface_object() {
	exe := build('-d vgc_cm_verify')
	defer {
		os.rm(exe) or {}
	}
	for shape in shapes_149 {
		l := row(exe, '${middle_env} SHAPE=${shape}')
		println('verify ${middle_env} SHAPE=${shape}: ${l}')
		assert field(l, 'cycles').int() > 0, 'no collection ran during the stores: ${l}'
		assert field(l, 'missed') == '0', 'a concurrent cycle missed an object: ${l}'
		assert field(l, 'bad') == '0', l
	}
}
