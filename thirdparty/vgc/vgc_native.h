// vgc_native.h — the collector's ABI for native code linked into a vgc program
// (cx-private NATV-18, the fork side of the cx native linkage; cx-home/v#47).
//
// Native code here is C that is compiled outside V's cgen (cx's s2b emission of
// IR-covered defs, a C library, a callback trampoline) and linked with a V
// runtime built with `-gc e` / `-gc vgc`. V-generated C needs none of this:
// cgen emits the same barrier and registers its own threads.
//
// The four rules, each with the call that keeps it:
//
//  1. THREADS. The collector scans only registered threads. A V thread is
//     registered by its spawn wrapper; any other thread (pthread_create in
//     native code, a library's worker or callback thread) is invisible until it
//     allocates, so an object only it holds is freed under it. Such a thread
//     calls vgc_thread_attach() before it first touches a GC reference, and
//     vgc_thread_detach() (optional: thread exit does it) after its last.
//     Attach after the V runtime is up (main has started); never detach a
//     thread V started, and never detach inside a safe region.
//     A reference a native frame holds is the plain pointer: never masked,
//     tagged, offset past the object or packed. The scan reads words as they
//     are; cc may keep a masked word in a callee-saved register across a wait
//     and unmask it only at the use, and the object is lost (cx-core-code
//     fable/1934-linkage: 8/8 buffers lost that way, deterministically).
//
//  2. FRAMES. On a registered thread every frame is scanned conservatively,
//     native frames included: [sp, stack base] plus the callee-saved registers
//     (captured at the cooperative park, the safe-region entry, or by the
//     suspend fallback). Native code needs no frame maps and no shadow stack.
//     What is NOT scanned: memory from malloc/mmap, another image's data
//     segment (a dlopen'ed library; the main image and everything linked into
//     it statically, libcx.a included, IS scanned), and alternate stacks
//     (makecontext/fibers). A GC reference parked there is pinned with
//     vgc_native_pin(p) and released with exactly one vgc_native_unpin(p).
//
//  3. STORES. A store of a GC reference INTO a GC-heap object (a field, an
//     array element, a map slot) is followed by vgc_native_wb_gate(obj), obj
//     being the address cgen passes for the same store: the struct pointer, or
//     the array's data pointer. Stores to locals, to the stack and to non-GC
//     memory need no barrier. Skipping it is unsound during a concurrent mark
//     and for a permanent-generation object (the reference is missed, the
//     object freed). The gate is one range test on two globals; it calls out
//     only while a concurrent mark runs or the target is in the permanent
//     generation.
//
//  4. BLOCKING. A native call that may block (I/O, a lock, a sleep) and holds
//     no GC reference it will store or carry out may run inside
//     vgc_native_safe_enter() / vgc_native_safe_exit(): the collector then
//     neither waits for nor suspends the thread. A non-blocking native loop
//     needs nothing for soundness: the stop's bounded park wait falls back to
//     suspending it. vgc_native_poll() at a loop back-edge makes it park at
//     the stop instead (the alloc path's cooperative park), so the stop does
//     not wait out the bound: one cached load and one test while no stop is
//     requested. VGC_NATIVE_POLL is defined when the poll is available.
//
// Allocation: pointer-holding objects come from the scanned allocator
// (malloc/vcalloc of the V runtime); a GC reference is never stored in a
// noscan (malloc_noscan) object.
//
// Link check: every unit that includes this header references
// vgc_native_abi_1, so a runtime without this ABI fails at link time, not at
// run time.
#ifndef VGC_NATIVE_H
#define VGC_NATIVE_H
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// 1. threads: 1 = registered by this call, 0 = already registered.
int vgc_thread_attach(void);
void vgc_thread_detach(void);

// 2. roots outside the scanned ranges.
void vgc_native_pin(void* p);
void vgc_native_unpin(void* p);

// 3. the store barrier. The test is cgen's vgc_wb_gate (vlib/v/gen/c/cgen.v,
// held equal by vlib/v/gen/c/vgc_native_header_test.v): [vgc_wb_lo, +vgc_wb_len)
// is empty when no barrier is needed, the permanent generation's range once
// promoted, and the whole address space during a concurrent middle. A store
// whose page's card is set makes no call (cx-home/v#56; the cards by chunk,
// lever 10, below).
extern size_t vgc_wb_lo;
extern size_t vgc_wb_len;
// cx-home/v#56 lever 7: the young range — the runtime's nursery above the bump
// the last stop read; a store into it makes no call (the gate's first test)
extern size_t vgc_young_lo;
extern size_t vgc_young_len;
// cx-home/v#56 lever 10: the cards by 64 MB chunk — vgc_wb_cards is the
// runtime's table of chunk tables (vgc_chunk_cards: one byte a page, 8,192
// a chunk), so a store's card is found from its address by one shift and
// read inline for any arena; the page shift is the runtime's vgc_page_shift.
extern void* vgc_wb_cards;
#define VGC_WB_PAGE_SHIFT 13
// cx-core-code#392 K1: a bit for 64 B (VGC_WB_GRAN_SHIFT), a card byte for
// 512 B (VGC_WB_CARD_SHIFT), the runtime's vgc_wb_gran_shift / vgc_wb_card_shift
#define VGC_WB_GRAN_SHIFT 6
#define VGC_WB_CARD_SHIFT 9
#define VGC_WB_CHUNK_SHIFT 26
#define VGC_WB_CHUNKS 4194304
#define VGC_WB_CHUNK_MASK 131071
void vgc_wb_store(void* obj);
#ifndef VGC_WB_UNLIKELY
  #if defined(_MSC_VER) && !defined(__clang__)
    #define VGC_WB_UNLIKELY(x) (x) // cx-home/v#22: msvc has no __builtin_expect
  #else
    #define VGC_WB_UNLIKELY(x) __builtin_expect(x, 0)
  #endif
#endif
// cx-home/v#56 lever 14: the card read runs out of line (vgc_wb_gate_card), as in
// cgen's vgc_wb_gate: the gate every store carries inline is the two range tests
// and one call.
#ifndef VGC_WB_NOINLINE
  #if defined(_MSC_VER) && !defined(__clang__)
    #define VGC_WB_NOINLINE __declspec(noinline)
  #else
    #define VGC_WB_NOINLINE __attribute__((noinline, unused))
  #endif
#endif
static VGC_WB_NOINLINE void vgc_wb_gate_card(void* p) { unsigned char** t = (unsigned char**)vgc_wb_cards; size_t ci = (size_t)(uintptr_t)p >> VGC_WB_CHUNK_SHIFT; if (t != 0 && ci < VGC_WB_CHUNKS && t[ci] != 0 && (t[ci][((size_t)(uintptr_t)p >> VGC_WB_CARD_SHIFT) & VGC_WB_CHUNK_MASK] & (1u << (((size_t)(uintptr_t)p >> VGC_WB_GRAN_SHIFT) & 7))) != 0) return; vgc_wb_store(p); }
static inline void vgc_native_wb_gate(void* p) { if ((size_t)(uintptr_t)p - vgc_young_lo < vgc_young_len) return; if (VGC_WB_UNLIKELY((size_t)(uintptr_t)p - vgc_wb_lo < vgc_wb_len)) vgc_wb_gate_card(p); }

// 4. blocking regions: gc_safe_region_enter/exit under fixed exported names (a
// V pub fn is static in an object-file build of the runtime, _VOBJECTFILE).
void vgc_native_safe_enter(void);
void vgc_native_safe_exit(void);

// 5. the back-edge poll (rule 4). The flag's address is fixed for the
// process; each unit caches it on first use.
#define VGC_NATIVE_POLL 1
void* vgc_native_stop_flag_addr(void);
void vgc_native_poll_slow(void);
static volatile uint32_t* vgc__native_stop_flag;
static inline void vgc_native_poll(void) {
    volatile uint32_t* f = vgc__native_stop_flag;
    if (__builtin_expect(f == 0, 0)) { f = (volatile uint32_t*)vgc_native_stop_flag_addr(); vgc__native_stop_flag = f; }
    if (__builtin_expect(*f != 0, 0)) vgc_native_poll_slow();
}

// the link-time ABI check
int vgc_native_abi_1(void);
__attribute__((used)) static int (*const vgc__native_abi_ref)(void) = vgc_native_abi_1;

#ifdef __cplusplus
}
#endif
#endif
