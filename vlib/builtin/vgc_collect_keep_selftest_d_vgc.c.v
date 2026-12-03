module builtin

// vgc_collect_keep_selftest — white-box check of gc_collect_keep(): an explicit
// full collection that MERGES the free-span pool and KEEPS it committed
// (https://github.com/cx-home/cx-core-code/issues/309 T11).
//
// gc_collect() returns the whole pool to the OS (vgc_force_collect_release_os,
// cx #52): right for a program that wants its RSS back, wrong for a caller that
// is about to allocate again (cx's fused load ends with its scratch dead and
// the statement's arrays next). gc_collect_keep() asks the collection's sweep
// for the frag gate's defrag (vgc_defrag_pending -> vgc_pool_defrag(0)) and
// leaves the trim to its usual aged, budgeted rule.
//
// The check: a broken-up pool — groups of eight large pointer-free blocks of
// five pages (each under vgc_pool_merge_min, so their spans do not coalesce
// when freed) with one kept block between groups — is dropped and swept by an
// internal collection (no defrag, no trim-all). Then, around gc_collect_keep():
//   - the largest pooled span after >= the largest sum of adjacent pooled
//     spans before (the merge ran);
//   - the pool's committed bytes after >= before (nothing went back to the OS);
//   - a pointer-free request that fits that run starts no collection
//     (gc_cycles() equal) and carves no arena bytes (gc_memory_use() equal).
//
// Driven by bench/parallel-alloc/vgc_collect_keep_test.v (module main).
// Only compiled under -d vgc / -gc e (the `_d_vgc` filename suffix).
//
// Return codes: 0 = ok
//   1 = precondition: main thread not vgc-registered
//   2 = precondition: the dropped blocks left no adjacent pooled run of two
//       or more spans (nothing to merge)
//   3 = the largest pooled span after the call is under the adjacent sum
//   4 = the pool's committed bytes dropped across the call
//   5 = the request that fits the run started a collection
//   6 = the request that fits the run carved arena bytes

const vgc_ck_block = 4 * 8192 + 512 // five pages: large (> 32 KB), under vgc_pool_merge_min

const vgc_ck_group = 8 // dropped blocks side by side between two kept ones

const vgc_ck_groups = 96

struct VgcCkPool {
mut:
	largest   u32 // pages of the largest pooled span
	adj_run   u32 // pages of the largest run of adjacent pooled spans
	adj_spans u32 // spans in that run
	committed u64 // bytes of pooled spans not decommitted
}

// vgc_ck_fill allocates the groups and returns only the kept blocks: the
// dropped ones are named by its own frame alone, which has returned (and whose
// dead stack vgc_force_collect zeroes, cx-home/v#51) before the collection.
@[noinline]
fn vgc_ck_fill() []voidptr {
	mut keep := []voidptr{cap: vgc_ck_groups + 1}
	mut drop := []voidptr{cap: vgc_ck_groups * vgc_ck_group}
	for _ in 0 .. vgc_ck_groups {
		keep << unsafe { malloc_noscan(vgc_ck_block) }
		for _ in 0 .. vgc_ck_group {
			drop << unsafe { malloc_noscan(vgc_ck_block) }
		}
	}
	keep << unsafe { malloc_noscan(vgc_ck_block) }
	if drop.len != vgc_ck_groups * vgc_ck_group {
		return []voidptr{}
	}
	return keep
}

// vgc_ck_pool_read walks every regular arena's page map (the order
// vgc_pool_defrag walks) under free_spans_lock.
fn vgc_ck_pool_read() VgcCkPool {
	mut r := VgcCkPool{}
	C.vgc_mutex_lock(&vgc_heap.free_spans_lock)
	for i in 0 .. vgc_heap.narenas {
		a := unsafe { &vgc_heap.arenas[i] }
		if a.size > vgc_arena_size || a.page_span == unsafe { nil } {
			continue
		}
		npg := a.used / vgc_page_size
		mut p := usize(0)
		mut run := u32(0)
		mut run_spans := u32(0)
		for p < npg {
			s := unsafe { &VGC_Span(voidptr(C.vgc_atomic_load_u64(&u64(voidptr(&a.page_span[p]))))) }
			if s == unsafe { nil } || s.npages == 0 || s.base != a.base + p * vgc_page_size {
				run = 0
				run_spans = 0
				p++
				continue
			}
			if s.pooled && !s.in_use {
				if s.npages > r.largest {
					r.largest = s.npages
				}
				if !s.decommitted {
					r.committed += u64(s.npages) * u64(vgc_page_size)
				}
				run += s.npages
				run_spans++
				if run > r.adj_run {
					r.adj_run = run
					r.adj_spans = run_spans
				}
			} else {
				run = 0
				run_spans = 0
			}
			p += usize(s.npages)
		}
	}
	C.vgc_mutex_unlock(&vgc_heap.free_spans_lock)
	return r
}

@[noinline]
fn vgc_ck_request(pages u32) voidptr {
	return unsafe { malloc_noscan(int(pages) * int(vgc_page_size) - 256) }
}

pub fn vgc_collect_keep_selftest() u32 {
	if C.vgc_get_cache_idx() < 0 {
		return 1
	}
	keep := vgc_ck_fill()
	// sweep the dropped blocks into the pool as five-page spans, unmerged
	vgc_force_collect()
	before := vgc_ck_pool_read()
	if before.adj_spans < 2 {
		C.fprintf(C.stderr, c'vgc_collect_keep: no adjacent pooled run (largest %u, run %u pages of %u spans)\n',
			before.largest, before.adj_run, before.adj_spans)
		return 2
	}
	gc_collect_keep()
	after := vgc_ck_pool_read()
	C.fprintf(C.stderr, c'vgc_collect_keep: before largest %u run %u pages (%u spans) committed %llu; after largest %u run %u committed %llu; kept %d\n',
		before.largest, before.adj_run, before.adj_spans, C.vgc_ull(before.committed),
		after.largest, after.adj_run, C.vgc_ull(after.committed), keep.len)
	if after.largest < before.adj_run {
		return 3
	}
	if after.committed < before.committed {
		return 4
	}
	want := before.adj_run
	cycles0 := gc_cycles()
	carved0 := gc_memory_use()
	p := vgc_ck_request(want)
	cycles1 := gc_cycles()
	carved1 := gc_memory_use()
	C.fprintf(C.stderr, c'vgc_collect_keep: request %u pages: cycles %llu -> %llu, carved %llu -> %llu (%p)\n',
		want, C.vgc_ull(cycles0), C.vgc_ull(cycles1), C.vgc_ull(u64(carved0)),
		C.vgc_ull(u64(carved1)), p)
	if cycles1 != cycles0 {
		return 5
	}
	if carved1 != carved0 {
		return 6
	}
	return 0
}
