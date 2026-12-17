// vgc_stack_refs_log_test.v — https://github.com/cx-home/v/issues/130: a stop
// reads the stacks' words once. The steps that act on what the stacks name —
// the deferred promotion's check at every full cycle, a promotion's exclusion,
// the young regime's note — used to walk every stack word again after the
// root scan (on a cx recursion of 16,000 levels: 8.35 M words, 264 M
// instructions a stop against the scan's 198 M). They read the root scan's
// log of the stacks' distinct arena words instead.
// permanent/perm_stack_refs.v stops at the bottom of a 20,000-frame recursion
// (a million stack words, each frame naming one remembered object) for a full
// cycle and for a promotion:
//   - the step reads at most 1 % of the stack's words, with no walk;
//   - with VGC_STACK_REFS_LOG=0 (the walk, as before) it reads every word, and
//     the remembered, excluded and promoted counts are the same — the log
//     changes what is read, not what is decided;
//   - a frame naming 20,000 distinct objects overflows the log, and that stop
//     walks the stacks;
//   - once no frame names the remembered objects the deferred check promotes
//     them;
//   - -d vgc_cm_verify walks the stacks after every step that read the log and
//     counts what the log did not give: refs_missed=0, and the verifier's
//     re-mark counts no miss;
//   - with a second thread's frames the only ones naming the remembered
//     objects (parked on a channel, or awake) they stay remembered, read from
//     the log, and the walk decides the same.
// Teeth: with the log's fill taken out of vgc_scan_stack_words (the root scan
// shades only), the default build reads kept=0 at depth and the verifier
// build refs_missed > 0.
//
// Run: ./v -gc e -cc cc test bench/parallel-alloc/vgc_stack_refs_log_test.v
module main

import os

fn build(extra string) string {
	src := os.join_path(@DIR, 'permanent', 'perm_stack_refs.v')
	exe := os.join_path(os.vtmp_dir(),
		'vgc_stack_refs_${os.getpid()}${extra.replace(' ', '_').replace('-', '')}')
	r :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -cc cc ${extra} -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, r.output
	return exe
}

fn field(out string, name string) u64 {
	return out.all_after(' ${name}=').all_before(' ').trim_space().u64()
}

fn run(exe string, env string) string {
	// X is an object of the first epoch's promotion: since
	// https://github.com/cx-home/v/issues/134 V2 the second promotion takes it
	// back (and remembers it) only under VGC_PERM_EXCL_OLD=1
	r := os.execute('VGC_PERM_EXCL_OLD=1 ${env} ${os.quoted_path(exe)}')
	assert r.exit_code == 0, '${env}: ${r.output}'
	out := ' ' + r.output.trim_space() + ' '
	println('${env}: ${out.trim_space()}')
	assert out.contains(' bad=0 '), '${env}: ${out}'
	assert out.contains(' missed=0 '), '${env}: ${out}'
	assert out.contains(' refs_missed=0 '), '${env}: ${out}'
	return out
}

fn check(exe string, young string) {
	for cm in ['VGC_CM=0', 'VGC_CM=1'] {
		env := '${cm} ${young}'.trim_space()
		on := run(exe, env)
		off := run(exe, '${env} VGC_STACK_REFS_LOG=0')
		words := field(on, 'words')
		assert words >= 640000, '${env}: the recursion is not on the stack: ${on}'
		// the log: at most 1 % of the stack's words, and no walk at depth
		assert field(on, 'read') * 100 <= words, '${env}: the deferred check read the stack: ${on}'
		assert field(on, 'pread') * 100 <= words, '${env}: the exclusion read the stack: ${on}'
		assert field(on, 'fall') == 0, '${env}: a deep stop walked the stacks: ${on}'
		assert field(on, 'logged') >= 1, '${env}: nothing logged: ${on}'
		// the walk reads every word
		assert field(off, 'read') >= words, '${env}: ${off}'
		assert field(off, 'pread') >= words, '${env}: ${off}'
		assert field(off, 'fall') >= 2, '${env}: ${off}'
		// the same decisions either way; X stays remembered while named
		for name in ['kept', 'excluded', 'kept_end', 'promoted', 'left'] {
			assert field(on, name) == field(off, name), '${env}: ${name} differs: ${on} / ${off}'
		}
		assert field(on, 'kept') >= 8, '${env}: X not remembered at depth: ${on}'
		assert field(on, 'excluded') >= 8, '${env}: X not excluded at depth: ${on}'
		assert field(on, 'promoted') >= 8, '${env}: X not promoted once unnamed: ${on}'
		// the wide frame overflows the log: that stop walks
		assert field(on, 'wfall') >= 1, '${env}: no walk with the wide frame: ${on}'
		assert field(on, 'wread') >= 20000, '${env}: ${on}'
	}
}

// a second thread's frames are the only ones naming the remembered objects
// (THREAD=1: parked on a channel, in a GC-safe region; THREAD=2: awake,
// suspended at each stop): they stay remembered through three full cycles,
// read from the log, and the walk decides the same
fn check_thread(exe string, young string) {
	for th in ['THREAD=1', 'THREAD=2'] {
		env := '${th} ${young}'.trim_space()
		on := run(exe, env)
		off := run(exe, '${env} VGC_STACK_REFS_LOG=0')
		assert field(on, 'tkept') >= 8, '${env}: the second thread\'s frames were not read: ${on}'
		assert field(on, 'tfall') == 0, '${env}: a stop walked the stacks: ${on}'
		assert field(off, 'tfall') >= 3, '${env}: ${off}'
		for name in ['tkept', 'tprom', 'promoted', 'left'] {
			assert field(on, name) == field(off, name), '${env}: ${name} differs: ${on} / ${off}'
		}
		assert field(on, 'promoted') >= 8, '${env}: X not promoted once unnamed: ${on}'
	}
}

fn test_the_steps_read_the_log_not_the_stack() {
	exe := build('')
	defer {
		os.rm(exe) or {}
	}
	check(exe, '')
	check_thread(exe, '')
}

fn test_the_young_note_reads_the_log() {
	exe := build('')
	defer {
		os.rm(exe) or {}
	}
	check(exe, 'VGC_YOUNG=1')
}

fn test_the_verifier_finds_nothing_past_the_log() {
	exe := build('-d vgc_cm_verify')
	defer {
		os.rm(exe) or {}
	}
	check(exe, '')
	check(exe, 'VGC_YOUNG=1')
	check_thread(exe, '')
	check_thread(exe, 'VGC_YOUNG=1')
}
