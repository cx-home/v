// vgc_room_after_epoch_test.v — the room after a load's epoch (cx-home/cx-core-code#273
// P9, `-gc e`): permanent/room_after_epoch.v loads 96 MB of pointer-free columns (12 x
// 8 MB, as cx's table), promotes them with a second epoch and allocates a 32 MB burst.
// Switch off (today): the trigger after the promotion is the pacer's, a quarter above
// the marked set (cx's q21: marked 60 MB, goal 99 MB), under marked + 64 MB.
// VGC_ROOM_AFTER_EPOCH_MB=64: that trigger is at least the marked set + 64 MB, the burst
// runs with no collection inside, the room fires once and is not armed after, and the
// trigger after the next collection is the pacer's own (within 4 MB of the off arm's).
// A load that adds under 64 MB never arms it. Three runs per arm, VGC_CM=0 and 1.
// (A one-thread fixture is not paced as cx's 16 threads are, so the off arm's burst
// collecting inside itself is reported, not asserted.)
//
// Run: ./v -gc e -cc cc test bench/parallel-alloc/vgc_room_after_epoch_test.v
module main

import os

fn build_fixture() string {
	src := os.join_path(@DIR, 'permanent', 'room_after_epoch.v')
	exe := os.join_path(os.vtmp_dir(), 'vgc_room_after_epoch_${os.getpid()}')
	r :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -cc cc -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, r.output
	return exe
}

fn field(out string, name string) u64 {
	return out.all_after(' ${name}=').all_before(' ').trim_space().u64()
}

fn run(exe string, env string) string {
	r := os.execute('env ${env} ${os.quoted_path(exe)}')
	assert r.exit_code == 0, r.output
	line := r.output.split_into_lines().filter(it.starts_with('result '))
	assert line.len == 1, r.output
	println('${env}: ${line[0]}')
	return line[0]
}

fn test_the_room_after_a_load_epoch_keeps_the_burst_free_of_collections_once() {
	exe := build_fixture()
	defer {
		os.rm(exe) or {}
	}
	for cm in ['0', '1'] {
		for k in 0 .. 3 {
			off := run(exe, 'VGC_CM=${cm}')
			on := run(exe, 'VGC_CM=${cm} VGC_ROOM_AFTER_EPOCH_MB=64')
			// the load is promoted in both arms: 64 MB or more joins the generation
			assert field(off, 'perm_kb') >= 64 * 1024, 'run ${k}: ${off}'
			assert field(on, 'perm_kb') >= 64 * 1024, 'run ${k}: ${on}'
			// off: the pacer's own trigger, under the marked set + 64 MB; nothing fires
			assert field(off, 'fired') == 0, 'run ${k}: ${off}'
			assert field(off, 'trig_epoch_kb') < field(off, 'marked_kb') + 64 * 1024, 'run ${k}: ${off}'
			// on: the room is applied once, the burst runs clean, nothing stays armed
			assert field(on, 'trig_epoch_kb') >= field(on, 'marked_kb') + 64 * 1024, 'run ${k}: ${on}'
			assert field(on, 'inside') == 0, 'run ${k} CM=${cm}: ${on}'
			assert field(on, 'fired') == 1, 'run ${k}: ${on}'
			assert field(on, 'armed') == 0, 'run ${k}: ${on}'
			// one-shot: the trigger after the next collection is the pacer's own
			a := field(off, 'trig_next_kb')
			b := field(on, 'trig_next_kb')
			d := if a > b { a - b } else { b - a }
			assert d <= 4 * 1024, 'run ${k} CM=${cm}: trigger after the next collection ${b} KB with the room against ${a} KB without'
		}
	}
}

fn test_a_process_with_no_load_epoch_never_arms_the_room() {
	exe := build_fixture()
	defer {
		os.rm(exe) or {}
	}
	// a load of one 8 MB column: the epoch adds under 64 MB, so the room stays off
	small := run(exe, 'COLS=1 VGC_ROOM_AFTER_EPOCH_MB=64')
	assert field(small, 'fired') == 0, small
	assert field(small, 'armed') == 0, small
}
