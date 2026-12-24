// vgc_young_raw_block_test.v — https://github.com/cx-home/v/issues/121 S1c as narrowed
// (DESIGN-121 (4) ruling 3): a minor's age scan leaves an object of 2 KB or more out only
// when it is a buffer vlib/builtin allocated for an array or a map (vgc_buf_note). A 4 KB
// vcalloc block marked half-filled, its later pointer words written raw
// (young/raw_block.v), stays on the age note. Red arm (VGC_AGE_SKIP_UNFLAGGED=1, the rule
// before the narrowing): leaves are lost. Green: 0 lost in 20 of 20 runs an arm, fresh
// blocks and blocks in slots a flagged buffer left.
//
// Run: ./v -gc e -cc cc test bench/parallel-alloc/vgc_young_raw_block_test.v
module main

import os

const arms = ['raw', 'reuse']

fn exe_path() string {
	return os.join_path(os.vtmp_dir(), 'vgc_young_raw_block_${os.getpid()}')
}

fn build() string {
	src := os.join_path(@DIR, 'young', 'raw_block.v')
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

// the rule before the narrowing: the raw block is left out of the age note
fn test_a_raw_block_left_out_of_the_age_note_loses_leaves() {
	exe := build()
	o := os.execute('ARM=raw VGC_YOUNG=1 VGC_AGE_SKIP_UNFLAGGED=1 ${os.quoted_path(exe)}')
	println('red   ${o.output.trim_space()}')
	assert o.exit_code != 0 && num(o.output, 'bad') > 0, o.output
}

fn test_a_raw_block_keeps_every_leaf() {
	exe := build()
	mut red := []string{}
	for arm in arms {
		for run in 0 .. 20 {
			cm := if run % 2 == 0 { '0' } else { '1' }
			o := os.execute('ARM=${arm} VGC_YOUNG=1 VGC_CM=${cm} ${os.quoted_path(exe)}')
			if o.exit_code != 0 || !o.output.contains(' bad=0') {
				red << '${arm} run ${run} cm=${cm}: rc=${o.exit_code} ${o.output.trim_space()}'
			}
			if run == 0 {
				println('green ${o.output.trim_space()}')
				// minors ran inside the fills, and the reuse arm did flag buffers
				assert num(o.output, 'minors') > 40, o.output
				if arm == 'reuse' {
					assert num(o.output, 'bufs_noted') >= 64, o.output
				}
			}
		}
	}
	assert red.len == 0, red.join('\n')
}
