// Copyright (c) 2019-2024 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by an MIT license
// that can be found in the LICENSE file.
@[has_globals]
module builtin

/*
This is a highly optimized hashmap implementation. It has several traits that
in combination makes it very fast and memory efficient. Here is a short expl-
anation of each trait. After reading this you should have a basic understand-
ing of how it functions:

1. Hash-function: Wyhash. Wyhash is the fastest hash-function for short keys
passing SMHasher, so it was an obvious choice.

2. Open addressing: Robin Hood Hashing. With this method, a hash-collision is
resolved by probing. As opposed to linear probing, Robin Hood hashing has a
simple but clever twist: As new keys are inserted, old keys are shifted arou-
nd in a way such that all keys stay reasonably close to the slot they origin-
ally hash to. A new key may displace a key already inserted if its probe cou-
nt is larger than that of the key at the current position.

3. Memory layout: key-value pairs are stored in a `DenseArray`. This is a dy-
namic array with a very low volume of unused memory, at the cost of more rea-
llocations when inserting elements. It also preserves the order of the key-v-
alues. This array is named `key_values`. Instead of probing a new key-value,
this map probes two 32-bit numbers collectively. The first number has its 8
most significant bits reserved for the probe-count and the remaining 24 bits
are cached bits from the hash which are utilized for faster re-hashing. This
number is often referred to as `meta`. The other 32-bit number is the index
at which the key-value was pushed to in `key_values`. Both of these numbers
are stored in a sparse array `metas`. The `meta`s and `kv_index`s are stored
at even and odd indices, respectively:

metas = [meta, kv_index, 0, 0, meta, kv_index, 0, 0, meta, kv_index, ...]
key_values = [kv, kv, kv, ...]

4. The size of metas is a power of two. This enables the use of bitwise AND
to convert the 64-bit hash to a bucket/index that doesn't overflow metas. If
the size is power of two you can use "hash & (SIZE - 1)" instead of "hash %
SIZE". Modulo is extremely expensive so using '&' is a big performance impro-
vement. The general concern with this approach is that you only make use of
the lower bits of the hash which can cause more collisions. This is solved by
using a well-dispersed hash-function.

5. The hashmap keeps track of the highest probe_count. The trick is to alloc-
ate `extra_metas` > max(probe_count), so you never have to do any bounds-che-
cking since the extra meta memory ensures that a meta will never go beyond
the last index.

6. Cached rehashing. When the `load_factor` of the map exceeds the `max_load_
factor` the size of metas is doubled and all the key-values are "rehashed" to
find the index for their meta's in the new array. Instead of rehashing compl-
etely, it simply uses the cached-hashbits stored in the meta, resulting in
much faster rehashing.
*/
// Number of bits from the hash stored for each entry
const hashbits = 24
// Number of bits from the hash stored for rehashing
const max_cached_hashbits = 16
// Initial log-number of buckets in the hashtable
const init_log_capicity = 5
// Initial number of buckets in the hashtable
const init_capicity = 1 << init_log_capicity
// Maximum load-factor (len / capacity)
const max_load_factor = 0.8
// Initial highest even index in metas
const init_even_index = init_capicity - 2
// Used for incrementing `extra_metas` when max
// probe count is too high, to avoid overflow
const extra_metas_inc = 4
// Bitmask to select all the hashbits
const hash_mask = u32(0x00FFFFFF)
// Used for incrementing the probe-count
const probe_inc = u32(0x01000000)

// DenseArray represents a dynamic array with very low growth factor
struct DenseArray {
	key_bytes   int
	value_bytes int
mut:
	cap     int
	len     int
	deletes u32 // count
	// array allocated (with `cap` bytes) on first deletion
	// has non-zero element when key deleted
	all_deleted &u8 = unsafe { nil }
	keys        &u8 = unsafe { nil }
	values      &u8 = unsafe { nil }
}

// note_bufs flags the key and the value block as buffers of a map
// (https://github.com/cx-home/v/issues/121 S1c as narrowed: only a flagged
// buffer of 2 KB or more is left out of a minor's age scan; the doc at
// vgc_age_skip_unflagged in vgc_d_vgc.c.v). Called wherever the two blocks
// are allocated: new, reserve, expand, clone.
@[inline]
fn (d &DenseArray) note_bufs() {
	$if vgc_concurrent ? {
		if u64(d.cap) * u64(d.key_bytes) >= 1024 {
			vgc_buf_note(d.keys)
		}
		if u64(d.cap) * u64(d.value_bytes) >= 1024 {
			vgc_buf_note(d.values)
		}
	}
}

@[inline]
fn new_dense_array(key_bytes int, value_bytes int) DenseArray {
	return new_dense_array_cap(key_bytes, value_bytes, 8)
}

// new_dense_array_cap is new_dense_array with room for `cap` slots.
fn new_dense_array_cap(key_bytes int, value_bytes int, cap int) DenseArray {
	d := DenseArray{
		key_bytes:   key_bytes
		value_bytes: value_bytes
		cap:         cap
		len:         0
		deletes:     0
		all_deleted: unsafe { nil }
		keys:        unsafe { malloc(__at_least_one(u64(cap) * u64(key_bytes))) }
		values:      unsafe { malloc(__at_least_one(u64(cap) * u64(value_bytes))) }
	}
	d.note_bufs()
	return d
}

// reserve gives the store room for `cap` slots in one reallocation (map.reserve).
fn (mut d DenseArray) reserve(cap int) {
	if cap <= d.cap {
		return
	}
	old_cap := d.cap
	unsafe {
		d.keys = realloc_data(d.keys, d.key_bytes * old_cap, d.key_bytes * cap)
		d.values = realloc_data(d.values, d.value_bytes * old_cap, d.value_bytes * cap)
		if d.deletes != 0 {
			d.all_deleted = realloc_data(d.all_deleted, old_cap, cap)
			vmemset(voidptr(d.all_deleted + d.len), 0, cap - d.len)
		}
	}
	d.cap = cap
	d.note_bufs()
}

@[inline]
fn (d &DenseArray) key(i int) voidptr {
	return unsafe { voidptr(d.keys + i * d.key_bytes) }
}

// for cgen
@[inline]
fn (d &DenseArray) value(i int) voidptr {
	return unsafe { voidptr(d.values + i * d.value_bytes) }
}

@[inline]
fn (d &DenseArray) has_index(i int) bool {
	return d.deletes == 0 || unsafe { d.all_deleted[i] } == 0
}

@[inline]
fn (mut d DenseArray) trim_deleted_tail() {
	if d.deletes == 0 {
		return
	}
	for d.len > 0 && unsafe { d.all_deleted[d.len - 1] } != 0 {
		unsafe {
			d.all_deleted[d.len - 1] = 0
		}
		d.deletes--
		d.len--
	}
	if d.deletes == 0 {
		unsafe {
			free(d.all_deleted)
			d.all_deleted = nil
		}
	}
}

// Make space to append an element and return index
// The growth factor is 2 while the array holds fewer than 1024 slots, then 1.5.
// It was 1.125 `(x + (x >> 3))`: a map grown to N entries reallocated its key and
// value arrays ~22 times by 65 entries, and under a collector that does not free
// the old block at the realloc the bytes touched were ~9x the final arrays — 65
// inserts of a 496-byte value touched 0.64 MB (0.20 MB at 2x, 0.28 MB at 1.5x).
// Large maps take 1.5 so a map just past a doubling is not half empty. Max RSS
// of 1M string-keyed 24-byte-value entries (+ 1M int->int), 1.125 -> 2 -> this:
// 246 -> 201 -> 179 MB, 0.62 -> 0.44 -> 0.42 s; 2^20+1 entries 246 -> 251 -> 215
// MB; 100k 50.7 -> 30.0 -> 29.4 MB (cx-core-code#124).
@[inline]
fn (mut d DenseArray) expand() int {
	old_cap := d.cap
	old_key_size := d.key_bytes * old_cap
	old_value_size := d.value_bytes * old_cap
	if d.cap == d.len {
		d.cap += if d.cap < 1024 { d.cap } else { d.cap >> 1 }
		unsafe {
			d.keys = realloc_data(d.keys, old_key_size, d.key_bytes * d.cap)
			d.values = realloc_data(d.values, old_value_size, d.value_bytes * d.cap)
			if d.deletes != 0 {
				d.all_deleted = realloc_data(d.all_deleted, old_cap, d.cap)
				vmemset(voidptr(d.all_deleted + d.len), 0, d.cap - d.len)
			}
		}
		d.note_bufs()
	}
	push_index := d.len
	unsafe {
		if d.deletes != 0 {
			d.all_deleted[push_index] = 0
		}
	}
	d.len++
	return push_index
}

type MapHashFn = fn (voidptr) u64

type MapEqFn = fn (voidptr, voidptr) bool

type MapCloneFn = fn (voidptr, voidptr)

type MapFreeFn = fn (voidptr)

// map is the internal representation of a V `map` type.
pub struct map {
	// Number of bytes of a key
	key_bytes int
	// Number of bytes of a value
	value_bytes int
mut:
	// Highest even index in the hashtable
	even_index u32
	// Number of cached hashbits left for rehashing
	cached_hashbits u8
	// Used for right-shifting out used hashbits
	shift u8
	// Array storing key-values (ordered)
	key_values DenseArray
	// Pointer to meta-data:
	// - Odd indices store kv_index.
	// - Even indices store probe_count and hashbits.
	metas &u32
	// Extra metas that allows for no ranging when incrementing
	// index in the hashmap
	extra_metas     u32
	has_string_keys bool
	hash_fn         MapHashFn
	key_eq_fn       MapEqFn
	clone_fn        MapCloneFn
	free_fn         MapFreeFn
pub mut:
	// Number of key-values currently in the hashmap
	len int
}

@[inline]
fn map_eq_string(a voidptr, b voidptr) bool {
	return fast_string_eq(*unsafe { &string(a) }, *unsafe { &string(b) })
}

@[inline]
fn map_eq_int_1(a voidptr, b voidptr) bool {
	return unsafe { *&u8(a) == *&u8(b) }
}

@[inline]
fn map_eq_int_2(a voidptr, b voidptr) bool {
	return unsafe { *&u16(a) == *&u16(b) }
}

@[inline]
fn map_eq_int_4(a voidptr, b voidptr) bool {
	return unsafe { *&u32(a) == *&u32(b) }
}

@[inline]
fn map_eq_int_8(a voidptr, b voidptr) bool {
	return unsafe { *&u64(a) == *&u64(b) }
}

// map_map_eq compares two maps for equality.
// Returns true if both maps have the same keys and associated values.
fn map_map_eq(a map, b map) bool {
	if a.len != b.len {
		return false
	}
	for i := 0; i < a.key_values.len; i++ {
		if !a.key_values.has_index(i) {
			continue
		}
		k := a.key_values.key(i)
		if !b.exists(k) {
			return false
		}
		va := a.key_values.value(i)
		vb := b.get(k, va)
		if unsafe { vmemcmp(va, vb, a.value_bytes) } != 0 {
			return false
		}
	}
	return true
}

@[inline]
fn map_clone_string(dest voidptr, pkey voidptr) {
	unsafe {
		s := *&string(pkey)
		$if cx_watch_keytext ? {
			// #145 LIGHT ARM (deep-fix A): arm the GC watch on a LIVE victim-class
			// source-key char buffer (small noscan import/closure key, 1..24B — the
			// s:*/http:* map-key class) so its freeing sweep emits the 0x5eed
			// root-coverage+mark verdict (vgc_sweep_span). A single aligned store, no
			// reset (vgc_gc_start zeroes the localizers per cycle) and no fence ->
			// minimal, NON-MASKING. Mutators are frozen through mark+sweep, so
			// watch_addr is stable across the GC that evaluates it. A 0x5eed with
			// nonzero roots + marked==0 ⇒ a SCANNED ROOT held this buffer yet mark
			// dropped it = the captured-but-unmarked consistency bug, with the byte
			// pinning the root class (stack/reg/spawn/rng). roots==0 ⇒ benign death
			// (the arm sampled a key whose holder had already died).
			if s.len >= 1 && s.len <= 24 && usize(s.str) >= vgc_arena_lo
				&& usize(s.str) < vgc_arena_hi {
				vgc_watch_addr = usize(s.str)
			}
		}
		$if vgc_passive ? {
			// #63/#145 PASSIVE detector at the exact crash-path read (no arming). If
			// the source key struct/buffer was freed-while-live, the detector fires
			// here; GOLD correlation if it matches a swept-log entry.
			if s.len < 0 || s.len > 0x08000000 {
				vgc_uaf_report(usize(pkey), s.len, usize(s.str))
			} else {
				freed := vgc_uaf_check_buf(usize(s.str), s.len)
				$if vgc_spcheck ? {
					// #58: on a catch, compare THIS thread's current frame depth and the
					// source key-slot address against the [lo,hi] window the collector
					// scanned for this thread at the most recent GC. current-frame below
					// scanned-lo (0x51fd) = the reading frames were outside the scanned
					// window = root miss, localized. 0x51fa = alloc status of the keys-
					// array slot itself (bit0 alloc, bit1 span in_use): 0 => the whole
					// keys array was swept with the leaf (chain sweep); 1|2 => the array
					// survived but its leaf was swept (mark-closure violation).
					if freed {
						mut frame_probe := 0
						vgc_spchk_report(pkey, usize(voidptr(&frame_probe)))
					}
				}
				$if cx_clone_keytext ? {
					// #145 LIGHT LOCALIZER: on a freed source-key catch, dump the key's
					// TEXT (still mapped+readable under -d vgc_nosweep) so the victim
					// binding is identifiable (per-request `field_NN` => transient
					// intermediate clone; top-level def/import name => shared structure).
					// Prints only on the rare catch => no collector slowdown (non-masking).
					if freed {
						C.vgc_say(0x6caf, u64(s.len)) // CLONE-key len
						C.write(2, c'[clone-uaf-key] ', usize(16))
						if s.len > 0 && s.len < 4096 {
							C.write(2, s.str, usize(s.len))
						}
						C.write(2, c'\n', usize(1))
					}
				}
			}
		}
		cloned := s.clone()
		$if cx_watch_holder ? {
			// #145 deep-fix A: arm the GC watch on the HOLDER (the per-request env's
			// bindings keys-array object that CONTAINS this dest key slot), not the
			// leaf buffer. The keys-array base pointer is stored as a word inside renv
			// on the reactor's stack, so the 0x5eed root verdict at its freeing sweep is
			// MEANINGFUL: in_stack!=0 => the stack scan found renv's keys ptr (then why
			// swept? stack/mark bug); ALL-zero + swept => the keys-array root is held
			// only somewhere the scan misses (external/C-heap) = the root miss. Single
			// store; gc_start zeroes localizers per cycle; mutators frozen during GC.
			hspan := vgc_find_span(voidptr(dest))
			if hspan != nil && hspan.elem_size != 0 {
				// object base (= d.keys, the value stored in renv.bindings), not span base
				oi := (usize(dest) - hspan.base) / usize(hspan.elem_size)
				vgc_watch_addr = hspan.base + oi * usize(hspan.elem_size)
			}
		}
		$if cx_watch_keytext ? {
			// #145 deep-fix A: arm on the DESTINATION (the freshly-created per-request
			// env-clone COPY — the exact victim class: a small noscan key buffer owned
			// by this request's bindings map). If a GC fires mid-request while this copy
			// is still held by the live request env and the mark MISSES it, its freeing
			// sweep trips 0x5eed with nonzero roots. Source-arming sampled only live
			// (always-marked) keys; the destination copy is what actually gets dropped.
			cstr := cloned.str
			if cloned.len >= 1 && cloned.len <= 24 && usize(cstr) >= vgc_arena_lo
				&& usize(cstr) < vgc_arena_hi {
				vgc_watch_addr = usize(cstr)
			}
		}
		// Use memcpy for native backend compatibility
		// (*&string(dest)) = cloned doesn't reliably store full struct
		vmemcpy(dest, voidptr(&cloned), sizeof(string))
	}
}

@[inline]
fn map_clone_int_1(dest voidptr, pkey voidptr) {
	unsafe {
		*&u8(dest) = *&u8(pkey)
	}
}

@[inline]
fn map_clone_int_2(dest voidptr, pkey voidptr) {
	unsafe {
		*&u16(dest) = *&u16(pkey)
	}
}

@[inline]
fn map_clone_int_4(dest voidptr, pkey voidptr) {
	unsafe {
		*&u32(dest) = *&u32(pkey)
	}
}

@[inline]
fn map_clone_int_8(dest voidptr, pkey voidptr) {
	unsafe {
		*&u64(dest) = *&u64(pkey)
	}
}

@[inline]
fn map_free_string(pkey voidptr) {
	unsafe {
		(*&string(pkey)).free()
	}
}

@[inline]
fn map_free_nop(_ voidptr) {
}

// map_empty_metas is the zeroed metas block every empty map shares until its first insert
// (https://github.com/cx-home/cx-private/issues/2068): an empty map allocates nothing. Lookups
// read it (all zero: no entry); every writer calls own() first, so it stays zero.
__global map_empty_metas [36]u32

@[inline]
fn map_shared_metas() &u32 {
	return unsafe { &u32(&map_empty_metas[0]) }
}

// own gives an empty map its own metas and key/value store (the ones new_map made before).
@[inline]
fn (mut m map) own() {
	if m.metas != map_shared_metas() {
		return
	}
	metasize := int(sizeof(u32) * (m.even_index + 2 + m.extra_metas))
	m.metas = unsafe { &u32(vcalloc_noscan(metasize)) }
	m.key_values = new_dense_array(m.key_bytes, m.value_bytes)
}

fn new_map(key_bytes int, value_bytes int, hash_fn MapHashFn, key_eq_fn MapEqFn, clone_fn MapCloneFn, free_fn MapFreeFn) map {
	// for now assume anything bigger than a pointer is a string
	has_string_keys := key_bytes > int(sizeof(voidptr))
	return map{
		key_bytes:       key_bytes
		value_bytes:     value_bytes
		even_index:      init_even_index
		cached_hashbits: max_cached_hashbits
		shift:           init_log_capicity
		key_values:      DenseArray{
			key_bytes:   key_bytes
			value_bytes: value_bytes
		}
		metas:           map_shared_metas()
		extra_metas:     extra_metas_inc
		len:             0
		has_string_keys: has_string_keys
		hash_fn:         hash_fn
		key_eq_fn:       key_eq_fn
		clone_fn:        clone_fn
		free_fn:         free_fn
	}
}

fn new_map_init(hash_fn MapHashFn, key_eq_fn MapEqFn, clone_fn MapCloneFn, free_fn MapFreeFn, n int, key_bytes int,
	value_bytes int, keys voidptr, values voidptr) map {
	mut out := new_map(key_bytes, value_bytes, hash_fn, key_eq_fn, clone_fn, free_fn)
	// TODO: pre-allocate n slots
	mut pkey := &u8(keys)
	mut pval := &u8(values)
	for _ in 0 .. n {
		unsafe {
			out.set(pkey, pval)
			pkey = pkey + key_bytes
			pval = pval + value_bytes
		}
	}
	return out
}

fn new_map_update_init(update &map, n int, key_bytes int, value_bytes int, keys voidptr, values voidptr) map {
	mut out := unsafe { update.clone() }
	mut pkey := &u8(keys)
	mut pval := &u8(values)
	for _ in 0 .. n {
		unsafe {
			out.set(pkey, pval)
			pkey = pkey + key_bytes
			pval = pval + value_bytes
		}
	}
	return out
}

// move moves the map to a new location in memory.
// It does this by copying to a new location, then setting the
// old location to all `0` with `vmemset`
pub fn (mut m map) move() map {
	r := *m
	unsafe {
		vmemset(m, 0, int(sizeof(map)))
	}
	return r
}

// clear clears the map without deallocating the allocated data.
// It does it by setting the map length to `0`
// Example: mut m := {'abc': 'xyz', 'def': 'aaa'}; m.clear(); assert m.len == 0
pub fn (mut m map) clear() {
	if m.metas == map_shared_metas() {
		return
	}
	unsafe {
		if m.key_values.all_deleted != 0 {
			free(m.key_values.all_deleted)
			m.key_values.all_deleted = nil
		}
		vmemset(m.key_values.keys, 0, m.key_values.key_bytes * m.key_values.cap)
		// cx-home/v#122: the values too, or a cleared map keeps them alive
		vmemset(m.key_values.values, 0, m.key_values.value_bytes * m.key_values.cap)
		vmemset(m.metas, 0, sizeof(u32) * (m.even_index + 2 + m.extra_metas))
	}
	m.key_values.len = 0
	m.key_values.deletes = 0
	m.even_index = init_even_index
	m.cached_hashbits = max_cached_hashbits
	m.shift = init_log_capicity
	m.len = 0
}

@[inline]
fn (m &map) key_to_index(pkey voidptr) (u32, u32) {
	if voidptr(m.hash_fn) == unsafe { nil } {
		unsafe {
			p := &u64(m)
			prev2 := (&u64(usize(m) - usize(16)))[0]
			prev1 := (&u64(usize(m) - usize(8)))[0]
			panic('map.hash_fn is nil map_ptr=${usize(m)} key_bytes=${m.key_bytes} value_bytes=${m.value_bytes} even_index=${m.even_index} shift=${m.shift} metas=${usize(m.metas)} prev2=${prev2} prev1=${prev1} w0=${p[0]} w1=${p[1]} w2=${p[2]} w3=${p[3]} w4=${p[4]} w5=${p[5]} w6=${p[6]} w7=${p[7]} hash_fn=${usize(voidptr(m.hash_fn))}')
		}
	}
	hash := m.hash_fn(pkey)
	index := hash & m.even_index
	meta := ((hash >> m.shift) & hash_mask) | probe_inc
	return u32(index), u32(meta)
}

@[inline]
fn (m &map) meta_less(_index u32, _metas u32) (u32, u32) {
	mut index := _index
	mut meta := _metas
	for meta < unsafe { m.metas[index] } {
		index += 2
		meta += probe_inc
	}
	return index, meta
}

@[inline]
fn (mut m map) meta_greater(_index u32, _metas u32, kvi u32) {
	mut meta := _metas
	mut index := _index
	mut kv_index := kvi
	for unsafe { m.metas[index] } != 0 {
		if meta > unsafe { m.metas[index] } {
			unsafe {
				tmp_meta := m.metas[index]
				m.metas[index] = meta
				meta = tmp_meta
				tmp_index := m.metas[index + 1]
				m.metas[index + 1] = kv_index
				kv_index = tmp_index
			}
		}
		index += 2
		meta += probe_inc
		// Grow metas if probing is approaching the buffer boundary
		if index + 2 >= m.even_index + 2 + m.extra_metas {
			m.ensure_extra_metas_grow()
		}
	}
	unsafe {
		m.metas[index] = meta
		m.metas[index + 1] = kv_index
	}
	probe_count := (meta >> hashbits) - 1
	m.ensure_extra_metas(probe_count)
}

fn (mut m map) ensure_extra_metas_grow() {
	size_of_u32 := sizeof(u32)
	old_mem_size := (m.even_index + 2 + m.extra_metas)
	m.extra_metas += extra_metas_inc
	mem_size := (m.even_index + 2 + m.extra_metas)
	unsafe {
		x := realloc_data(byteptr(m.metas), int(size_of_u32 * old_mem_size),
			int(size_of_u32 * mem_size))
		m.metas = &u32(x)
		vmemset(byteptr(m.metas) + (mem_size - extra_metas_inc) * size_of_u32, 0,
			int(sizeof(u32) * extra_metas_inc))
	}
}

@[inline]
fn (mut m map) ensure_extra_metas(probe_count u32) {
	if (probe_count << 1) == m.extra_metas {
		size_of_u32 := sizeof(u32)
		old_mem_size := (m.even_index + 2 + m.extra_metas)
		m.extra_metas += extra_metas_inc
		mem_size := (m.even_index + 2 + m.extra_metas)
		unsafe {
			x := realloc_data(byteptr(m.metas), int(size_of_u32 * old_mem_size),
				int(size_of_u32 * mem_size))
			m.metas = &u32(x)
			vmemset(byteptr(m.metas) + (mem_size - extra_metas_inc) * size_of_u32, 0,
				int(sizeof(u32) * extra_metas_inc))
		}
		// Should almost never happen
		if probe_count == 252 {
			panic('Probe overflow')
		}
	}
}

// Insert new element to the map. The element is inserted if its key is
// not equivalent to the key of any other element already in the container.
// If the key already exists, its value is changed to the value of the new element.
fn (mut m map) set(key voidptr, value voidptr) {
	m.own()
	// Integer-based load factor check: equivalent to (2*len)/even_index > 0.8
	// which simplifies to 5*len > 2*even_index (avoids float ops broken in ARM64 backend)
	if u32(5) * u32(m.len) > u32(2) * m.even_index {
		m.expand()
	}
	mut index, mut meta := m.key_to_index(key)
	index, meta = m.meta_less(index, meta)
	// While we might have a match
	for meta == unsafe { m.metas[index] } {
		kv_index := int(unsafe { m.metas[index + 1] })
		pkey := unsafe { m.key_values.key(kv_index) }
		if m.key_eq_fn(key, pkey) {
			mut wb_e := usize(0)
			$if vgc_concurrent ? {
				wb_e = vgc_wb_epoch_read()
				vgc_wb_store_into(m.key_values.values) // concurrent-mark barrier: value overwrite into heap buffer
			}
			unsafe {
				pval := m.key_values.value(kv_index)
				vmemcpy(pval, value, m.value_bytes)
			}
			$if vgc_concurrent ? {
				// cx-home/v#120: again when a stop ran between the call and the store
				vgc_wb_store_after(m.key_values.values, wb_e)
			}
			return
		}
		index += 2
		meta += probe_inc
	}
	kv_index := m.key_values.expand()
	mut wb_e := usize(0)
	$if vgc_concurrent ? {
		// concurrent-mark barrier: a new key/value (each possibly pointer-bearing) is
		// written into the heap key/value buffers below, with no codegen-visible store.
		wb_e = vgc_wb_epoch_read()
		vgc_wb_store_into(m.key_values.keys)
		vgc_wb_store_into(m.key_values.values)
	}
	unsafe {
		pkey := m.key_values.key(kv_index)
		pvalue := m.key_values.value(kv_index)
		m.clone_fn(pkey, key)
		vmemcpy(pvalue, value, m.value_bytes)
	}
	$if vgc_concurrent ? {
		// cx-home/v#120: the key's clone allocates, and an allocation can start a
		// stop: the stores above then landed after it took the cards — again.
		vgc_wb_store_after(m.key_values.keys, wb_e)
		vgc_wb_store_after(m.key_values.values, wb_e)
	}
	m.meta_greater(index, meta, u32(kv_index))
	m.len++
}

// Doubles the size of the hashmap
fn (mut m map) expand() {
	old_cap := m.even_index
	m.even_index = ((m.even_index + 2) << 1) - 2
	// Check if any hashbits are left
	if m.cached_hashbits == 0 {
		m.shift += max_cached_hashbits
		m.cached_hashbits = max_cached_hashbits
		m.rehash()
	} else {
		m.cached_rehash(old_cap)
		m.cached_hashbits--
	}
}

// rehash reconstructs the hash table.
// All the elements in the container are rearranged according
// to their hash value into the newly sized key-value container.
// Rehashes are performed when the load_factor is going to surpass
// the max_load_factor in an operation.
fn (mut m map) rehash() {
	meta_bytes := sizeof(u32) * (m.even_index + 2 + m.extra_metas)
	m.reserve_metas(meta_bytes)
}

fn (mut m map) reserve_metas(meta_bytes u32) {
	unsafe {
		// TODO: use realloc_data here too
		x := v_realloc(byteptr(m.metas), int(meta_bytes))
		m.metas = &u32(x)
		vmemset(m.metas, 0, int(meta_bytes))
	}
	for i := 0; i < m.key_values.len; i++ {
		if !m.key_values.has_index(i) {
			continue
		}
		pkey := unsafe { m.key_values.key(i) }
		mut index, mut meta := m.key_to_index(pkey)
		index, meta = m.meta_less(index, meta)
		m.meta_greater(index, meta, u32(i))
	}
}

// reserve ensures that the map can store at least `n` entries without rehashing and without
// regrowing its key/value store: the hash table is the one `n` inserts make (set's load check
// runs before an insert, so entry n is checked at n - 1), and the store holds `n` live entries
// in one allocation. It grew only the table, and one doubling early: the store still began at
// 8 slots and doubled, and a collector that does not free the old block at a realloc kept every
// abandoned store until its next cycle — about as many bytes again as the final one
// (https://github.com/cx-home/cx-private/issues/2052).
pub fn (mut m map) reserve(n u32) {
	if n == 0 {
		m.own()
		return
	}
	if m.metas == map_shared_metas() {
		// an empty map that owns nothing yet: its table and store are made at their final
		// size, the table's shape stepped as expand() steps it (no entry to rehash)
		for (u64(n) - 1) * 5 > u64(m.even_index) * 2 {
			m.even_index = ((m.even_index + 2) << 1) - 2
			if m.cached_hashbits == 0 {
				m.shift += max_cached_hashbits
				m.cached_hashbits = max_cached_hashbits
			} else {
				m.cached_hashbits--
			}
		}
		metasize := int(sizeof(u32) * (m.even_index + 2 + m.extra_metas))
		m.metas = unsafe { &u32(vcalloc_noscan(metasize)) }
		m.key_values = new_dense_array_cap(m.key_bytes, m.value_bytes, if n > 8 {
			int(n)
		} else {
			8
		})
		return
	}
	for (u64(n) - 1) * 5 > u64(m.even_index) * 2 {
		m.expand()
	}
	// a deleted slot is not reused: the store's length counts it
	m.key_values.reserve(int(n) + int(m.key_values.deletes))
}

// cached_rehashd works like rehash. However, instead of rehashing the
// key completely, it uses the bits cached in `metas`.
fn (mut m map) cached_rehash(old_cap u32) {
	old_metas := m.metas
	metasize := int(sizeof(u32) * (m.even_index + 2 + m.extra_metas))
	m.metas = unsafe { &u32(vcalloc_noscan(metasize)) } // the metas hold no pointer: noscan, as at new_map (cx-home/v#56)
	old_extra_metas := m.extra_metas
	for i := u32(0); i <= old_cap + old_extra_metas; i += 2 {
		if unsafe { old_metas[i] } == 0 {
			continue
		}
		old_meta := unsafe { old_metas[i] }
		old_probe_count := ((old_meta >> hashbits) - 1) << 1
		old_index := (i - old_probe_count) & (m.even_index >> 1)
		mut index := (old_index | (old_meta << m.shift)) & m.even_index
		mut meta := (old_meta & hash_mask) | probe_inc
		kv_index := unsafe { old_metas[i + 1] }
		index, meta = m.meta_less(index, meta)
		m.meta_greater(index, meta, kv_index)
	}
	unsafe { free(old_metas) }
}

// get_and_set is used for assignment operators. If the argument-key
// does not exist in the map, it's added to the map along with the zero/default value.
// If the key exists, its respective value is returned.
fn (mut m map) get_and_set(key voidptr, zero voidptr) voidptr {
	for {
		mut index, mut meta := m.key_to_index(key)
		for {
			if meta == unsafe { m.metas[index] } {
				kv_index := int(unsafe { m.metas[index + 1] })
				pkey := unsafe { m.key_values.key(kv_index) }
				if m.key_eq_fn(key, pkey) {
					pval := unsafe { m.key_values.value(kv_index) }
					return unsafe { &u8(pval) }
				}
			}
			index += 2
			meta += probe_inc
			if meta > unsafe { m.metas[index] } {
				break
			}
		}
		// Key not found, insert key with zero-value
		m.set(key, zero)
	}
	return unsafe { nil }
}

// If `key` matches the key of an element in the container,
// the method returns a reference to its mapped value.
// If not, a zero/default value is returned.
fn (m &map) get(key voidptr, zero voidptr) voidptr {
	if m.len == 0 {
		return zero
	}
	mut index, mut meta := m.key_to_index(key)
	for {
		if meta == unsafe { m.metas[index] } {
			kv_index := int(unsafe { m.metas[index + 1] })
			pkey := unsafe { m.key_values.key(kv_index) }
			if m.key_eq_fn(key, pkey) {
				pval := unsafe { m.key_values.value(kv_index) }
				return unsafe { &u8(pval) }
			}
		}
		index += 2
		meta += probe_inc
		if meta > unsafe { m.metas[index] } {
			break
		}
	}
	return zero
}

// If `key` matches the key of an element in the container,
// the method returns a reference to its mapped value.
// If not, a zero pointer is returned.
// This is used in `x := m['key'] or { ... }`
fn (m &map) get_check(key voidptr) voidptr {
	if m.len == 0 {
		return 0
	}
	mut index, mut meta := m.key_to_index(key)
	for {
		if meta == unsafe { m.metas[index] } {
			kv_index := int(unsafe { m.metas[index + 1] })
			pkey := unsafe { m.key_values.key(kv_index) }
			if m.key_eq_fn(key, pkey) {
				pval := unsafe { m.key_values.value(kv_index) }
				return unsafe { &u8(pval) }
			}
		}
		index += 2
		meta += probe_inc
		if meta > unsafe { m.metas[index] } {
			break
		}
	}
	return 0
}

// Checks whether a particular key exists in the map.
fn (m &map) exists(key voidptr) bool {
	if m.len == 0 {
		return false
	}
	mut index, mut meta := m.key_to_index(key)
	for {
		if meta == unsafe { m.metas[index] } {
			kv_index := int(unsafe { m.metas[index + 1] })
			pkey := unsafe { m.key_values.key(kv_index) }
			if m.key_eq_fn(key, pkey) {
				return true
			}
		}
		index += 2
		meta += probe_inc
		if meta > unsafe { m.metas[index] } {
			break
		}
	}
	return false
}

// map_zero_key_bytes / map_zero_value_bytes clear one key or value slot of
// the dense array (cx-home/v#122). Each has ONE constant arm, the slot size
// most maps use there: a 4-byte key (int / u32 / rune), an 8-byte value (a
// pointer, an i64 / u64 / f64). C.memset with a constant size is emitted as one
// store: no typed store, so no reliance on -fno-strict-aliasing. Every other
// size takes vmemset, as the key clear always did. One arm a helper: with
// several constant arms in one function clang sinks them into one libc memset
// call of a selected size, and that call cost the delete loop ~3 %. Every
// other size goes through map_zero_bytes_slow, which is never inlined: two
// inlined vmemset bodies made map.delete too big for clang to inline it into
// its caller, as it does on the base.
@[inline]
fn map_zero_key_bytes(p voidptr, n int) {
	if n == 4 {
		unsafe { C.memset(p, 0, 4) }
	} else {
		map_zero_bytes_slow(p, n)
	}
}

@[inline]
fn map_zero_value_bytes(p voidptr, n int) {
	if n == 8 {
		unsafe { C.memset(p, 0, 8) }
	} else {
		map_zero_bytes_slow(p, n)
	}
}

@[noinline]
fn map_zero_bytes_slow(p voidptr, n int) {
	unsafe { vmemset(p, 0, n) }
}

@[inline]
fn (mut d DenseArray) delete(i int) {
	if i == d.len - 1 {
		d.len--
		d.trim_deleted_tail()
		return
	}
	if d.deletes == 0 {
		d.all_deleted = vcalloc(d.cap) // sets to 0
	}
	d.deletes++
	unsafe {
		d.all_deleted[i] = 1
	}
}

// delete removes the mapping of a particular key from the map.
@[unsafe]
pub fn (mut m map) delete(key voidptr) {
	mut index, mut meta := m.key_to_index(key)
	index, meta = m.meta_less(index, meta)
	// Perform backwards shifting
	for meta == unsafe { m.metas[index] } {
		kv_index := int(unsafe { m.metas[index + 1] })
		pkey := unsafe { m.key_values.key(kv_index) }
		if m.key_eq_fn(key, pkey) {
			for (unsafe { m.metas[index + 2] } >> hashbits) > 1 {
				unsafe {
					m.metas[index] = m.metas[index + 2] - probe_inc
					m.metas[index + 1] = m.metas[index + 3]
				}
				index += 2
			}
			m.len--
			m.key_values.delete(kv_index)
			unsafe {
				m.metas[index] = 0
				m.free_fn(pkey)
				// Mark key as deleted
				map_zero_key_bytes(pkey, m.key_bytes)
				// cx-home/v#122: clear the value with the key. The dense array is
				// compacted only past 32 slots with half of them deleted, so the
				// old value word stayed in a slot the collector scans and kept
				// every deleted value (and all it reaches) alive. Readers skip a
				// deleted slot by all_deleted / len, never by its value bytes. A
				// store of 0 over a pointer word needs no barrier: vgc's card
				// barrier finds pointers added during a concurrent mark
				// (vgc_rescan_dirty_spans at termination), and a copy of the value
				// taken before the delete is on a stack or in an object of its own.
				map_zero_value_bytes(m.key_values.value(kv_index), m.value_bytes)
			}
			if m.key_values.len <= 32 {
				return
			}
			// Clean up key_values if too many have been deleted
			if m.key_values.deletes >= (m.key_values.len >> 1) {
				map_delete_compact(mut m)
			}
			return
		}
		index += 2
		meta += probe_inc
	}
}

// map_delete_compact is the rare compaction path of map.delete, kept out of
// line (cx-home/v#122) so map.delete stays small enough for clang to inline
// into its caller: with the value clear added, the inlined zeros_to_end +
// rehash bodies made it too big, and the call cost the delete loop ~3 %.
@[noinline]
fn map_delete_compact(mut m map) {
	m.key_values.zeros_to_end()
	m.rehash()
}

// keys returns all keys in the map.
pub fn (m &map) keys() array {
	// https://github.com/cx-home/v/issues/121 S1c: a string key's clone allocates;
	// read before the buffer is allocated — a stop inside that allocation ages it
	wb_e := vgc_wb_epoch_read()
	mut keys := __new_array(m.len, 0, m.key_bytes)
	mut item := unsafe { &u8(keys.data) }
	if m.key_values.deletes == 0 {
		for i := 0; i < m.key_values.len; i++ {
			unsafe {
				pkey := m.key_values.key(i)
				m.clone_fn(item, pkey)
				map_fill_after(item, m.key_bytes, wb_e)
				item = item + m.key_bytes
			}
		}
		return keys
	}
	for i := 0; i < m.key_values.len; i++ {
		if !m.key_values.has_index(i) {
			continue
		}
		unsafe {
			pkey := m.key_values.key(i)
			m.clone_fn(item, pkey)
			map_fill_after(item, m.key_bytes, wb_e)
			item = item + m.key_bytes
		}
	}
	return keys
}

// values returns all values in the map.
pub fn (m &map) values() array {
	mut values := __new_array(m.len, 0, m.value_bytes)
	mut item := unsafe { &u8(values.data) }

	if m.key_values.deletes == 0 {
		unsafe {
			vmemcpy(item, m.key_values.values, m.value_bytes * m.key_values.len)
		}
		// https://github.com/cx-home/v/issues/121 S1c: the map names every word until here
		map_fill_done(values.data, m.value_bytes * m.key_values.len)
		return values
	}

	for i := 0; i < m.key_values.len; i++ {
		if !m.key_values.has_index(i) {
			continue
		}
		unsafe {
			pvalue := m.key_values.value(i)
			vmemcpy(item, pvalue, m.value_bytes)
			item = item + m.value_bytes
		}
	}
	map_fill_done(values.data, m.value_bytes * m.len)
	return values
}

// https://github.com/cx-home/v/issues/121 S1c (the size rule; the doc at
// vgc_age_large in vgc_d_vgc.c.v): the call after a fill of n bytes at p made
// without a store barrier, and its form inside a fill whose loop allocates —
// after each store when a stop ran since e (vgc_wb_epoch_read before the loop).
@[inline]
fn map_fill_done(p voidptr, n int) {
	$if vgc_concurrent ? {
		if n > 0 {
			vgc_fill_done(p, usize(n))
		}
	}
}

@[inline]
fn map_fill_after(p voidptr, n int, e usize) {
	$if vgc_concurrent ? {
		vgc_fill_after(p, usize(n), e)
	}
}

// warning: only copies keys, does not clone
@[unsafe]
fn (d &DenseArray) clone() DenseArray {
	res := DenseArray{
		key_bytes:   d.key_bytes
		value_bytes: d.value_bytes
		cap:         d.cap
		len:         d.len
		deletes:     d.deletes
		all_deleted: unsafe { nil }
		values:      unsafe { nil }
		keys:        unsafe { nil }
	}
	unsafe {
		if d.deletes != 0 {
			res.all_deleted = memdup(d.all_deleted, d.cap)
		}
		res.keys = memdup(d.keys, d.cap * d.key_bytes)
		res.values = memdup(d.values, d.cap * d.value_bytes)
	}
	res.note_bufs()
	return res
}

// clone returns a clone of the `map`.
@[unsafe]
pub fn (m &map) clone() map {
	if m.metas == map_shared_metas() {
		return *m
	}
	metasize := int(sizeof(u32) * (m.even_index + 2 + m.extra_metas))
	// https://github.com/cx-home/v/issues/121 S1c: a string key's clone allocates;
	// read before the key buffer is allocated — a stop inside an allocation
	// between that one and the loop ages the buffer too
	wb_e := vgc_wb_epoch_read()
	res := map{
		key_bytes:       m.key_bytes
		value_bytes:     m.value_bytes
		even_index:      m.even_index
		cached_hashbits: m.cached_hashbits
		shift:           m.shift
		key_values:      unsafe { m.key_values.clone() }
		metas:           unsafe { &u32(malloc_noscan(metasize)) }
		extra_metas:     m.extra_metas
		len:             m.len
		has_string_keys: m.has_string_keys
		hash_fn:         m.hash_fn
		key_eq_fn:       m.key_eq_fn
		clone_fn:        m.clone_fn
		free_fn:         m.free_fn
	}
	unsafe { vmemcpy(res.metas, m.metas, metasize) }
	if !m.has_string_keys {
		return res
	}
	// clone keys
	for i in 0 .. m.key_values.len {
		if !m.key_values.has_index(i) {
			continue
		}
		m.clone_fn(res.key_values.key(i), m.key_values.key(i))
		map_fill_after(res.key_values.key(i), m.key_bytes, wb_e)
	}
	return res
}

// free releases all memory resources occupied by the `map`.
@[unsafe]
pub fn (m &map) free() {
	if m.metas != map_shared_metas() {
		unsafe { free(m.metas) }
	}
	unsafe {
		m.metas = nil
	}
	if m.key_values.deletes == 0 {
		for i := 0; i < m.key_values.len; i++ {
			unsafe {
				pkey := m.key_values.key(i)
				m.free_fn(pkey)
				vmemset(pkey, 0, m.key_bytes)
			}
		}
	} else {
		for i := 0; i < m.key_values.len; i++ {
			if !m.key_values.has_index(i) {
				continue
			}
			unsafe {
				pkey := m.key_values.key(i)
				m.free_fn(pkey)
				vmemset(pkey, 0, m.key_bytes)
			}
		}
	}
	unsafe {
		if m.key_values.all_deleted != nil {
			free(m.key_values.all_deleted)
			m.key_values.all_deleted = nil
		}
		if m.key_values.keys != nil {
			free(m.key_values.keys)
			m.key_values.keys = nil
		}
		if m.key_values.values != nil {
			free(m.key_values.values)
			m.key_values.values = nil
		}
		// TODO: the next lines assume that callback functions are static and independent from each particular
		// map instance. Closures may invalidate that assumption, so revisit when RC for closures works.
		m.hash_fn = nil
		m.key_eq_fn = nil
		m.clone_fn = nil
		m.free_fn = nil
		m.key_values.cap = 0
		m.key_values.len = 0
		m.key_values.deletes = 0
		m.even_index = 0
		m.cached_hashbits = 0
		m.shift = 0
		m.extra_metas = 0
		m.has_string_keys = false
		m.len = 0
	}
}
