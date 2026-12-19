@[has_globals]
module builtin

// v_memory_panic will be true, *only* when a call to malloc/realloc/vcalloc etc could not succeed.
// In that situation, functions that are registered with at_exit(), should be able to limit their
// activity accordingly, by checking this flag.
// The V compiler itself for example registers a function with at_exit(), for showing timers.
// Without a way to distinguish, that we are in a memory panic, that would just display a second panic,
// which would be less clear to the user.
__global v_memory_panic = false

@[noreturn]
fn _memory_panic(fname string, size isize) {
	v_memory_panic = true
	// Note: do not use string interpolation here at all, since string interpolation itself allocates
	eprint(fname)
	eprint('(')
	$if freestanding || vinix || v2_native_windows_pe_minimal ? {
		eprint('size') // TODO: use something more informative here
	} $else {
		C.fprintf(C.stderr, c'%p', voidptr(size))
	}
	if size < 0 {
		eprint(' < 0')
	}
	eprintln(')')
	panic('memory allocation failure')
}

__global total_m = i64(0)

// Opt-in heap allocation hooks, enabled with `-d track_heap`. When the flag is
// set, every heap allocation calls `vheap_alloc(ptr, size)` and every free calls
// `vheap_free(ptr)`; link an external profiler / leak tracker that implements
// them to observe live allocations at runtime. The `@[if track_heap ?]` attribute
// compiles the hooks to no-ops (zero cost) when the flag is off.
//
// track_heap models *manual* memory management (`-gc none`): the free hook only
// fires on the manual-free path, so under a GC the collector reclaims blocks with
// no matching hook and they would be reported as permanently live. Reject that
// combination at C compile time rather than emit misleading stats. The guard is
// emitted as C preprocessor code so `-cross` can still preserve conditional C.
#insert "@VEXEROOT/vlib/builtin/track_heap_checks.h"

fn C.vheap_alloc(p voidptr, n u64)
fn C.vheap_free(p voidptr)

@[if track_heap ?]
fn _ht_alloc(p &u8, n isize) {
	C.vheap_alloc(p, u64(n))
}

@[if track_heap ?]
fn _ht_free(p voidptr) {
	C.vheap_free(p)
}

// malloc dynamically allocates a `n` bytes block of memory on the heap.
// malloc returns a `byteptr` pointing to the memory address of the allocated space.
// unlike the `calloc` family of functions - malloc will not zero the memory block.
@[unsafe]
pub fn malloc(n isize) &u8 {
	$if trace_malloc ? {
		total_m += n
		C.fprintf(C.stderr, c'_v_malloc %6d total %10d\n', n, total_m)
		// print_backtrace()
	}
	if n < 0 {
		_memory_panic(@FN, n)
	} else if n == 0 {
		return &u8(unsafe { nil })
	}
	mut res := &u8(unsafe { nil })
	$if prealloc {
		return unsafe { prealloc_malloc(n) }
	} $else $if vgc ? {
		unsafe {
			res = &u8(vgc_malloc(usize(n)))
		}
	} $else $if gcboehm ? {
		unsafe {
			res = C.GC_MALLOC(n)
		}
	} $else $if freestanding {
		// todo: is this safe to call malloc there? We export __malloc as malloc and it uses dlmalloc behind the scenes
		// so theoretically it is safe
		res = unsafe { __malloc(usize(n)) }
	} $else {
		$if windows {
			// Warning! On windows, we always use _aligned_malloc to allocate memory.
			// This ensures that we can later free the memory with _aligned_free
			// without needing to track whether the memory was originally allocated
			// by malloc or _aligned_malloc.
			res = unsafe { C._aligned_malloc(n, 1) }
		} $else {
			res = unsafe { C.malloc(n) }
		}
	}
	if res == 0 {
		_memory_panic(@FN, n)
	}
	$if debug_malloc ? {
		// Fill in the memory with something != 0 i.e. `M`, so it is easier to spot
		// when the calling code wrongly relies on it being zeroed.
		unsafe { C.memset(res, 0x4D, n) }
	}
	_ht_alloc(res, n)
	return res
}

@[unsafe]
pub fn malloc_noscan(n isize) &u8 {
	$if trace_malloc ? {
		total_m += n
		C.fprintf(C.stderr, c'malloc_noscan %6d total %10d\n', n, total_m)
		// print_backtrace()
	}
	if n < 0 {
		_memory_panic(@FN, n)
	}
	mut res := &u8(unsafe { nil })
	$if prealloc {
		return unsafe { prealloc_malloc(n) }
	} $else $if vgc ? {
		unsafe {
			res = &u8(vgc_malloc_noscan(usize(n)))
		}
	} $else $if gcboehm ? {
		$if gcboehm_opt ? {
			unsafe {
				res = C.GC_MALLOC_ATOMIC(n)
			}
		} $else {
			unsafe {
				res = C.GC_MALLOC(n)
			}
		}
	} $else $if freestanding {
		res = unsafe { __malloc(usize(n)) }
	} $else {
		$if windows {
			// Warning! On windows, we always use _aligned_malloc to allocate memory.
			// This ensures that we can later free the memory with _aligned_free
			// without needing to track whether the memory was originally allocated
			// by malloc or _aligned_malloc.
			res = unsafe { C._aligned_malloc(n, 1) }
		} $else {
			res = unsafe { C.malloc(n) }
		}
	}
	if res == 0 {
		_memory_panic(@FN, n)
	}
	$if debug_malloc ? {
		// Fill in the memory with something != 0 i.e. `M`, so it is easier to spot
		// when the calling code wrongly relies on it being zeroed.
		unsafe { C.memset(res, 0x4D, n) }
	}
	_ht_alloc(res, n)
	return res
}

@[unsafe]
fn malloc_uninit(n isize) &u8 {
	if n < 0 {
		_memory_panic(@FN, n)
	} else if n == 0 {
		return &u8(unsafe { nil })
	}
	$if vgc ? {
		// Zero-filled under vgc despite the name (cx-private #1605): the block
		// is SCANNED conservatively as a whole, and an uninit caller does not
		// promise to write all `n` bytes — `array.ensure_cap` copies only
		// `[0, len)` into its grown buffer, so the spare capacity `[len, cap)`
		// would carry the recycled slot's previous pointers into a live array.
		// Callers that do not need scanning use malloc_noscan_uninit, which
		// stays uninitialised.
		return unsafe { &u8(vgc_malloc_typed_opts(usize(n), 0, 0, true)) }
	}
	return malloc(n)
}

@[unsafe]
fn malloc_noscan_uninit(n isize) &u8 {
	if n < 0 {
		_memory_panic(@FN, n)
	} else if n == 0 {
		return &u8(unsafe { nil })
	}
	$if vgc ? {
		return unsafe { &u8(vgc_malloc_noscan_opts(usize(n), false)) }
	}
	return malloc_noscan(n)
}

@[inline]
fn __at_least_one(how_many u64) u64 {
	// handle the case for allocating memory for empty structs, which have sizeof(EmptyStruct) == 0
	// in this case, just allocate a single byte, avoiding the panic for malloc(0)
	if how_many == 0 {
		return 1
	}
	return how_many
}

// malloc_uncollectable dynamically allocates a `n` bytes block of memory
// on the heap, which will NOT be garbage-collected (but its contents will).
@[unsafe]
pub fn malloc_uncollectable(n isize) &u8 {
	$if trace_malloc ? {
		total_m += n
		C.fprintf(C.stderr, c'malloc_uncollectable %6d total %10d\n', n, total_m)
		// print_backtrace()
	}
	if n < 0 {
		_memory_panic(@FN, n)
	}

	mut res := &u8(unsafe { nil })
	$if prealloc {
		return unsafe { prealloc_malloc(n) }
	} $else $if vgc ? {
		unsafe {
			res = &u8(vgc_malloc(usize(n)))
			// Honor BOTH halves of the uncollectable contract (Boehm's
			// GC_MALLOC_UNCOLLECTABLE): the block is never collected AND acts
			// as a ROOT whose contents are scanned. A plain vgc_malloc here is
			// unsound: the flagship caller is closure_create's captured-context
			// struct, whose ONLY reference lives in the closure's mmap'd
			// metadata page — memory the collector never scans — so the first
			// GC cycle swept every live closure context (and everything
			// reachable only through it, e.g. the interface box a `fn [b]`
			// capture holds), and the next closure invocation read freed
			// memory. Pinning registers the block in the collector's explicit
			// root set: shaded every cycle, so it and its transitive referents
			// survive for the process lifetime — exactly the Boehm semantics
			// (uncollectable blocks are immortal unless explicitly freed).
			vgc_pin(res)
		}
	} $else $if gcboehm ? {
		unsafe {
			res = C.GC_MALLOC_UNCOLLECTABLE(n)
		}
	} $else $if freestanding {
		res = unsafe { __malloc(usize(n)) }
	} $else {
		$if windows {
			// Warning! On windows, we always use _aligned_malloc to allocate memory.
			// This ensures that we can later free the memory with _aligned_free
			// without needing to track whether the memory was originally allocated
			// by malloc or _aligned_malloc.
			res = unsafe { C._aligned_malloc(n, 1) }
		} $else {
			res = unsafe { C.malloc(n) }
		}
	}
	if res == 0 {
		_memory_panic(@FN, n)
	}
	$if debug_malloc ? {
		// Fill in the memory with something != 0 i.e. `M`, so it is easier to spot
		// when the calling code wrongly relies on it being zeroed.
		unsafe { C.memset(res, 0x4D, n) }
	}
	_ht_alloc(res, n)
	return res
}

// v_realloc resizes the memory block `b` with `n` bytes.
// The `b byteptr` must be a pointer to an existing memory block
// previously allocated with `malloc` or `vcalloc`.
// Please, see also realloc_data, and use it instead if possible.
@[unsafe]
pub fn v_realloc(b &u8, n isize) &u8 {
	$if trace_realloc ? {
		C.fprintf(C.stderr, c'v_realloc %6d\n', n)
	}
	mut new_ptr := &u8(unsafe { nil })
	$if prealloc {
		unsafe {
			new_ptr = malloc(n)
			C.memcpy(new_ptr, b, n)
		}
		return new_ptr
	} $else $if vgc ? {
		new_ptr = unsafe { &u8(vgc_realloc(b, usize(n))) }
	} $else $if gcboehm ? {
		new_ptr = unsafe { C.GC_REALLOC(b, n) }
	} $else {
		$if windows {
			// Warning! On windows, we always use _aligned_realloc to reallocate memory.
			// This ensures that we can later free the memory with _aligned_free
			// without needing to track whether the memory was originally allocated
			// by malloc or _aligned_malloc/_aligned_realloc.
			new_ptr = unsafe { C._aligned_realloc(b, n, 1) }
		} $else {
			new_ptr = unsafe { C.realloc(b, n) }
		}
	}
	if new_ptr == 0 {
		_memory_panic(@FN, n)
	}
	// realloc(nil, …) means "allocate", not "free then allocate" (the stbi
	// STBI_REALLOC path forwards null `b` here), so only report a free when there
	// was a real prior block — mirrors the nil guard in free().
	if b != unsafe { nil } {
		_ht_free(b)
	}
	_ht_alloc(new_ptr, n)
	return new_ptr
}

// realloc_data resizes the memory block pointed by `old_data` to `new_size`
// bytes. `old_data` must be a pointer to an existing memory block, previously
// allocated with `malloc` or `vcalloc`, of size `old_data`.
// realloc_data returns a pointer to the new location of the block.
// Note: if you know the old data size, it is preferable to call `realloc_data`,
// instead of `v_realloc`, at least during development, because `realloc_data`
// can make debugging easier, when you compile your program with
// `-d debug_realloc`.
@[unsafe]
pub fn realloc_data(old_data &u8, old_size int, new_size int) &u8 {
	$if trace_realloc ? {
		C.fprintf(C.stderr, c'realloc_data old_size: %6d new_size: %6d\n', old_size, new_size)
	}
	$if prealloc {
		return unsafe { prealloc_realloc(old_data, old_size, new_size) }
	}
	$if debug_realloc ? {
		// Note: this is slower, but helps debugging memory problems.
		// The main idea is to always force reallocating:
		// 1) allocate a new memory block
		// 2) copy the old to the new
		// 3) fill the old with 0x57 (`W`)
		// 4) free the old block
		// => if there is still a pointer to the old block somewhere
		//    it will point to memory that is now filled with 0x57.
		unsafe {
			new_ptr := malloc(new_size)
			min_size := if old_size < new_size { old_size } else { new_size }
			C.memcpy(new_ptr, old_data, min_size)
			C.memset(old_data, 0x57, old_size)
			free(old_data)
			return new_ptr
		}
	}
	mut nptr := &u8(unsafe { nil })
	$if vgc ? {
		nptr = unsafe { &u8(vgc_realloc(old_data, usize(new_size))) }
	} $else $if gcboehm ? {
		nptr = unsafe { C.GC_REALLOC(old_data, new_size) }
	} $else {
		$if windows {
			// Warning! On windows, we always use _aligned_realloc to reallocate memory.
			// This ensures that we can later free the memory with _aligned_free
			// without needing to track whether the memory was originally allocated
			// by malloc or _aligned_malloc/_aligned_realloc.
			nptr = unsafe { C._aligned_realloc(old_data, new_size, 1) }
		} $else {
			nptr = unsafe { C.realloc(old_data, new_size) }
		}
	}
	if nptr == 0 {
		_memory_panic(@FN, isize(new_size))
	}
	// realloc(nil, …) means "allocate"; don't report a free with no prior block.
	if old_data != unsafe { nil } {
		_ht_free(old_data)
	}
	_ht_alloc(nptr, isize(new_size))
	return nptr
}

// vcalloc dynamically allocates a zeroed `n` bytes block of memory on the heap.
// vcalloc returns a `byteptr` pointing to the memory address of the allocated space.
// vcalloc checks for negative values given in `n`.
pub fn vcalloc(n isize) &u8 {
	$if trace_vcalloc ? {
		total_m += n
		C.fprintf(C.stderr, c'vcalloc %6d total %10d\n', n, total_m)
	}
	if n < 0 {
		_memory_panic(@FN, n)
	} else if n == 0 {
		return &u8(unsafe { nil })
	}
	$if prealloc {
		return unsafe { prealloc_calloc(n) }
	} $else $if vgc ? {
		return unsafe { &u8(vgc_calloc(usize(n))) }
	} $else $if gcboehm ? {
		return unsafe { &u8(C.GC_MALLOC(n)) }
	} $else {
		$if windows {
			// Warning! On windows, we always use _aligned_malloc to allocate memory.
			// This ensures that we can later free the memory with _aligned_free
			// without needing to track whether the memory was originally allocated
			// by malloc or _aligned_malloc/_aligned_realloc/_aligned_recalloc.
			ptr := unsafe { C._aligned_malloc(n, 1) }
			if ptr != &u8(unsafe { nil }) {
				unsafe { C.memset(ptr, 0, n) }
			}
			_ht_alloc(ptr, n)
			return ptr
		} $else {
			r := unsafe { C.calloc(1, n) }
			_ht_alloc(r, n)
			return r
		}
	}
	return &u8(unsafe { nil }) // not reached, TODO: remove when V's checker is improved
}

// special versions of the above that allocate memory which is not scanned
// for pointers (but is collected) when the Boehm garbage collection is used
pub fn vcalloc_noscan(n isize) &u8 {
	$if trace_vcalloc ? {
		total_m += n
		C.fprintf(C.stderr, c'vcalloc_noscan %6d total %10d\n', n, total_m)
	}
	$if prealloc {
		return unsafe { prealloc_calloc(n) }
	} $else $if vgc ? {
		if n < 0 {
			_memory_panic(@FN, n)
		}
		// a noscan span, zero-filled (cx-private #1629: this was vgc_calloc, a
		// SCANNED block, so every caller's pointer-free buffer was read as pointers)
		return unsafe { &u8(vgc_malloc_noscan(usize(n))) }
	} $else $if gcboehm ? {
		if n < 0 {
			_memory_panic(@FN, n)
		}
		$if gcboehm_opt ? {
			res := unsafe { C.GC_MALLOC_ATOMIC(n) }
			unsafe { C.memset(res, 0, n) }
			return &u8(res)
		} $else {
			res := unsafe { C.GC_MALLOC(n) }
			return &u8(res)
		}
	} $else {
		return unsafe { vcalloc(n) }
	}
	return &u8(unsafe { nil }) // not reached, TODO: remove when V's checker is improved
}

// free allows for manually freeing memory allocated at the address `ptr`.
@[unsafe]
pub fn free(ptr voidptr) {
	$if trace_free ? {
		C.fprintf(C.stderr, c'free ptr: %p\n', ptr)
	}
	$if builtin_free_nop ? {
		return
	}
	if ptr == unsafe { 0 } {
		$if trace_free_nulls ? {
			C.fprintf(C.stderr, c'free null ptr\n', ptr)
		}
		$if trace_free_nulls_break ? {
			break_if_debugger_attached()
		}
		return
	}
	// `none__` is a process-wide singleton IError used by option/results to
	// represent "no error object". Self-hosted builds can still route that
	// sentinel through explicit cleanup paths under `-gc none`, so ignore it.
	none_err := &C.IError(&none__)
	if ptr == none_err._object {
		return
	}
	// `error_sentinel` is likewise a cached, non-owning singleton IError (see
	// chan_option_result.v). Under `-autofree`, const cleanup frees every IError
	// const's boxed object, and the sentinel can also be copied/re-exported
	// (`const my_err = error_sentinel`), so guard its shared object here to avoid
	// a double free / dangling singleton, exactly as for `none__` above.
	sentinel_err := &C.IError(&error_sentinel)
	if ptr == sentinel_err._object {
		return
	}
	$if prealloc {
		return
	} $else $if vgc ? {
		// VGC: explicit free is optional (GC will collect unreachable objects).
		// But hint the allocator for faster reuse.
		vgc_free(ptr)
	} $else $if gcboehm ? {
		// It is generally better to leave it to Boehm's gc to free things.
		// Calling C.GC_FREE(ptr) was tried initially, but does not work
		// well with programs that do manual management themselves.
		//
		// The exception is doing leak detection for manual memory management:
		$if gcboehm_leak ? {
			unsafe { C.GC_FREE(ptr) }
		}
	} $else {
		// Manual memory management: this is the only path that actually returns
		// the block to the C allocator, and it mirrors where _ht_alloc fires, so
		// report the free here (after the nil / none__ / nop / GC guards above).
		_ht_free(ptr)
		$if windows {
			// Warning! On windows, we always use _aligned_free to free memory.
			unsafe { C._aligned_free(ptr) }
		} $else {
			C.free(ptr)
		}
	}
}

// memdup dynamically allocates a `sz` bytes block of memory on the heap
// memdup then copies the contents of `src` into the allocated space and
// returns a pointer to the newly allocated space.
@[unsafe]
pub fn memdup(src voidptr, sz isize) voidptr {
	$if trace_memdup ? {
		C.fprintf(C.stderr, c'memdup size: %10d\n', sz)
	}
	if sz == 0 {
		return vcalloc(1)
	}
	$if vgc ? {
		return vgc_memdup(src, sz)
	}
	unsafe {
		mem := malloc(sz)
		return C.memcpy(mem, src, sz)
	}
}

@[unsafe]
pub fn memdup_noscan(src voidptr, sz isize) voidptr {
	$if trace_memdup ? {
		C.fprintf(C.stderr, c'memdup_noscan size: %10d\n', sz)
	}
	if sz == 0 {
		return vcalloc_noscan(1)
	}
	$if vgc ? {
		return vgc_memdup_noscan(src, sz)
	}
	unsafe {
		mem := malloc_noscan(sz)
		return C.memcpy(mem, src, sz)
	}
}

// memdup_uncollectable dynamically allocates a `sz` bytes block of memory
// on the heap, which will NOT be garbage-collected (but its contents will).
// memdup_uncollectable then copies the contents of `src` into the allocated
// space and returns a pointer to the newly allocated space.
@[unsafe]
pub fn memdup_uncollectable(src voidptr, sz isize) voidptr {
	$if trace_memdup ? {
		C.fprintf(C.stderr, c'memdup_uncollectable size: %10d\n', sz)
	}
	if sz == 0 {
		return vcalloc(1)
	}
	unsafe {
		mem := malloc_uncollectable(sz)
		return C.memcpy(mem, src, sz)
	}
}

// free_uncollectable releases a block obtained from malloc_uncollectable /
// memdup_uncollectable — the ONLY correct way to free one. Under vgc the block
// is registered as an explicit GC root (see malloc_uncollectable), so a plain
// free() would leave a stale pin behind: harmless while the slot stays free,
// but once the allocator reuses it the pin silently immortalizes an unrelated
// object. Unpin first, then free. Under the other allocators this is plain
// free() (Boehm's GC_FREE handles uncollectable blocks natively).
@[unsafe]
pub fn free_uncollectable(ptr voidptr) {
	if ptr == unsafe { nil } {
		return
	}
	$if vgc ? {
		vgc_unpin(ptr)
	}
	unsafe { free(ptr) }
}

// memdup_align dynamically allocates a memory block of `sz` bytes on the heap,
// copies the contents from `src` into the allocated space, and returns a pointer
// to the newly allocated memory. The returned pointer is aligned to the specified `align` boundary.
//   - `align` must be a power of two and at least 1
//   - `sz` must be non-negative
//   - The memory regions should not overlap
@[unsafe]
pub fn memdup_align(src voidptr, sz isize, align isize) voidptr {
	$if trace_memdup ? {
		C.fprintf(C.stderr, c'memdup_align size: %10d align: %10d\n', sz, align)
	}
	if sz == 0 {
		return vcalloc(1)
	}
	n := sz
	$if trace_malloc ? {
		total_m += n
		C.fprintf(C.stderr, c'_v_memdup_align %6d total %10d\n', n, total_m)
		// print_backtrace()
	}
	if n < 0 {
		_memory_panic(@FN, n)
	}
	mut res := &u8(unsafe { nil })
	$if prealloc {
		res = prealloc_malloc_align(n, align)
	} $else $if gcboehm ? {
		unsafe {
			res = C.GC_memalign(align, n)
		}
	} $else $if freestanding {
		// todo: is this safe to call malloc there? We export __malloc as malloc and it uses dlmalloc behind the scenes
		// so theoretically it is safe
		panic('memdup_align is not implemented with -freestanding')
		res = unsafe { __malloc(usize(n)) }
	} $else {
		$if windows {
			// Warning! On windows, we always use _aligned_malloc to allocate memory.
			// This ensures that we can later free the memory with _aligned_free
			// without needing to track whether the memory was originally allocated
			// by malloc or _aligned_malloc.
			res = unsafe { C._aligned_malloc(n, align) }
		} $else {
			res = unsafe { C.aligned_alloc(align, n) }
		}
	}
	if res == 0 {
		_memory_panic(@FN, n)
	}
	$if debug_malloc ? {
		// Fill in the memory with something != 0 i.e. `M`, so it is easier to spot
		// when the calling code wrongly relies on it being zeroed.
		unsafe { C.memset(res, 0x4D, n) }
	}
	// memdup_align allocates directly via aligned_alloc / _aligned_malloc, so
	// report it like malloc does; otherwise the later free() of an aligned heap
	// literal (HEAP_align) would emit vheap_free for an untracked pointer.
	_ht_alloc(res, n)
	return C.memcpy(res, src, sz)
}

// GCHeapUsage contains stats about the current heap usage of your program.
pub struct GCHeapUsage {
pub:
	heap_size      usize
	free_bytes     usize
	total_bytes    usize
	unmapped_bytes usize
	bytes_since_gc usize
}

// gc_heap_usage returns the info about heap usage.
pub fn gc_heap_usage() GCHeapUsage {
	$if vgc ? {
		heap_size, free_bytes, total_bytes, unmapped, bytes_since := vgc_heap_usage()
		return GCHeapUsage{
			heap_size:      heap_size
			free_bytes:     free_bytes
			total_bytes:    total_bytes
			unmapped_bytes: unmapped
			bytes_since_gc: bytes_since
		}
	} $else $if gcboehm ? {
		mut res := GCHeapUsage{}
		C.GC_get_heap_usage_safe(&res.heap_size, &res.free_bytes, &res.unmapped_bytes,
			&res.bytes_since_gc, &res.total_bytes)
		return res
	} $else {
		return GCHeapUsage{}
	}
}

// gc_cycles answers the number of collections the collector has completed —
// what a meter counting collections reads (cx-private#1796: it read
// gc_heap_usage().bytes_since_gc, which under vgc held the cycle count). 0 with
// no collector that counts them.
pub fn gc_cycles() u64 {
	$if vgc ? {
		return vgc_heap.gc_cycle
	} $else {
		return 0
	}
}

// gc_pin_headroom_mb pins the collector's pacer at a fixed trigger headroom of `mb` MB — collect
// about every `mb` MB of growth, no adaptation — as VGC_NEXT_GC_MB does at start, and answers the
// pinned value. A latency-bound program pins it once at its start: cx store-serve pins its daemon
// at 32 MB, where the adaptive pacing read its one-writer p99 0.5 ms and a 24-64 MB pin 0.1-0.2 ms
// at the same rate and resident memory (https://github.com/cx-home/cx-platform-store/issues/59).
// 0 or a negative value leaves the pacing as it is and answers 0; 0 with no collector that paces.
pub fn gc_pin_headroom_mb(mb int) int {
	if mb <= 0 {
		return 0
	}
	$if vgc ? {
		vgc_pin_headroom(u64(mb) * 1024 * 1024)
		return mb
	} $else {
		return 0
	}
}

// gc_set_percent sets the collector's GOGC term — the next goal is the marked set plus the larger
// of the headroom and marked x `percent` / 100 — as Go's debug.SetGCPercent, or VGC_GC_PERCENT at
// start, and answers the previous term. Several allocating threads pace at Go's 100 (one thread at
// vgc_one_thread_pct); a daemon whose live set is small and whose memory is its bar lowers it:
// cx fabric-serve hosting its store daemon marks 4-6 MB and paced to twice that
// (https://github.com/cx-home/cx-platform-fabric/issues/5). The term takes effect at the next
// collection's trigger. 0 or a negative value leaves the term and answers it; 0 with no collector
// that paces.
pub fn gc_set_percent(percent int) int {
	$if vgc ? {
		return vgc_set_gc_percent(percent)
	} $else {
		return 0
	}
}

// gc_gc_percent answers the collector's GOGC term (100 unless gc_set_percent or VGC_GC_PERCENT
// set it); 0 with no collector that paces.
pub fn gc_gc_percent() int {
	$if vgc ? {
		return vgc_heap.gc_percent
	} $else {
		return 0
	}
}

// gc_set_goal_floor_mb keeps the collector's goal — the heap size its next collection starts at —
// at `mb` MB or more until it is cleared, and answers the previous floor in MB. The pacer's goal is
// the marked set plus the larger of its headroom and the GOGC term, and both follow the marked
// set; under the floor a process that marks little fills the same heap before a collection as one
// that marks more, so it collects no more often for the same allocation. 0 clears it (the pacing
// adapts as before); a negative value leaves it and answers it; 0 with no collector that paces.
// Unlike gc_pin_headroom_mb it is not for the life of the process: a bulk load keeps it for its
// stretch and gives the memory back after it (cx's columnar put-docs session,
// https://github.com/cx-home/cx-core-code/issues/324). A goal already over the floor is left as
// it is; the soft heap limit and the arena capacity still clamp it. It takes effect at the next
// collection's trigger.
pub fn gc_set_goal_floor_mb(mb int) int {
	$if vgc ? {
		if mb < 0 {
			return int(vgc_goal_floor_bytes / (1024 * 1024))
		}
		return int(vgc_set_goal_floor(u64(mb) * 1024 * 1024) / (1024 * 1024))
	} $else {
		return 0
	}
}

// GcTriggerHold is a held collection trigger, as gc_hold_trigger_mb answers it: the cycle it was
// held in, the trigger before (old), the one set (held) and the live heap then (live). held 0:
// nothing is held (the trigger was already higher, or no collector that paces).
pub struct GcTriggerHold {
pub:
	cycle u64
	old   u64
	held  u64
	live  u64
}

// gc_hold_trigger_mb floors the collector's trigger at the live heap plus `mb` MB NOW — not at the
// next collection, as gc_pin_headroom_mb and gc_set_goal_floor_mb do — so no collection starts
// until the program has allocated that much more. A trigger already higher is left (held 0). The
// trigger moves by compare-and-swap: a collection's own trigger update, made under its stop, wins.
// A caller about to run a short burst of parallel work whose garbage would start a collection that
// stops every thread holds it for the burst and gives it back with gc_release_trigger (cx's [par]
// bytes calls: a collection inside the call stopped its 12-20 workers 0.3-0.6 ms at 2,000
// mandelbrot rows, https://github.com/cx-home/cx-private/issues/2119). 0 or a negative `mb`
// holds nothing.
pub fn gc_hold_trigger_mb(mb int) GcTriggerHold {
	$if vgc ? {
		if mb <= 0 {
			return GcTriggerHold{}
		}
		cyc := C.vgc_atomic_load_u64(&vgc_heap.gc_cycle)
		mut old := C.vgc_atomic_load_u64(&vgc_heap.next_gc)
		live := C.vgc_atomic_load_u64(&vgc_heap.heap_live)
		want := live + u64(mb) * 1024 * 1024
		if old < want && C.vgc_atomic_cas_u64(&vgc_heap.next_gc, &old, want) {
			return GcTriggerHold{
				cycle: cyc
				old:   old
				held:  want
				live:  live
			}
		}
	}
	return GcTriggerHold{}
}

// gc_release_trigger gives back a trigger gc_hold_trigger_mb held. When no collection ran since
// (the cycle and the held trigger unchanged), the trigger becomes the live heap now plus the
// headroom it had over the live heap before the hold: the burst's allocation is not charged to the
// next collection. A collection that ran meanwhile set its own trigger; that one stays.
pub fn gc_release_trigger(h GcTriggerHold) {
	$if vgc ? {
		if h.held == 0 {
			return
		}
		if C.vgc_atomic_load_u64(&vgc_heap.gc_cycle) != h.cycle {
			return
		}
		live := C.vgc_atomic_load_u64(&vgc_heap.heap_live)
		head := if h.old > h.live { h.old - h.live } else { u64(0) }
		mut cur := h.held
		_ = C.vgc_atomic_cas_u64(&vgc_heap.next_gc, &cur, live + head)
	}
}

// gc_goal_floor_mb answers the floor gc_set_goal_floor_mb set, in MB (0: none, or with no
// collector that paces).
pub fn gc_goal_floor_mb() int {
	$if vgc ? {
		return int(vgc_goal_floor_bytes / (1024 * 1024))
	} $else {
		return 0
	}
}

// gc_set_flat_budget_mb gives the collector a FLAT BUDGET between collections until it is
// cleared, and answers the previous budget in MB: the next collection starts once the heap has
// grown `mb` MB over the smaller of the last two marked sets. The GOGC term, the adaptive
// headroom, the one-thread and big-live terms and the goal floor do not apply while it is set;
// the soft heap limit and the arena capacity still clamp the goal. A collection that marks more
// than the one before (a set alive for one collection) gets a goal under its marked set, so the
// next collection comes at once and, the set gone, the budget carries on from the smaller one;
// a second early collection in a row takes marked + mb / 8. A bulk load collects about once per
// `mb` MB it allocates, whatever the process keeps alive (cx's columnar put-docs session,
// https://github.com/cx-home/cx-platform-store/issues/99). 0 clears it and the pacing it left is
// back as it was (percent, headroom, pinned or not); a negative value leaves it and answers it;
// 0 with no collector that paces. It takes effect at the next collection's trigger.
pub fn gc_set_flat_budget_mb(mb int) int {
	$if vgc ? {
		if mb < 0 {
			return int(vgc_flat_budget_bytes / (1024 * 1024))
		}
		return int(vgc_set_flat_budget(u64(mb) * 1024 * 1024) / (1024 * 1024))
	} $else {
		return 0
	}
}

// gc_flat_budget_mb answers the budget gc_set_flat_budget_mb set, in MB (0: none, or with no
// collector that paces).
pub fn gc_flat_budget_mb() int {
	$if vgc ? {
		return int(vgc_flat_budget_bytes / (1024 * 1024))
	} $else {
		return 0
	}
}

// gc_set_headroom_floor_mb keeps the growth the collector's next collection waits for over its
// marked set at `mb` MB or more until it is cleared, and answers the previous floor in MB: no more
// than one collection per `mb` MB the program allocates over a steady live set, and fewer where
// the pacer's own terms (the GOGC term, the adaptive headroom, the goal floor) already wait for
// more. It differs from the two calls above: gc_set_goal_floor_mb floors the goal, so a process
// that marks more of it grows less before a collection; gc_set_flat_budget_mb replaces every term,
// so a process that marks much collects as often as one that marks little. This floor adds to
// neither: a small live set gets `mb` MB of growth, a large one keeps its own term. An operator's
// pin (VGC_NEXT_GC_MB, gc_pin_headroom_mb) is left as set, and a flat budget stands while it is
// set; the soft heap limit and the arena capacity still clamp the goal. A bulk writer on one
// thread keeps it for its stretch and gives the memory back after it (cx's journal append session,
// https://github.com/cx-home/v/issues/125: 805 collections over 768,000 records at the adaptive
// 2 MB, 256 at a 6 MB floor). 0 clears it; a negative value leaves it and answers it; 0 with no
// collector that paces. It takes effect at the next collection's trigger (gc_hold_trigger_mb moves
// the trigger now).
pub fn gc_set_headroom_floor_mb(mb int) int {
	$if vgc ? {
		if mb < 0 {
			return int(vgc_prog_headroom_floor / (1024 * 1024))
		}
		return int(vgc_set_headroom_floor(u64(mb) * 1024 * 1024) / (1024 * 1024))
	} $else {
		return 0
	}
}

// gc_headroom_floor_mb answers the floor gc_set_headroom_floor_mb set, in MB (0: none, or with no
// collector that paces).
pub fn gc_headroom_floor_mb() int {
	$if vgc ? {
		return int(vgc_prog_headroom_floor / (1024 * 1024))
	} $else {
		return 0
	}
}

// gc_set_headroom_floor_cap_mb keeps gc_set_headroom_floor_mb's floor from lifting the collector's
// goal over `mb` MB, and answers the previous cap in MB. Under it the floor is the smaller of
// itself and what the cap leaves over the marked set: whole while the process marks `mb` less the
// floor or under, less by each MB marked over that, none from `mb` marked on (the pacer's own
// terms alone). So the floor is for the small live set it was read on, and a process that marks
// more pays no memory for it (cx's connector row marks 14 to 15 MB: the flat 6 MB floor cost it
// 2.25 MB of peak for 3 to 5 collections of 89,
// https://github.com/cx-home/cx-platform-store/issues/212). 0 clears it (the floor as set
// whatever is marked); a negative value leaves it and answers it; 0 with no collector that paces.
// It takes effect at the next collection's trigger.
pub fn gc_set_headroom_floor_cap_mb(mb int) int {
	$if vgc ? {
		if mb < 0 {
			return int(vgc_prog_headroom_cap / (1024 * 1024))
		}
		return int(vgc_set_headroom_cap(u64(mb) * 1024 * 1024) / (1024 * 1024))
	} $else {
		return 0
	}
}

// gc_set_cm_bg makes the concurrent collector run each concurrent cycle's middle, its second
// stop and its sweep on its own driver thread instead of on the thread whose allocation
// triggered the cycle (https://github.com/cx-home/v/issues/141), and answers the previous
// setting. That thread then pays the cycle's two stops, not its mark: at 80-120 MB marked a
// middle is 6-15 ms on pbm1, and a latency-bound thread (cx-platform-store#222's commit) paid
// it whole. The grow and frag gates' collections over a mark of 2 ms or more go the same way
// (the carve goes ahead). Off by default (VGC_CM_BG=1 turns it on at start); false with no
// concurrent collector. It takes effect at the next cycle.
pub fn gc_set_cm_bg(on bool) bool {
	$if vgc ? {
		was := vgc_cm_bg_on != 0
		vgc_cm_bg_on = if on { 1 } else { 0 }
		return was
	} $else {
		return false
	}
}

// gc_cm_bg answers whether gc_set_cm_bg (or VGC_CM_BG=1) turned the driver thread on.
pub fn gc_cm_bg() bool {
	$if vgc ? {
		return vgc_cm_bg_on != 0
	} $else {
		return false
	}
}

// gc_headroom_floor_cap_mb answers the cap gc_set_headroom_floor_cap_mb set, in MB (0: none, or
// with no collector that paces).
pub fn gc_headroom_floor_cap_mb() int {
	$if vgc ? {
		return int(vgc_prog_headroom_cap / (1024 * 1024))
	} $else {
		return 0
	}
}

// gc_pinned_headroom_mb answers the headroom the collector's pacer is pinned at, in MB (by
// gc_pin_headroom_mb or VGC_NEXT_GC_MB); 0 while it adapts, or with no collector that paces.
pub fn gc_pinned_headroom_mb() int {
	$if vgc ? {
		return vgc_pinned_headroom_mb()
	} $else {
		return 0
	}
}

// gc_total_allocated returns the MONOTONE count of bytes the program has
// allocated since start — it never decreases at a collection (unlike
// gc_memory_use, which reports live/used bytes). Cost: one atomic load under
// vgc; GC_get_total_bytes under Boehm; 0 with no collector. Consumers that
// meter an activity's allocation take a baseline and subtract — the counter
// being monotone makes the meter immune to collection dips.
pub fn gc_total_allocated() u64 {
	$if vgc ? {
		return vgc_total_allocated()
	} $else $if gcboehm ? {
		return u64(C.GC_get_total_bytes())
	} $else {
		return 0
	}
}

// gc_thread_allocated returns the MONOTONE count of bytes the CALLING thread has allocated
// since it started (cx-home/v#62): another thread's allocation never moves it, and reading it
// touches only this thread's slot. A meter of this thread's own work — the evaluator's
// dead-stack scrub asks whether its own thread allocated a quarter megabyte since its last
// scrub — reads this one; gc_total_allocated is every thread's and walks every slot. Under
// Boehm and on a thread vgc does not know it is the process-wide count (GC_get_total_bytes,
// gc_total_allocated); 0 with no collector.
pub fn gc_thread_allocated() u64 {
	$if vgc ? {
		return vgc_thread_allocated()
	} $else $if gcboehm ? {
		return u64(C.GC_get_total_bytes())
	} $else {
		return 0
	}
}

// gc_memory_use returns the total memory use in bytes by all allocated blocks.
pub fn gc_memory_use() usize {
	$if vgc ? {
		return vgc_memory_use()
	} $else $if gcboehm ? {
		return C.GC_get_memory_use()
	} $else {
		return 0
	}
}

// GcChurnMetric selects what gc_collect_if_churned measures growth against.
pub enum GcChurnMetric {
	// committed — sum of arena bytes carved (vgc: Σ arenas.used; boehm:
	// GC_get_memory_use). Monotonic: grows on new carves, never shrinks on sweep
	// (freed spans stay committed by design). MEASURED on #131: gating on its
	// delta does NOT bound RSS — new carves outpace the gate and committed is
	// never returned, so RSS keeps climbing (82→326 MB at N=4 where .allocated
	// holds flat). Cheaper to read than .allocated, but only suitable where the
	// working set is genuinely stable. Prefer .allocated for server workloads.
	committed
	// allocated — cumulative bytes ever allocated (vgc: total_alloc accounting,
	// flushed every ~1 MB per cache). Tracks allocation CHURN even when freed
	// spans are reused, so it keeps firing on a steady-state transient-heavy
	// workload — collecting before new spans must carve, which holds RSS at the
	// working-set floor (MEASURED #131: flat ~49 MB where committed climbs).
	// vgc-only; falls back to committed elsewhere.
	allocated
}

__global (
	gc_churn_base u64 // metric reading at the last churn collect (baseline)
	gc_churn_busy u32 // single-collector window claim across reactor threads
)

// gc_collect_if_churned forces a collection at a HOST SAFEPOINT iff `metric` has
// advanced by >= `threshold` bytes since the last churn collect. Returns true if
// it collected. `threshold == 0` disables it.
//
// This is an OPT-IN second trigger, additive to (and independent of) the vgc
// auto-pacer's heap_live/next_gc throughput pacing, which is left unchanged. It
// exists for transient-heavy / small-live-set workloads (cx-private #57/#131/#52)
// where the live-set pacer never fires while committed pages — and thus RSS —
// climb. Call it at a natural boundary (end of an HTTP request, a stream chunk),
// NEVER on the allocation hot path: a collect mid-request both mistimes
// reclamation and serializes peer mutators behind the STW pause.
pub fn gc_collect_if_churned(threshold u64, metric GcChurnMetric) bool {
	if threshold == 0 {
		return false
	}
	$if vgc ? {
		cur := if metric == .allocated {
			C.vgc_atomic_load_u64(&vgc_heap.total_alloc)
		} else {
			u64(vgc_memory_use())
		}
		base := C.vgc_atomic_load_u64(&gc_churn_base)
		if cur < base + threshold {
			return false
		}
		// Claim the window so peer reactor threads that crossed the same delta
		// don't all collect at once; the loser just returns and re-checks next
		// safepoint against the rebased baseline.
		mut expected := u32(0)
		if !C.vgc_atomic_cas_u32(&gc_churn_busy, &expected, u32(1)) {
			return false
		}
		gc_collect()
		// Rebase to a post-collect reading of the SAME metric. total_alloc is
		// monotonic, so this advances the window past the bytes just reclaimed;
		// arenas.used does not shrink on sweep, so for .committed this ~equals
		// `cur` — both are correct for delta-gating.
		newbase := if metric == .allocated {
			C.vgc_atomic_load_u64(&vgc_heap.total_alloc)
		} else {
			u64(vgc_memory_use())
		}
		C.vgc_atomic_store_u64(&gc_churn_base, newbase)
		C.vgc_atomic_store_u32(&gc_churn_busy, u32(0))
		return true
	} $else {
		// Non-vgc (boehm / none): only committed bytes are observable. `metric`
		// is accepted for source compatibility; .allocated degrades to committed.
		cur := u64(gc_memory_use())
		if cur < gc_churn_base + threshold {
			return false
		}
		gc_churn_base = cur
		gc_collect()
		gc_churn_base = u64(gc_memory_use())
		return true
	}
}
