// vgc_perm_cost_test.v — https://github.com/cx-home/v/issues/124: a
// collection's cost follows the bytes that can die, not the permanent bytes.
// permanent/perm_cost.v builds MB megabytes of linked records, makes them
// permanent (vgc_set_permanent + the promotion cycle), then runs rounds of
// ~300 KB of short-lived records, each round ending with a collection. The
// collector's own work for a cycle — the VGC_GCTRACE=2 `instr` line, every
// phase summed — read at MB=10 and MB=20 (the permanent bytes doubled, the
// dying bytes the same) must be within 10 % (DESIGN-402 slice 1's test:
// https://github.com/cx-home/cx-core-code/issues/402#issuecomment-7637252464).
// On V main b0a9558f15 the 20 MB cycle read 1.32 x the 10 MB one at -O2: the
// clear's pre-mark, the permanent re-scan, the count and the sweep each walked
// every permanent span's bitmaps.
//
// The program is built at -O2 (cx's PROD_CFLAGS): the instruction counts of
// an unoptimised build weigh the per-span loops several times over. The
// counter is macOS's (proc_pid_rusage ri_instructions); elsewhere the trace
// prints 0 and the test only checks the records read back whole.
//
// Run: ./v -gc e -cc cc test bench/parallel-alloc/vgc_perm_cost_test.v
module main

import os

fn build(extra string) string {
	src := os.join_path(@DIR, 'permanent', 'perm_cost.v')
	exe := os.join_path(os.vtmp_dir(),
		'vgc_perm_cost_${os.getpid()}${extra.replace(' ', '_').replace('-', '')}')
	r :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -cc cc -cflags "-O2 -fwrapv" ${extra} -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, r.output
	return exe
}

// the median, over the cycles after the promotion's two, of the instr line's
// phases summed
fn cycle_instr(exe string, mb int) u64 {
	r := os.execute('MB=${mb} ROUNDS=40 VGC_GCTRACE=2 ${os.quoted_path(exe)}')
	assert r.exit_code == 0, 'MB=${mb}: ${r.output}'
	assert r.output.contains(' bad=0'), 'MB=${mb}: ${r.output}'
	mut tot := []u64{}
	for line in r.output.split_into_lines() {
		if !line.contains('] instr clear=') {
			continue
		}
		mut sum := u64(0)
		for f in line.all_after('] instr ').replace('(', '').replace(')', '').split(' ') {
			k := f.all_before('=')
			// the mark's parts (rootshade, rescan, pmark, drain) are inside mark=
			if k in ['clear', 'susp', 'data', 'stacks', 'mark', 'count', 'sweep', 'end'] {
				sum += f.all_after('=').u64()
			}
		}
		tot << sum
	}
	assert tot.len > 20, 'MB=${mb}: ${tot.len} instr lines'
	mut last := tot[tot.len - 30..].clone()
	last.sort()
	return last[last.len / 2]
}

fn test_a_cycle_costs_the_same_at_twice_the_permanent_bytes() {
	exe := build('')
	defer {
		os.rm(exe) or {}
	}
	a := cycle_instr(exe, 10)
	b := cycle_instr(exe, 20)
	println('perm_cost: cycle instr MB=10 ${a} MB=20 ${b} ratio ${f64(b) / f64(a):.3f}')
	if a == 0 {
		eprintln('no instruction counter on this platform: the read-back checks only')
		return
	}
	assert f64(b) <= f64(a) * 1.10, 'a cycle at 20 MB permanent ${b} instr vs ${a} at 10 MB (bar: within 10 %)'
}

// the verifier's full re-mark from zero counts no miss with the settled
// spans' skips in (https://github.com/cx-home/v/issues/124's soundness)
fn test_the_verifier_counts_no_miss() {
	exe := build('-d vgc_cm_verify')
	defer {
		os.rm(exe) or {}
	}
	for env in ['', 'VGC_CM=1 ', 'VGC_CM=2 '] {
		r := os.execute('${env}MB=4 ROUNDS=30 VGC_GCTRACE=2 ${os.quoted_path(exe)}')
		assert r.exit_code == 0, '${env}: ${r.output}'
		assert r.output.contains(' bad=0'), '${env}: ${r.output}'
		lines := r.output.split_into_lines().filter(it.contains('] perm spans='))
		assert lines.len > 0, '${env}: ${r.output}'
		for l in lines {
			assert l.contains(' missed=0 '), '${env}: ${l}'
		}
	}
}

// the median, over the last 30 cycles, of one field of the instr line
fn instr_field(exe string, mb int, key string) u64 {
	r := os.execute('MB=${mb} ROUNDS=40 VGC_GCTRACE=2 ${os.quoted_path(exe)}')
	assert r.exit_code == 0, 'MB=${mb}: ${r.output}'
	assert r.output.contains(' bad=0'), 'MB=${mb}: ${r.output}'
	mut vals := []u64{}
	for line in r.output.split_into_lines() {
		if !line.contains('] instr clear=') {
			continue
		}
		for f in line.all_after('] instr ').replace('(', '').replace(')', '').split(' ') {
			if f.all_before('=') == key {
				vals << f.all_after('=').u64()
			}
		}
	}
	assert vals.len > 20, 'MB=${mb}: ${vals.len} ${key}= fields'
	mut last := vals[vals.len - 30..].clone()
	last.sort()
	return last[last.len / 2]
}

// DESIGN-402 slice 1 items 1 and 2: the part of a collection no heap size moves.
// On a 2 MB heap at -O2 (macOS arm64, 2bb3cc639e) the data-root scan read 340k
// instructions — about 200 KB of the 222 KB it scanned were the collector's own pool
// lists, tallies and meters (vgc_pool_kind_*, vgc_large_*demand, vgc_own_*,
// vgc_mtr_*: integers and span-descriptor addresses, never a heap reference) —
// and the cycle end read 450k, of which all but ~30k was the VGC_GCTRACE=2
// trace writing its own lines (walk_adapt, fixup_caches and the trigger cost
// ~7k between them, each instr stamp ~7.5k). After: the scan skips those
// tables (~74k) and end= stops where the trace starts (trace= carries the rest).
fn test_the_fixed_part_reads_no_collector_table_and_no_trace() {
	exe := build('')
	defer {
		os.rm(exe) or {}
	}
	data := instr_field(exe, 2, 'data')
	end := instr_field(exe, 2, 'end')
	println('perm_cost: MB=2 data=${data} end=${end}')
	if data == 0 {
		eprintln('no instruction counter on this platform: the read-back checks only')
		return
	}
	assert data <= 150_000, 'the data-root scan ${data} instr on a 2 MB heap (bar 150k: the collector tables skipped)'
	assert end <= 100_000, 'the cycle end ${end} instr on a 2 MB heap (bar 100k: the trace counted apart)'
}
