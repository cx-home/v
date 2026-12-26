// vgc_young_stop_test.v — https://github.com/cx-home/v/issues/155 slice 5: a young stop does only
// young work, on every marker (`-gc e`). young/arm_shape.v is the server's heap. Two reads:
//   - the minor's two scans outside the drain (the old objects under a set card, the objects a
//     stack names) are shared by the markers: VGC_MINOR_PAR=0 is the collecting thread alone;
//   - the minor's count and sweep pass by the spans no thread took or freed in since the last stop:
//     VGC_MINOR_SKIP=0 reads every span in use.
//
// Run: ./v -gc e -cc cc test bench/parallel-alloc/vgc_young_stop_test.v
module main

import os

const young = 'VGC_YOUNG=1 VGC_YOUNG_LIVE_MB=0'

fn build(extra string) string {
	src := os.join_path(@DIR, 'young', 'arm_shape.v')
	exe := os.join_path(os.vtmp_dir(),
		'vgc_young_stop_${os.getpid()}${extra.replace(' ', '_').replace('-', '')}')
	r :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -cc cc -enable-globals ${extra} -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, r.output
	return exe
}

fn field(line string, name string) u64 {
	assert line.contains(' ${name}='), '${name} in: ${line}'
	return line.all_after(' ${name}=').all_before(' ').u64()
}

fn run(exe string, env string) string {
	r := os.execute('env ${young} ${env} ${os.quoted_path(exe)}')
	assert r.exit_code == 0, '${env}: ${r.output#[-2000..]}'
	lines := r.output.split_into_lines().filter(it.starts_with('done t='))
	assert lines.len == 1, '${env}: ${r.output#[-2000..]}'
	eprintln('STOP ${env}: ${lines[0]}')
	assert field(lines[0], 'bad') == 0, lines[0]
	assert field(lines[0], 'minors') >= 8, lines[0]
	return lines[0]
}

// VGC_MARK_PAR_MIN_US=0: every mark takes the configured markers, whatever the box's load
fn test_the_markers_share_a_minors_scans() {
	exe := build('')
	defer {
		os.rm(exe) or {}
	}
	env := 'VGC_MARK_WORKERS=6 VGC_MARK_PAR_MIN_US=0'
	alone := run(exe, '${env} VGC_MINOR_PAR=0')
	assert field(alone, 'scan_kb') > 0
	assert field(alone, 'scan_own_kb') == field(alone, 'scan_kb'), alone
	split := run(exe, env)
	own, all := field(split, 'scan_own_kb'), field(split, 'scan_kb')
	assert all > 0 && own * 100 <= all * 60, 'the collecting thread read ${own} of ${all} KB'
}

fn test_a_minor_counts_and_sweeps_the_spans_it_touched() {
	exe := build('')
	defer {
		os.rm(exe) or {}
	}
	// 60 MB of kept records and little allocated between two stops
	env := 'WARM_MB=60 REQS=3000'
	every := run(exe, '${env} VGC_MINOR_SKIP=0')
	n0 := field(every, 'minors')
	assert field(every, 'counted') / n0 * 10 >= field(every, 'in_use') * 7, every
	some := run(exe, env)
	n := field(some, 'minors')
	assert field(some, 'counted') / n * 2 <= field(some, 'in_use'), some
	assert field(some, 'swept') / n * 2 <= field(some, 'in_use'), some
}

// a minor's walks are not judged by the table's rate, but they count the back-off down as every
// cycle does: else a walker count halved once stays halved for as long as only minors run
fn test_a_minor_counts_the_walks_back_off_down() {
	exe := build('')
	defer {
		os.rm(exe) or {}
	}
	r := run(exe, 'WARM_MB=60 REQS=3000 HALVED=30 VGC_MARK_WORKERS=1')
	assert field(r, 'minors') >= 40, r
	assert field(r, 'backoff') == 0, r
}

// a full cycle whose parallel mark did not pay marks on fewer markers for the next 32 full cycles
// (vgc_mark_adapt). A minor's mark is planned from the minors' own work: that count is not its count.
// The MCP door at one client ran all 97 minors of a run on one marker (758 us a mark), and 64 of 96
// on four in another (287 us).
fn test_a_full_cycles_lost_probe_does_not_take_a_minors_markers() {
	exe := build('')
	defer {
		os.rm(exe) or {}
	}
	r := run(exe, 'WARM_MB=60 REQS=3000 MHALVED=100000 VGC_MARK_WORKERS=6 VGC_MARK_PAR_MIN_US=0')
	own, all := field(r, 'scan_own_kb'), field(r, 'scan_kb')
	assert all > 0, 'every minor marked on one marker: ${r}'
	assert own * 100 <= all * 60, 'the collecting thread read ${own} of ${all} KB'
}

fn test_the_verifier_finds_no_miss_and_no_span_passed_by_in_error() {
	exe := build('-d vgc_cm_verify')
	defer {
		os.rm(exe) or {}
	}
	for env in ['REQS=1500', 'T=1 REQS=600 WARM_MB=48', 'T=8 PARK=0 REQS=1500',
		'RING=30000 WARM_MB=12 REQS=600', 'PBORN=20000 REQS=1500', 'REQS=1500 KEEP_FROM=100 TAIL=100'] {
		for par in ['VGC_MARK_WORKERS=6 VGC_MARK_PAR_MIN_US=0', 'VGC_MARK_WORKERS=1'] {
			r := run(exe, '${env} ${par}')
			assert field(r, 'missed') == 0 && field(r, 'oq_bad') == 0, r
		}
	}
}
