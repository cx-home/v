// perm_quiet.v — https://github.com/cx-home/cx-core-code/issues/368 P7 (C5), the LOAD-QUIET epoch: an
// embedder that marks each long-lived object it builds (cx's forced module defs) with
// vgc_note_long_lived() has them promoted without a second vgc_set_permanent call — once the count
// has risen by at least VGC_QUIET_EPOCH_MIN (64) since the last epoch and has not moved for
// VGC_QUIET_EPOCH_CYCLES (8) collections, the collector takes the epoch at that cycle's mark
// termination and promotes at the next stop.
// ARM:
//   quiet   (default) the start-up epoch, then a load of N records each noted, then churn
//   rising  as quiet, but every churn cycle notes 10 more records: the count never goes quiet
// Prints one line:
//   epochs=<vgc_quiet_epochs() at the end> epochs_mid=<at the end of the churn> perm0_kb=<perm after start-up> perm1_kb=<perm after churn>
//   load_kb=<the loaded records' bytes, estimated> traced0_kb / traced1_kb=<marked - perm at a full
//   before the epoch / after churn> lift_before / lift_after=<the one-thread lift at 14 MB marked>
//   bad=<records not intact> missed=<the verifier's misses under -d vgc_cm_verify>
module main

import os

struct Rec {
mut:
	a &Rec = unsafe { nil }
	s string
	n int
}

struct Holder {
mut:
	xs   []&Rec
	page []&Rec
}

@[noinline]
fn load(mut h Holder, n int, tag string) {
	for i in 0 .. n {
		h.xs << &Rec{
			s: '${tag}-${i:08}'
			n: i
		}
		vgc_note_long_lived()
	}
}

@[noinline]
fn churn_page(mut h Holder, cycle int) {
	mut p := []&Rec{cap: 4096}
	for i in 0 .. 4096 {
		p << &Rec{
			s: 'page-${cycle}-${i:06}'
			n: i
		}
	}
	h.page = p
}

@[noinline]
fn full() u64 {
	scrub_stack()
	gc_collect()
	_, marked, perm := vgc_last_full_probe()
	return if marked > perm { (marked - perm) / 1024 } else { u64(0) }
}

@[noinline]
fn scrub_stack() {
	mut buf := [4096]u64{}
	for i in 0 .. buf.len {
		buf[i] = 0
	}
	_ = buf[7]
}

fn main() {
	arm := os.getenv_opt('ARM') or { 'quiet' }
	n := (os.getenv_opt('N') or { '60000' }).int()
	vgc_set_permanent()
	gc_collect()
	_, _, perm0 := vgc_last_full_probe()
	mut h := &Holder{}
	load(mut h, n, 'load')
	traced0 := full()
	lift_before := vgc_test_one_lift_pct_at(u64(14) << 20)
	for c in 0 .. 24 {
		churn_page(mut h, c)
		if arm == 'rising' {
			load(mut h, 10, 'more${c}')
		}
		gc_collect()
	}
	// the epochs at the end of the churn: the rising arm's count stops rising here, so a later
	// epoch is the rule working, not a miss
	epochs_mid := vgc_quiet_epochs()
	traced1 := full()
	full()
	_, _, perm1 := vgc_last_full_probe()
	lift_after := vgc_test_one_lift_pct_at(u64(14) << 20)
	// a young record stored into each loaded one (a store into a permanent object) survives
	for i, mut r in h.xs {
		r.a = &Rec{
			s: 'young-${i}'
			n: -i
		}
	}
	for _ in 0 .. 3 {
		churn_page(mut h, 99)
		gc_collect()
	}
	mut bad := 0
	for i, r in h.xs {
		if i < n && (r.n != i || r.s != 'load-${i:08}') {
			bad++
		}
		if r.a == unsafe { nil } || r.a.n != -i || r.a.s != 'young-${i}' {
			bad++
		}
	}
	load_kb := u64(n) * u64(sizeof(Rec) + 16) / 1024
	println('epochs=${vgc_quiet_epochs()} epochs_mid=${epochs_mid} perm0_kb=${perm0 / 1024} perm1_kb=${perm1 / 1024} load_kb=${load_kb} traced0_kb=${traced0} traced1_kb=${traced1} lift_before=${lift_before} lift_after=${lift_after} bad=${bad} missed=${verify_missed()} ')
}

// the verifier's misses under -d vgc_cm_verify (every cycle re-marked from zero), 0 otherwise
fn verify_missed() u64 {
	$if vgc_cm_verify ? {
		return vgc_cm_verify_missed_count()
	} $else {
		return 0
	}
}
