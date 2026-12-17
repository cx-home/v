// vgc_perm_promote_scan_test.v — https://github.com/cx-home/v/issues/134
// slice V2 (DESIGN-134, https://github.com/cx-home/v/issues/134#issuecomment-7800181187):
// a promotion dirties nothing. permanent/perm_promote_scan.v builds 8 MB in
// four steps of 2 MB, each made permanent by its own promotion, then churns
// 2 MB a cycle. Read from VGC_GCTRACE=2:
// - after each promotion, the permanent bytes the collector reads again —
//   the promotion's own scan (`promo_scan_KB` of its `drain` line) plus the
//   next stop's re-scan (`rescan_dirt_KB` + `rescan_yb_KB`) — are at most
//   1.25 times the bytes that promotion promoted (the `perm` line's KB, less
//   the line before). On b3b32d67e0 the stop after a promotion re-read every
//   permanent object of every span it promoted into, and with a stack
//   exclusion every permanent span (the whole set at steps 3 and 4);
//   VGC_PERM_EXCL_OLD=1 (a stack-named object of an earlier promotion taken
//   back, which dirties every permanent span) reads it red again;
// - a settled cycle's mark work (the `instr` line's mark=, median of the
//   churn's second half) is under 1 M instructions;
// - every record reads back whole (`bad=0`), and under -d vgc_cm_verify the
//   verifier's full re-mark counts no miss.
//
// Built at -O2 (cx's PROD_CFLAGS), as vgc_perm_cost_test.v. The instruction
// counter is macOS's; elsewhere the mark bound is not read.
//
// Run: ./v -gc e -cc cc test bench/parallel-alloc/vgc_perm_promote_scan_test.v
module main

import os

fn build(extra string) string {
	src := os.join_path(@DIR, 'permanent', 'perm_promote_scan.v')
	exe := os.join_path(os.vtmp_dir(),
		'vgc_perm_promote_scan_${os.getpid()}${extra.replace(' ', '_').replace('-', '')}')
	r :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -cc cc -cflags "-O2 -fwrapv" ${extra} -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, r.output
	return exe
}

struct Cyc {
mut:
	perm_kb  i64 = -1
	promoted bool
	promo_kb i64
	dirt_kb  i64
	yb_kb    i64
	mark     u64
	missed   i64
}

fn field(line string, k string) i64 {
	i := line.index(' ${k}=') or { return 0 }
	return line[i + k.len + 2..].all_before(' ').all_before('\n').i64()
}

fn parse(out string) map[int]Cyc {
	mut cs := map[int]Cyc{}
	for line in out.split_into_lines() {
		if !line.starts_with('[gc ') {
			continue
		}
		g := line[4..].all_before(']').int()
		mut c := cs[g] or { Cyc{} }
		if line.contains('] perm spans=') {
			c.perm_kb = field(line, 'KB')
			c.promoted = field(line, 'promoted') == 1
			c.missed = field(line, 'missed')
		} else if line.contains('] drain objs=') {
			c.promo_kb = field(line, 'promo_scan_KB')
			c.dirt_kb = field(line, 'rescan_dirt_KB')
			c.yb_kb = field(line, 'rescan_yb_KB')
		} else if line.contains('] instr clear=') {
			c.mark = u64(field(line, 'mark'))
		}
		cs[g] = c
	}
	return cs
}

fn run(exe string) string {
	r := os.execute('VGC_GCTRACE=2 ${os.quoted_path(exe)}')
	assert r.exit_code == 0, r.output
	assert r.output.contains(' bad=0'), r.output
	return r.output
}

fn test_a_promotion_reads_again_only_what_it_promoted() {
	exe := build('')
	defer {
		os.rm(exe) or {}
	}
	cs := parse(run(exe))
	mut gs := cs.keys()
	gs.sort()
	mut prev_kb := i64(0)
	mut proms := 0
	mut worst := 0.0
	mut fails := []string{}
	for i, g in gs {
		c := cs[g]
		if c.perm_kb < 0 {
			continue
		}
		if c.promoted {
			proms++
			promoted := c.perm_kb - prev_kb
			mut next := Cyc{}
			if i + 1 < gs.len {
				next = cs[gs[i + 1]]
			}
			reread := c.promo_kb + next.dirt_kb + next.yb_kb
			ratio := if promoted > 0 { f64(reread) / f64(promoted) } else { 0.0 }
			println('promote_scan: gc ${g} promoted ${promoted} KB (set ${c.perm_kb} KB) read again ${reread} KB (promotion ${c.promo_kb} + next stop dirt ${next.dirt_kb} + young bits ${next.yb_kb}) ratio ${ratio:.2f}')
			if ratio > worst {
				worst = ratio
			}
			if f64(reread) > 1.25 * f64(promoted) {
				fails << 'gc ${g}: ${reread} KB read again for ${promoted} KB promoted'
			}
		}
		prev_kb = c.perm_kb
	}
	assert proms >= 4, '${proms} promotions traced'
	// a settled cycle: the second half of the churn's cycles
	mut marks := []u64{}
	for g in gs[gs.len / 2..] {
		if cs[g].mark > 0 {
			marks << cs[g].mark
		}
	}
	marks.sort()
	med := if marks.len > 0 { marks[marks.len / 2] } else { u64(0) }
	println('promote_scan: worst ratio ${worst:.2f} (bar 1.25), settled mark ${med} instr (bar 1 M)')
	assert fails.len == 0, fails.join('; ')
	if med == 0 {
		eprintln('no instruction counter on this platform: the mark bound is not read')
		return
	}
	if os.getenv('VFLAGS').contains('vgc_cm_verify') {
		// the suite under the verifier: the program's mark carries the re-mark
		eprintln('a -d vgc_cm_verify build: the mark bound is not read')
		return
	}
	assert med < 1_000_000, 'a settled cycle marks ${med} instructions (bar 1 M)'
}

// the verifier's full re-mark from zero counts no miss: the promotion's own
// scan and the old holders' kept young bits lose nothing
fn test_the_verifier_counts_no_miss() {
	exe := build('-d vgc_cm_verify')
	defer {
		os.rm(exe) or {}
	}
	out := run(exe)
	cs := parse(out)
	mut n := 0
	for _, c in cs {
		if c.perm_kb >= 0 {
			n++
			assert c.missed == 0, out
		}
	}
	assert n > 4, out
}
