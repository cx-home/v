// vgc_platform.h - Platform abstractions for V Garbage Collector
// Translated from Go's runtime GC (golang/go src/runtime/mgc*.go, malloc.go, mheap.go)

#ifndef VGC_PLATFORM_H
#define VGC_PLATFORM_H

// cx-home/v#92: AddressSanitizer. The collector reads stacks, spilled registers
// and the data segment conservatively, word by word, and those words include
// the redzones ASan poisons around stack locals and globals: an instrumented
// read of one aborts the process (a cx built with -fsanitize=address died at
// start-up, 'stack-buffer-overflow READ in vgc_preheap_guard'). VGC_NO_ASAN
// leaves a function uninstrumented; every conservative read goes through one
// (the register-spilling trampolines, the preheap guard, vgc_load_word /
// vgc_load_word_u for the V-side scans, vgc_stack_candidates). Uninstrumented
// functions also keep their locals on the machine stack, which the trampolines'
// jmp_buf anchors need. With detect_stack_use_after_return on, ASan moves an
// instrumented function's escaping locals into fake-stack frames off the
// machine stack; the stack scan follows each word that lands in a live fake
// frame of the thread (vgc_asan_fake_frame; each thread's fake stack is noted
// at registration and at every spill, vgc_asan_note_thread). Without ASan all
// of it compiles to the plain loads it replaced.
#if defined(__has_feature)
  #if __has_feature(address_sanitizer)
    #define VGC_ASAN 1
  #endif
#endif
#if !defined(VGC_ASAN) && defined(__SANITIZE_ADDRESS__)
  #define VGC_ASAN 1
#endif
#if defined(VGC_ASAN)
  #define VGC_NO_ASAN __attribute__((no_sanitize_address, noinline))
#else
  #define VGC_NO_ASAN
#endif

// cx-home/v#74 pieces 1 and 6: under -gc e (not -d vgc_byte_stack_scan) cgen follows the declaration of
// every local clang's SROA can cut off a word with vgc_ss_ref(x, off, word) for the first reference of x
// behind each run of fields narrower than a word (an option's error behind its state byte, its value's
// buffer behind the error's tag and the value's own tag; vgc_shadow.v). SROA cuts a local at the edges of
// its typed accesses; the piece after a narrow field is copied by memcpy and lives in a byte array of
// alignment 1, with x's references at unaligned addresses in it (cx-home/v#60).
// vgc_ss_ref4 / vgc_ss_ref8 make the half word / the word that ends where the reference starts the
// operand of __builtin_constant_p, as a float / a double. That is a read as far as SROA is concerned — one
// it cannot split, so a cut falls where the reference's word starts and the piece that holds the reference
// starts on a word — and it is no code at all: the question is answered "no" late in the pipeline, after
// the passes that cut locals, and the read goes with it. The read covers the last narrow field before the
// reference, so that field and the padding behind it are one piece (no piece of padding to copy on its
// own); x stays in registers and nothing has to be computed where x is declared. (Every shape that put a
// real use of x at its declaration — its address, its words read as pointers, with or without a branch
// around them — cost the interpreter 13 to 30 %; an asm there costs inlining.)
// `word` is the offset the compiler computed for the reference (it chose the cuts by its own layout of
// the type); `off` is the same in C's terms. They must agree, or the build stops.
// The question's only reader is an assumption (clang): `the read plus vgc_ss_unknown is not a constant`.
// Values that only feed an assumption are free to the inliner and are no code, and an assumption is not
// a call that may write memory — a branch around an empty asm was both (a load, a branch and a call
// charged for every escape: cx__mk_scalar, code__is_err_value and 1,200 other call sites of cx were no
// longer inlined, n-body 1.092 against the pinned V). The assumption must hold whatever the local
// holds, or it is undefined behaviour: asked of the read alone it is false wherever the compiler knows
// the local's bytes (a tag stored from a literal) and the function's body is deleted. vgc_ss_unknown is
// a double the compiler cannot know — weak (a link may replace it), and written by vgc_init from the
// stack pointer — so the sum is never a constant and the answer is always "no". (An operand with a
// side effect — a call, a volatile read — makes clang drop the whole assumption, and the read with it.)
// It is hidden: an exported weak definition is one dyld coalesces across every loaded image at each
// launch, and a built cx executable must export none (cx-private#1934, cx-home/v#74 reopened).
// vgc_ss_pin takes &x under a "memory" clobber: x stays whole in its slot and is re-read after every
// call. It is for what the walk cannot place (a C struct, a packed struct).
// tcc and an unoptimised build do not cut; they get no-ops.
__attribute__((weak, visibility("hidden"))) double vgc_ss_unknown;
static inline void vgc_ss_unknown_set(double v) { vgc_ss_unknown = v; }
#if defined(__TINYC__) || !defined(__OPTIMIZE__)
#define vgc_ss_ref4(x, off, word) ((void)0)
#define vgc_ss_ref8(x, off, word) ((void)0)
#define vgc_ss_pin(p) ((void)(p))
#else
#if defined(__clang__)
#define vgc_ss_refn(x, off, word, T, n) do { _Static_assert((off) == (word) && (word) >= 8 && (word) % 8 == 0 && (word) + 8 <= sizeof(x), "vgc_ss_ref: the compiler's layout of this local's type is not C's"); __builtin_assume(!__builtin_constant_p(*(const T*)((const char*)&(x) + (word) - (n)) + (T)vgc_ss_unknown)); } while (0)
#else
#define vgc_ss_refn(x, off, word, T, n) do { _Static_assert((off) == (word) && (word) >= 8 && (word) % 8 == 0 && (word) + 8 <= sizeof(x), "vgc_ss_ref: the compiler's layout of this local's type is not C's"); if (__builtin_constant_p(*(const T*)((const char*)&(x) + (word) - (n)))) { __asm__ __volatile__(""); } } while (0)
#endif
#if defined(__clang__)
/* The reference's own word, read as a pointer (word = where the reference starts; the half word / the
   word before it, read as a float / a double, was the shape until 11-22). To SROA a pointer read is as
   unsplittable as a double, and a typed pointer access at the reference's word makes its slice a pointer
   slot — aligned, or promoted — whatever the narrow fields before it do; the piece before the reference
   is then an integer piece (a tag byte or a string's is_lit and its padding, read back through integer
   registers), where the float / double read left a floating-point piece that every read of the tag paid
   for with a move between the register files (k-nucleotide 1.076 as a float against 1.062 as a pointer,
   kn5 / kn9 / kn10 11-22). The read is at word, never at the local's first byte: a read of the parameter's
   first word at a function's entry is a second read of the tag's address to clang's inliner, five points
   that keep cx.Node.scalar_value (cost 220, threshold 225) out of line at 1,192 call sites against 107
   (kn15–18, 11-22); a read at word costs it nothing (vgc_shadow_stack_cost_test). */
#define vgc_ss_refp(x, off, word) do { _Static_assert((off) == (word) && (word) >= 8 && (word) % 8 == 0 && (word) + 8 <= sizeof(x), "vgc_ss_ref: the compiler's layout of this local's type is not C's"); __builtin_assume(!__builtin_constant_p((uintptr_t)*(void *const *)((const char*)&(x) + (word)) + (uintptr_t)(long long)vgc_ss_unknown)); } while (0)
#define vgc_ss_ref4(x, off, word) vgc_ss_refp(x, off, word)
#define vgc_ss_ref8(x, off, word) vgc_ss_refp(x, off, word)
#else
#define vgc_ss_ref4(x, off, word) vgc_ss_refn(x, off, word, float, 4)
#define vgc_ss_ref8(x, off, word) vgc_ss_refn(x, off, word, double, 8)
#endif
#define vgc_ss_pin(p) __asm__ __volatile__("" : : "r"(p) : "memory")
#endif

#include <stdint.h>
#include <string.h>
#include <stdio.h>
#include <stdlib.h> // abort (span-registry-full hard fail in vgc_span_alloc)

// cx-home/v#92: the conservative scans' word reads (VGC_NO_ASAN doc above).
// vgc_load_word reads the aligned word at a, vgc_load_word_u the word at any
// byte offset; neither is checked by ASan. vgc_asan_on answers 1 in an ASan
// build, a constant the V side branches on.
#if defined(VGC_ASAN)
  VGC_NO_ASAN static uintptr_t vgc_load_word(uintptr_t a) { return *(const uintptr_t*)a; }
  VGC_NO_ASAN static uintptr_t vgc_load_word_u(uintptr_t a) {
      uintptr_t v;
      __builtin_memcpy(&v, (const void*)a, sizeof(v));
      return v;
  }
  static inline int vgc_asan_on(void) { return 1; }
#else
  // always inlined: an unoptimised build (v test's -O0) would otherwise make each
  // read a call whose frame keeps the scanned address in the dead stack below
  // the scan (the cx-home/v#51 class); inlined, the read is the plain load the
  // V code had
  #if defined(__GNUC__) || defined(__clang__)
    #define VGC_LOAD_INLINE __attribute__((always_inline)) static inline
  #else
    #define VGC_LOAD_INLINE static inline
  #endif
  VGC_LOAD_INLINE uintptr_t vgc_load_word(uintptr_t a) { return *(const uintptr_t*)a; }
  VGC_LOAD_INLINE uintptr_t vgc_load_word_u(uintptr_t a) {
      uintptr_t v;
      memcpy(&v, (const void*)a, sizeof(v));
      return v;
  }
  static inline int vgc_asan_on(void) { return 0; }
#endif
static inline void vgc_asan_note_thread(int idx); // cx-home/v#92, defined beside vgc_susp_at

static inline void vgc_say(uint64_t tag, uint64_t v); // defined below (diagnostics section)
// VGC_V_EXPORT: the linkage V gives an @[export] fn (VV_EXP: dllexport on
// Windows). A declaration here must carry it too — msvc refuses a dllexport
// definition after a plain declaration (C2375, cx-home/v#22).
#if defined(_WIN32) || defined(__CYGWIN__)
  #define VGC_V_EXPORT __declspec(dllexport)
#else
  #define VGC_V_EXPORT
#endif
// vgc_ull: a u64 as unsigned long long, the type a %llu conversion reads — u64
// (uint64_t) is unsigned long on LP64 Linux and the BSDs, which -Wformat refuses
// under -cstrict (the out-of-memory report in vgc_d_vgc.c.v).
static inline unsigned long long vgc_ull(uint64_t v) { return (unsigned long long)v; }

// ============================================================
// Global / BSS data-segment roots
// V `__global` variables (e.g. rand.default_rng, and any user global holding a
// heap pointer) compile to C globals in writable data segments. The collector
// must scan them as roots; otherwise an object reachable ONLY through a global
// is reclaimed, and code that later touches it (e.g. a module's at-exit
// _deinit) dereferences freed memory -> SIGSEGV. Boehm scans the data/bss
// segments for exactly this reason.
//
// TWO images are scanned (deduplicated when they are the same):
//   1. The MAIN executable (image 0 / the first dl_iterate_phdr object) — an
//      embedder that stores a V-handed handle (cx table reader/writer, events
//      writer, ...) in one of ITS globals keeps that object alive, matching
//      the Boehm root behavior the C ABI contract was written against.
//   2. The image CONTAINING THE VGC RUNTIME ITSELF, located via dladdr on a
//      static marker. When V code ships as a SHARED LIBRARY (-shared, e.g.
//      libcx), every V `__global` lives in the dylib's data segment, not the
//      main executable's — scanning only image 0 reclaimed objects reachable
//      only through those globals (rand.default_rng UAF in the dylib's
//      at-exit _deinit; cx abi-gc-gate pins the class).
// Data + bss both covered: getsegmentdata's size is the segment vmsize and
// p_memsz spans .bss. (vgc's own globals — vgc_heap.allspans/caches/central —
// hold pointers to span STRUCTS allocated outside the GC arenas, which
// vgc_shade ignores, so scanning them cannot over-retain heap objects.)
// ============================================================
#if defined(__APPLE__)
  #include <mach-o/dyld.h>
  #include <mach-o/getsect.h>
  #include <dlfcn.h>
  static char vgc__image_marker; // dladdr anchor: resolves to the image carrying THIS vgc
  static int vgc__image_segments(const struct mach_header_64* mh, uintptr_t* los,
                                 uintptr_t* his, int max_ranges, int n) {
      // cx-home/v#15: __DATA_CONST is not a root range. dyld writes its pointers
      // (the GOT, const tables of addresses into __TEXT/__DATA) during the image's
      // fixups and then maps the segment read-only before any initializer runs,
      // so no store made after vgc's arenas exist can put a heap address there.
      // Scanned, it was ~208 KB of conservative words on every cycle.
      static const char* const seg_names[] = {"__DATA", "__DATA_DIRTY"};
      for (int i = 0; i < 2 && n < max_ranges; i++) {
          unsigned long sz = 0;
          uint8_t* p = getsegmentdata(mh, seg_names[i], &sz);
          if (p != 0 && sz > 0) {
              los[n] = (uintptr_t)p;
              his[n] = (uintptr_t)p + (uintptr_t)sz;
              n++;
          }
      }
      return n;
  }
  static inline int vgc_data_segments(uintptr_t* los, uintptr_t* his, int max_ranges) {
      const struct mach_header_64* mh0 = (const struct mach_header_64*)_dyld_get_image_header(0);
      int n = 0;
      if (mh0 != 0) {
          n = vgc__image_segments(mh0, los, his, max_ranges, n);
      }
      Dl_info info;
      if (dladdr((const void*)&vgc__image_marker, &info) != 0 && info.dli_fbase != 0
          && info.dli_fbase != (const void*)mh0) {
          n = vgc__image_segments((const struct mach_header_64*)info.dli_fbase, los, his,
                                  max_ranges, n);
      }
      return n;
  }
#elif defined(__linux__) || defined(__FreeBSD__) || defined(__NetBSD__) || defined(__OpenBSD__) || defined(__DragonFly__)
  // Linux and the ELF BSDs: dl_iterate_phdr (the ELF analog of mach-o
  // getsegmentdata). The BSDs answered NO data segment before (the #else
  // below), so a heap object reachable only from a global or a const — a
  // const map, a cached table — was never marked and was freed under its
  // owner (cx-private#1856's FreeBSD reds: "map.hash_fn is nil" in the fmt
  // tests, "math.big: Invalid character" in check_math). p_memsz —
  // NOT p_filesz — is used so the range spans .bss (zero-initialized globals
  // live there, and a heap pointer parked in an uninitialized-at-link global
  // must still be scanned). dl_iterate_phdr's FIRST callback is always the main
  // program object (dlpi_name == ""); iteration continues so the object whose
  // PT_LOAD range covers the marker (the V shared library, when vgc rides in
  // one) is collected too. dl_iterate_phdr takes the loader lock, but the
  // collector calls this with the world stopped during a RARE backstop cycle,
  // not from a signal handler, so it is safe here.
  #if defined(__TINYC__) && defined(__linux__)
    // glibc's <bits/link.h> declares an x86-64 register struct with __int128_t,
    // which tcc does not parse ("';' expected (got __int128_t)"), so under tcc
    // no vgc program built on Linux (cx-private#1889). Take the ELF types from
    // <elf.h> and declare the leading fields of dl_phdr_info — the only ones
    // read below; glibc and musl lay them out alike and the struct is reached
    // through the callback's pointer only — and dl_iterate_phdr itself.
    #include <elf.h>
    #if !defined(ElfW)
      #if UINTPTR_MAX > 0xffffffffu
        #define ElfW(type) Elf64_##type
      #else
        #define ElfW(type) Elf32_##type
      #endif
    #endif
    struct dl_phdr_info {
        ElfW(Addr) dlpi_addr;
        const char* dlpi_name;
        const ElfW(Phdr)* dlpi_phdr;
        ElfW(Half) dlpi_phnum;
    };
    extern int dl_iterate_phdr(int (*callback)(struct dl_phdr_info*, size_t, void*), void* data);
  #else
    #include <link.h>
  #endif
  #if !defined(ElfW)
    #define ElfW(type) Elf_##type // the BSDs' <link.h> names the native-width ELF types Elf_*
  #endif
  static char vgc__image_marker; // dl_iterate_phdr anchor: the image carrying THIS vgc
  typedef struct { uintptr_t* los; uintptr_t* his; int max; int n; int idx; uintptr_t marker; } vgc_seg_ctx;
  static int vgc__phdr_cb(struct dl_phdr_info* info, size_t size, void* data) {
      (void)size;
      vgc_seg_ctx* ctx = (vgc_seg_ctx*)data;
      int is_main = (ctx->idx == 0);
      ctx->idx++;
      int contains_marker = 0;
      for (int i = 0; i < info->dlpi_phnum; i++) {
          const ElfW(Phdr)* ph = &info->dlpi_phdr[i];
          if (ph->p_type != PT_LOAD) continue;
          uintptr_t lo = (uintptr_t)info->dlpi_addr + (uintptr_t)ph->p_vaddr;
          if (ctx->marker >= lo && ctx->marker < lo + (uintptr_t)ph->p_memsz) {
              contains_marker = 1;
              break;
          }
      }
      if (!is_main && !contains_marker) return 0; // keep iterating
      for (int i = 0; i < info->dlpi_phnum && ctx->n < ctx->max; i++) {
          const ElfW(Phdr)* ph = &info->dlpi_phdr[i];
          if (ph->p_type != PT_LOAD) continue;
          if (!(ph->p_flags & PF_W)) continue; // writable (data + bss) only
          uintptr_t lo = (uintptr_t)info->dlpi_addr + (uintptr_t)ph->p_vaddr;
          uintptr_t hi = lo + (uintptr_t)ph->p_memsz; // memsz spans bss
          ctx->los[ctx->n] = lo;
          ctx->his[ctx->n] = hi;
          ctx->n++;
      }
      return 0; // continue: main comes first, the marker image may come later
  }
  static inline int vgc_data_segments(uintptr_t* los, uintptr_t* his, int max_ranges) {
      vgc_seg_ctx ctx = { los, his, max_ranges, 0, 0, (uintptr_t)&vgc__image_marker };
      dl_iterate_phdr(vgc__phdr_cb, &ctx);
      return ctx.n;
  }
#elif defined(_WIN32)
  // Windows (cx-home/v#20): the writable sections of the PE images — the
  // program's and, when vgc rides in a DLL, the one holding this marker
  // (VirtualQuery's AllocationBase of an address in an image is its HMODULE).
  // Misc.VirtualSize spans the zero-filled tail (.bss). Windows answered NO
  // data segment before (the #else below), so a heap object reachable only from
  // a global — vgc_heap's own per-thread caches among them — was never marked:
  // the tiny-cursor guard fired (0x717e, "TINY cursor span recycled") and
  // mt_sound faulted at exit after bad=0 on windows-2025.
  #ifndef WIN32_LEAN_AND_MEAN
    #define WIN32_LEAN_AND_MEAN
  #endif
  #include <windows.h>
  static char vgc__image_marker;
  static inline int vgc__pe_segments(const uint8_t* base, uintptr_t* los, uintptr_t* his, int max, int n) {
      const IMAGE_DOS_HEADER* dos = (const IMAGE_DOS_HEADER*)base;
      if (base == 0 || dos->e_magic != IMAGE_DOS_SIGNATURE) return n;
      const IMAGE_NT_HEADERS* nt = (const IMAGE_NT_HEADERS*)(base + dos->e_lfanew);
      if (nt->Signature != IMAGE_NT_SIGNATURE) return n;
      const IMAGE_SECTION_HEADER* sec = (const IMAGE_SECTION_HEADER*)((const uint8_t*)&nt->OptionalHeader
                                         + nt->FileHeader.SizeOfOptionalHeader);
      for (int i = 0; i < (int)nt->FileHeader.NumberOfSections && n < max; i++) {
          if (!(sec[i].Characteristics & IMAGE_SCN_MEM_WRITE)) continue;
          uintptr_t sz = sec[i].Misc.VirtualSize ? sec[i].Misc.VirtualSize : sec[i].SizeOfRawData;
          if (sz == 0) continue;
          los[n] = (uintptr_t)base + (uintptr_t)sec[i].VirtualAddress;
          his[n] = los[n] + sz;
          n++;
      }
      return n;
  }
  static inline int vgc_data_segments(uintptr_t* los, uintptr_t* his, int max_ranges) {
      const uint8_t* exe = (const uint8_t*)GetModuleHandleA(NULL);
      int n = vgc__pe_segments(exe, los, his, max_ranges, 0);
      MEMORY_BASIC_INFORMATION mbi;
      if (VirtualQuery((const void*)&vgc__image_marker, &mbi, sizeof(mbi)) != 0) {
          const uint8_t* self = (const uint8_t*)mbi.AllocationBase;
          if (self != 0 && self != exe) n = vgc__pe_segments(self, los, his, max_ranges, n);
      }
      return n;
  }
#else
  // Other platforms: not yet implemented.
  static inline int vgc_data_segments(uintptr_t* los, uintptr_t* his, int max_ranges) {
      (void)los; (void)his; (void)max_ranges;
      return 0;
  }
#endif

// ============================================================
// The vnoscan section (cx-home/cx-core-code#278): the storage cgen gives every
// V const and `__global` of a pointer-free type (Gen.vgc_noscan_storage) —
// integers the data-segment scan must not read as references. Its range in
// each image, for vgc_scan_data_range's exclusions; cached by
// vgc_cache_data_segments at init (the mach-o lookup takes the loader lock,
// like vgc_data_segments). mach-o: section __vnoscan of segment __DATA (so it
// sits inside the scanned segment and is cut out by range), in the main
// executable and in the image carrying vgc. ELF: the section is named
// `vnoscan` — a C identifier, so GNU ld and lld define __start_vnoscan and
// __stop_vnoscan around it (weak here: a program with no such const, or a
// linker that does not provide them, answers no range and scans as before).
// Elsewhere: no range (the section attribute is not emitted there either).
// https://github.com/cx-home/v/issues/133: fixed arrays of pointer-free
// elements live there too, and on mach-o the zero-initialised ones sit in a
// zero-filled section of their own, __DATA,__vnoscanz (no file bytes). The
// tables with initial values have theirs too (__vnoscant; ELF `vnoscant`), so
// the scalars of `vnoscan` stay together in a few pages. Up to three ranges
// an image; the callers' tables hold four, and a range past that is scanned
// as it was before.
// ============================================================
#if defined(__APPLE__)
  static inline int vgc__image_noscan(const struct mach_header_64* mh, uintptr_t* los,
                                      uintptr_t* his, int max_ranges, int n) {
      static const char* const names[3] = {"__vnoscan", "__vnoscant", "__vnoscanz"};
      if (mh == 0) return n;
      for (int k = 0; k < 3 && n < max_ranges; k++) {
          unsigned long sz = 0;
          uint8_t* p = getsectiondata(mh, "__DATA", names[k], &sz);
          if (p != 0 && sz > 0) {
              los[n] = (uintptr_t)p;
              his[n] = (uintptr_t)p + (uintptr_t)sz;
              n++;
          }
      }
      return n;
  }
  static inline int vgc_noscan_ranges(uintptr_t* los, uintptr_t* his, int max_ranges) {
      const struct mach_header_64* exe = (const struct mach_header_64*)_dyld_get_image_header(0);
      int n = vgc__image_noscan(exe, los, his, max_ranges, 0);
      Dl_info info;
      if (dladdr((const void*)&vgc__image_marker, &info) != 0 && info.dli_fbase != 0
          && info.dli_fbase != (const void*)exe) {
          n = vgc__image_noscan((const struct mach_header_64*)info.dli_fbase, los, his, max_ranges, n);
      }
      return n;
  }
#elif defined(__linux__) || defined(__FreeBSD__) || defined(__NetBSD__) || defined(__OpenBSD__) || defined(__DragonFly__)
  extern char __start_vnoscan[] __attribute__((weak));
  extern char __stop_vnoscan[] __attribute__((weak));
  extern char __start_vnoscant[] __attribute__((weak));
  extern char __stop_vnoscant[] __attribute__((weak));
  // https://github.com/cx-home/v/issues/133: the zero tables sit in .bss.vnoscanz,
  // a no-bits section (in `vnoscan` they cost their size in the file), which the
  // linker folds into .bss; cgen writes vgc_noscanz_bounds, the lowest address
  // and the highest end among them (weak: a program with none defines none).
  extern void vgc_noscanz_bounds(uintptr_t* lo, uintptr_t* hi) __attribute__((weak));
  static inline int vgc_noscan_ranges(uintptr_t* los, uintptr_t* his, int max_ranges) {
      int n = 0;
      if (n < max_ranges && &__start_vnoscan[0] != 0 && &__stop_vnoscan[0] != 0
          && (uintptr_t)__stop_vnoscan > (uintptr_t)__start_vnoscan) {
          los[n] = (uintptr_t)__start_vnoscan;
          his[n] = (uintptr_t)__stop_vnoscan;
          n++;
      }
      if (n < max_ranges && &__start_vnoscant[0] != 0 && &__stop_vnoscant[0] != 0
          && (uintptr_t)__stop_vnoscant > (uintptr_t)__start_vnoscant) {
          los[n] = (uintptr_t)__start_vnoscant;
          his[n] = (uintptr_t)__stop_vnoscant;
          n++;
      }
      if (n < max_ranges && vgc_noscanz_bounds != 0) {
          uintptr_t a = 0, b = 0;
          vgc_noscanz_bounds(&a, &b);
          if (b > a) {
              los[n] = a;
              his[n] = b;
              n++;
          }
      }
      return n;
  }
#else
  static inline int vgc_noscan_ranges(uintptr_t* los, uintptr_t* his, int max_ranges) {
      (void)los; (void)his; (void)max_ranges;
      return 0;
  }
#endif

// ============================================================
// Thread-local storage
// ============================================================
#if (defined(__TINYC__) || defined(VGC_FORCE_TLS_BY_KEY) || defined(__APPLE__)) && !defined(_WIN32)
  // cx-home/v#77: macOS takes this path under every compiler. A __thread variable
  // there is a dyld thread-local variable, and dyld mallocs the image's block on
  // each thread's first access — the only libc allocation a -gc e thread makes,
  // which the nano allocator spread over per-CPU blocks (~350 KB resident for
  // the plain probe's 200 threads on an M5 Max; vgc_thread_tls_malloc_test). A
  // pthread key's value lives in the thread's own TSD slots.
  // tcc has no working __thread off Windows: on Linux it does not parse it
  // ("';' expected (got int)", cx-private#1889), and where it compiles it the
  // variable is not per-thread, so every thread read and wrote ONE cache index
  // — threads took each other's mcache and stack range, and the root scan of a
  // threaded tcc program faulted in vgc_mark_roots (FreeBSD's tcc lane: vtest's
  // runners, check_math; cx-private#1887). Under tcc the two per-thread words
  // live in pthread keys instead (NULL = the -1 / 0 initial values).
  // -DVGC_FORCE_TLS_BY_KEY takes this path under any compiler (to test it).
  #include <pthread.h>
  #define VGC_TLS_BY_KEY 1
  static pthread_key_t _vgc_key_cache_idx;
  static pthread_key_t _vgc_key_alloc_held;
  static pthread_once_t _vgc_tls_once = PTHREAD_ONCE_INIT;
  #if defined(__APPLE__) && !defined(__TINYC__)
  // The allocator reads the index several times an allocation: past the first
  // initialisation the read is one acquire load and the thread's TSD slot read
  // inline — the base register libpthread's own pthread_getspecific reads
  // (_os_tsd_get_direct: TPIDRRO_EL0 on arm64, %gs on x86_64; the Go runtime
  // reads its g the same way on darwin). Through pthread_once and the
  // pthread_getspecific call the alloc loop ran 12–33 % slower than __thread.
  static volatile int _vgc_tls_ready = 0;
  static inline void* _vgc_tsd_get(pthread_key_t k) {
    #if defined(__aarch64__) || defined(__arm64__)
      uintptr_t tsd;
      __asm__("mrs %0, TPIDRRO_EL0" : "=r"(tsd));
      return ((void**)(tsd & ~(uintptr_t)7))[k];
    #elif defined(__x86_64__)
      void* v;
      __asm__("mov %%gs:%1, %0" : "=r"(v) : "m"(*(void**)((uintptr_t)k * sizeof(void*))));
      return v;
    #else
      return pthread_getspecific(k);
    #endif
  }
  #endif
  static void _vgc_tls_init(void) {
      pthread_key_create(&_vgc_key_cache_idx, 0);
      pthread_key_create(&_vgc_key_alloc_held, 0);
  #if defined(__APPLE__) && !defined(__TINYC__)
      __atomic_store_n(&_vgc_tls_ready, 1, __ATOMIC_RELEASE);
  #endif
  }
  static inline int vgc_get_cache_idx(void) {
  #if defined(__APPLE__) && !defined(__TINYC__)
      if (__builtin_expect(__atomic_load_n(&_vgc_tls_ready, __ATOMIC_ACQUIRE) == 0, 0))
  #endif
      pthread_once(&_vgc_tls_once, _vgc_tls_init);
  #if defined(__APPLE__) && !defined(__TINYC__)
      return (int)(intptr_t)_vgc_tsd_get(_vgc_key_cache_idx) - 1;
  #else
      return (int)(intptr_t)pthread_getspecific(_vgc_key_cache_idx) - 1;
  #endif
  }
  static inline void vgc_set_cache_idx(int idx) {
      pthread_once(&_vgc_tls_once, _vgc_tls_init);
      pthread_setspecific(_vgc_key_cache_idx, (void*)(intptr_t)(idx + 1));
  }
#elif defined(__TINYC__) && defined(_WIN32)
  // cx-home/v#20: tcc on Windows has no thread-local storage class, so the two
  // per-thread words live in Win32 TLS slots (NULL = the -1 / 0 initial values).
  #ifndef WIN32_LEAN_AND_MEAN
    #define WIN32_LEAN_AND_MEAN
  #endif
  #include <windows.h>
  #define VGC_TLS_BY_WINKEY 1
  static volatile LONG _vgc_tls_state = 0; // 0 = unset, 1 = allocating, 2 = ready
  static DWORD _vgc_tls_cache_idx = 0;
  static DWORD _vgc_tls_alloc_held = 0;
  static inline void _vgc_tls_ready(void) {
      if (InterlockedCompareExchange(&_vgc_tls_state, 1, 0) == 0) {
          _vgc_tls_cache_idx = TlsAlloc();
          _vgc_tls_alloc_held = TlsAlloc();
          InterlockedExchange(&_vgc_tls_state, 2);
      }
      while (InterlockedCompareExchange(&_vgc_tls_state, 2, 2) != 2) Sleep(0);
  }
  static inline int vgc_get_cache_idx(void) {
      _vgc_tls_ready();
      return (int)(intptr_t)TlsGetValue(_vgc_tls_cache_idx) - 1;
  }
  static inline void vgc_set_cache_idx(int idx) {
      _vgc_tls_ready();
      TlsSetValue(_vgc_tls_cache_idx, (void*)(intptr_t)(idx + 1));
  }
  #if defined(__APPLE__) && !defined(__TINYC__)
    // The diagnostic per-thread words below (vgc_perturb's draw) stay __thread:
    // dyld instantiates the block only when a thread first touches one.
    #define VGC_TLS __thread
  #endif
#else
  // cx-home/v#20: only msvc reads __declspec(thread). mingw gcc and clang IGNORE
  // the attribute (a warning V's -w hides), so _vgc_cache_idx was ONE process
  // global: a spawned thread read the main thread's index, never registered a
  // slot of its own and rewrote slot 0's stack range with its own SP — the
  // root scan then walked from the main stack's top to the new thread's SP and
  // the first collection off the main thread never finished on windows-2025.
  #if defined(_WIN32) && defined(_MSC_VER)
    #define VGC_TLS __declspec(thread)
  #else
    #define VGC_TLS __thread
  #endif
  static VGC_TLS int _vgc_cache_idx = -1;
  static inline int vgc_get_cache_idx(void) { return _vgc_cache_idx; }
  static inline void vgc_set_cache_idx(int idx) { _vgc_cache_idx = idx; }
#endif

// DEBUG/BASELINE (-d vgc_coarse_alloc): a per-thread re-entrancy guard so the
// coarse allocator lock is taken only at the OUTERMOST malloc/free/realloc entry
// (realloc nests malloc+free). vgc_alloc_try_enter returns 1 iff this thread is
// not already inside the locked region (caller must then lock); vgc_alloc_exit
// clears it. Lets us serialize ALL mutator allocation to confirm a residual
// crash is an allocator data race + provide a known-correct baseline.
#ifdef VGC_TLS_BY_KEY
static inline int vgc_alloc_try_enter(void) {
    pthread_once(&_vgc_tls_once, _vgc_tls_init);
    if (pthread_getspecific(_vgc_key_alloc_held)) return 0;
    pthread_setspecific(_vgc_key_alloc_held, (void*)1);
    return 1;
}
static inline void vgc_alloc_exit(void) { pthread_setspecific(_vgc_key_alloc_held, 0); }
#elif defined(VGC_TLS_BY_WINKEY)
static inline int vgc_alloc_try_enter(void) {
    _vgc_tls_ready();
    if (TlsGetValue(_vgc_tls_alloc_held)) return 0;
    TlsSetValue(_vgc_tls_alloc_held, (void*)1);
    return 1;
}
static inline void vgc_alloc_exit(void) { TlsSetValue(_vgc_tls_alloc_held, 0); }
#else
static VGC_TLS int _vgc_alloc_held = 0;
static inline int vgc_alloc_try_enter(void) { if (_vgc_alloc_held) return 0; _vgc_alloc_held = 1; return 1; }
static inline void vgc_alloc_exit(void) { _vgc_alloc_held = 0; }
#endif

// ============================================================
// Atomic operations
// ============================================================
#if defined(__TINYC__) && defined(__x86_64__)
  // TCC on x86-64: the lock-prefixed instructions themselves, through tcc's
  // GNU inline assembler — no runtime symbol. tcc has no __sync builtins of
  // its own (each is an ordinary call), and FreeBSD's tcc links no library
  // that defines them, so every vgc program failed to link there with
  // "unresolved reference to '__sync_synchronize'" (and the add/sub/or/and/CAS
  // twins) and V fell back to cc (cx-private#1856). Semantics are the __sync
  // ones this branch replaces: full barriers, add/sub answer the NEW value,
  // fetch_or/fetch_and the OLD byte, CAS a bool, exchange the old word.
  static inline void vgc__tcc_fence(void) { __asm__ __volatile__("mfence" : : : "memory"); }
  static inline uint64_t vgc__tcc_xadd_u64(volatile uint64_t* p, uint64_t v) {
      __asm__ __volatile__("lock; xaddq %0, %1" : "+r"(v), "+m"(*p) : : "memory");
      return v;
  }
  static inline uint32_t vgc__tcc_xadd_u32(volatile uint32_t* p, uint32_t v) {
      __asm__ __volatile__("lock; xaddl %0, %1" : "+r"(v), "+m"(*p) : : "memory");
      return v;
  }
  static inline int vgc__tcc_cas_u8(volatile uint8_t* p, uint8_t expected, uint8_t desired) {
      uint8_t prev;
      __asm__ __volatile__("lock; cmpxchgb %2, %1" : "=a"(prev), "+m"(*p) : "q"(desired), "0"(expected) : "memory");
      return prev == expected;
  }
  static inline int vgc__tcc_cas_u32(volatile uint32_t* p, uint32_t expected, uint32_t desired) {
      uint32_t prev;
      __asm__ __volatile__("lock; cmpxchgl %2, %1" : "=a"(prev), "+m"(*p) : "r"(desired), "0"(expected) : "memory");
      return prev == expected;
  }
  static inline int vgc__tcc_cas_u64(volatile uint64_t* p, uint64_t expected, uint64_t desired) {
      uint64_t prev;
      __asm__ __volatile__("lock; cmpxchgq %2, %1" : "=a"(prev), "+m"(*p) : "r"(desired), "0"(expected) : "memory");
      return prev == expected;
  }
  static inline uint32_t vgc__tcc_xchg_u32(volatile uint32_t* p, uint32_t v) {
      __asm__ __volatile__("xchgl %0, %1" : "+r"(v), "+m"(*p) : : "memory");
      return v;
  }
  static inline uint8_t vgc__tcc_fetch_or_u8(volatile uint8_t* p, uint8_t v) {
      uint8_t old;
      do { old = *p; } while (!vgc__tcc_cas_u8(p, old, (uint8_t)(old | v)));
      return old;
  }
  static inline uint8_t vgc__tcc_fetch_and_u8(volatile uint8_t* p, uint8_t v) {
      uint8_t old;
      do { old = *p; } while (!vgc__tcc_cas_u8(p, old, (uint8_t)(old & v)));
      return old;
  }
  #define vgc_atomic_load_u32(ptr) (*(volatile uint32_t*)(ptr))
  #define vgc_atomic_store_u32(ptr, val) do { *(volatile uint32_t*)(ptr) = (val); vgc__tcc_fence(); } while(0)
  #define vgc_atomic_load_u64(ptr) (*(volatile uint64_t*)(ptr))
  #define vgc_atomic_store_u64(ptr, val) do { *(volatile uint64_t*)(ptr) = (val); vgc__tcc_fence(); } while(0)
  #define vgc_atomic_add_u64(ptr, val) (vgc__tcc_xadd_u64((volatile uint64_t*)(ptr), (uint64_t)(val)) + (uint64_t)(val))
  #define vgc_atomic_sub_u64(ptr, val) (vgc__tcc_xadd_u64((volatile uint64_t*)(ptr), (uint64_t)0 - (uint64_t)(val)) - (uint64_t)(val))
  #define vgc_atomic_add_u32(ptr, val) (vgc__tcc_xadd_u32((volatile uint32_t*)(ptr), (uint32_t)(val)) + (uint32_t)(val))
  #define vgc_atomic_sub_u32(ptr, val) (vgc__tcc_xadd_u32((volatile uint32_t*)(ptr), (uint32_t)0 - (uint32_t)(val)) - (uint32_t)(val))
  #define vgc_atomic_fetch_or_u8(ptr, val) vgc__tcc_fetch_or_u8((volatile uint8_t*)(ptr), (uint8_t)(val))
  #define vgc_atomic_fetch_and_u8(ptr, val) vgc__tcc_fetch_and_u8((volatile uint8_t*)(ptr), (uint8_t)(val))
  #define vgc_atomic_load_u16(ptr) (*(volatile uint16_t*)(ptr))
  #define vgc_atomic_store_u16(ptr, val) do { *(volatile uint16_t*)(ptr) = (val); vgc__tcc_fence(); } while(0)
  #define vgc_atomic_cas_u32(ptr, expected, desired) vgc__tcc_cas_u32((volatile uint32_t*)(ptr), *(expected), (uint32_t)(desired))
  #define vgc_atomic_cas_u64(ptr, expected, desired) vgc__tcc_cas_u64((volatile uint64_t*)(ptr), *(expected), (uint64_t)(desired))
  #define vgc_atomic_exchange_u32(ptr, val) vgc__tcc_xchg_u32((volatile uint32_t*)(ptr), (uint32_t)(val))
  #define vgc_atomic_fence() vgc__tcc_fence()
#elif defined(__TINYC__)
  // TCC elsewhere (arm64): use __sync builtins
  #define vgc_atomic_load_u32(ptr) (*(volatile uint32_t*)(ptr))
  #define vgc_atomic_store_u32(ptr, val) do { *(volatile uint32_t*)(ptr) = (val); __sync_synchronize(); } while(0)
  #define vgc_atomic_load_u64(ptr) (*(volatile uint64_t*)(ptr))
  #define vgc_atomic_store_u64(ptr, val) do { *(volatile uint64_t*)(ptr) = (val); __sync_synchronize(); } while(0)
  #define vgc_atomic_add_u64(ptr, val) __sync_add_and_fetch((volatile uint64_t*)(ptr), (uint64_t)(val))
  #define vgc_atomic_sub_u64(ptr, val) __sync_sub_and_fetch((volatile uint64_t*)(ptr), (uint64_t)(val))
  #define vgc_atomic_add_u32(ptr, val) __sync_add_and_fetch((volatile uint32_t*)(ptr), (uint32_t)(val))
  #define vgc_atomic_sub_u32(ptr, val) __sync_sub_and_fetch((volatile uint32_t*)(ptr), (uint32_t)(val))
  #define vgc_atomic_fetch_or_u8(ptr, val) __sync_fetch_and_or((volatile uint8_t*)(ptr), (uint8_t)(val))
  #define vgc_atomic_fetch_and_u8(ptr, val) __sync_fetch_and_and((volatile uint8_t*)(ptr), (uint8_t)(val))
  #define vgc_atomic_load_u16(ptr) (*(volatile uint16_t*)(ptr))
  #define vgc_atomic_store_u16(ptr, val) do { *(volatile uint16_t*)(ptr) = (val); __sync_synchronize(); } while(0)
  #define vgc_atomic_cas_u32(ptr, expected, desired) __sync_bool_compare_and_swap((volatile uint32_t*)(ptr), *(expected), (desired))
  #define vgc_atomic_cas_u64(ptr, expected, desired) __sync_bool_compare_and_swap((volatile uint64_t*)(ptr), *(expected), (uint64_t)(desired))
  #define vgc_atomic_exchange_u32(ptr, val) __sync_lock_test_and_set((volatile uint32_t*)(ptr), (val))
  #define vgc_atomic_fence() __sync_synchronize()
#elif defined(_MSC_VER)
  #include <intrin.h>
  #pragma intrinsic(_InterlockedCompareExchange, _InterlockedCompareExchange64, _InterlockedExchange, _InterlockedExchangeAdd64)
  static inline uint32_t vgc_atomic_load_u32_fn(volatile uint32_t* p) { uint32_t v = *p; _ReadBarrier(); return v; }
  static inline void vgc_atomic_store_u32_fn(volatile uint32_t* p, uint32_t v) { _WriteBarrier(); *p = v; }
  static inline uint64_t vgc_atomic_load_u64_fn(volatile uint64_t* p) { uint64_t v = *p; _ReadBarrier(); return v; }
  static inline void vgc_atomic_store_u64_fn(volatile uint64_t* p, uint64_t v) { _WriteBarrier(); *p = v; }
  #define vgc_atomic_load_u32(ptr) vgc_atomic_load_u32_fn((volatile uint32_t*)(ptr))
  #define vgc_atomic_store_u32(ptr, val) vgc_atomic_store_u32_fn((volatile uint32_t*)(ptr), (val))
  #define vgc_atomic_load_u64(ptr) vgc_atomic_load_u64_fn((volatile uint64_t*)(ptr))
  #define vgc_atomic_store_u64(ptr, val) vgc_atomic_store_u64_fn((volatile uint64_t*)(ptr), (val))
  // cx-home/v#22: _InterlockedExchangeAdd answers the OLD value; the GCC arm's
  // __atomic_add_fetch answers the NEW one, and callers read it (the walk
  // cursor's chunk end, the mark pool's 1-based slot, the free ring's index).
  #define vgc_atomic_add_u64(ptr, val) ((uint64_t)_InterlockedExchangeAdd64((volatile __int64*)(ptr), (__int64)(val)) + (uint64_t)(val))
  #define vgc_atomic_sub_u64(ptr, val) ((uint64_t)_InterlockedExchangeAdd64((volatile __int64*)(ptr), -(__int64)(val)) - (uint64_t)(val))
  #define vgc_atomic_add_u32(ptr, val) ((uint32_t)_InterlockedExchangeAdd((volatile long*)(ptr), (long)(val)) + (uint32_t)(val))
  #define vgc_atomic_sub_u32(ptr, val) ((uint32_t)_InterlockedExchangeAdd((volatile long*)(ptr), -(long)(val)) - (uint32_t)(val))
  #define vgc_atomic_fetch_or_u8(ptr, val) ((uint8_t)_InterlockedOr8((volatile char*)(ptr), (char)(val)))
  #define vgc_atomic_fetch_and_u8(ptr, val) ((uint8_t)_InterlockedAnd8((volatile char*)(ptr), (char)(val)))
  static inline uint16_t vgc_atomic_load_u16_fn(volatile uint16_t* p) { uint16_t v = *p; _ReadBarrier(); return v; }
  static inline void vgc_atomic_store_u16_fn(volatile uint16_t* p, uint16_t v) { _WriteBarrier(); *p = v; }
  #define vgc_atomic_load_u16(ptr) vgc_atomic_load_u16_fn((volatile uint16_t*)(ptr))
  #define vgc_atomic_store_u16(ptr, val) vgc_atomic_store_u16_fn((volatile uint16_t*)(ptr), (uint16_t)(val))
  #define vgc_atomic_cas_u32(ptr, expected, desired) (_InterlockedCompareExchange((volatile long*)(ptr), (long)(desired), (long)*(expected)) == (long)*(expected))
  #define vgc_atomic_cas_u64(ptr, expected, desired) (_InterlockedCompareExchange64((volatile __int64*)(ptr), (__int64)(desired), (__int64)*(expected)) == (__int64)*(expected))
  #define vgc_atomic_exchange_u32(ptr, val) (uint32_t)_InterlockedExchange((volatile long*)(ptr), (long)(val))
  // cx-home/v#22: a full fence, as __atomic_thread_fence(__ATOMIC_SEQ_CST) is —
  // _ReadWriteBarrier only stops the compiler, and the safepoint handshakes
  // (store my flag, fence, load theirs) need the store-load order on x64 too.
  #if defined(_M_ARM64)
    #define vgc_atomic_fence() __dmb(_ARM64_BARRIER_ISH)
  #else
    #define vgc_atomic_fence() _mm_mfence()
  #endif
#else
  // GCC/Clang
  #define vgc_atomic_load_u32(ptr) __atomic_load_n((volatile uint32_t*)(ptr), __ATOMIC_ACQUIRE)
  #define vgc_atomic_store_u32(ptr, val) __atomic_store_n((volatile uint32_t*)(ptr), (val), __ATOMIC_RELEASE)
  #define vgc_atomic_load_u64(ptr) __atomic_load_n((volatile uint64_t*)(ptr), __ATOMIC_ACQUIRE)
  #define vgc_atomic_store_u64(ptr, val) __atomic_store_n((volatile uint64_t*)(ptr), (val), __ATOMIC_RELEASE)
  #define vgc_atomic_add_u64(ptr, val) __atomic_add_fetch((volatile uint64_t*)(ptr), (uint64_t)(val), __ATOMIC_ACQ_REL)
  #define vgc_atomic_sub_u64(ptr, val) __atomic_sub_fetch((volatile uint64_t*)(ptr), (uint64_t)(val), __ATOMIC_ACQ_REL)
  #define vgc_atomic_add_u32(ptr, val) __atomic_add_fetch((volatile uint32_t*)(ptr), (uint32_t)(val), __ATOMIC_ACQ_REL)
  #define vgc_atomic_sub_u32(ptr, val) __atomic_sub_fetch((volatile uint32_t*)(ptr), (uint32_t)(val), __ATOMIC_ACQ_REL)
  #define vgc_atomic_fetch_or_u8(ptr, val) __atomic_fetch_or((volatile uint8_t*)(ptr), (uint8_t)(val), __ATOMIC_ACQ_REL)
  #define vgc_atomic_fetch_and_u8(ptr, val) __atomic_fetch_and((volatile uint8_t*)(ptr), (uint8_t)(val), __ATOMIC_ACQ_REL)
  #define vgc_atomic_load_u16(ptr) __atomic_load_n((volatile uint16_t*)(ptr), __ATOMIC_ACQUIRE)
  #define vgc_atomic_store_u16(ptr, val) __atomic_store_n((volatile uint16_t*)(ptr), (uint16_t)(val), __ATOMIC_RELEASE)
  #define vgc_atomic_cas_u32(ptr, expected, desired) __atomic_compare_exchange_n((volatile uint32_t*)(ptr), (uint32_t*)(expected), (uint32_t)(desired), 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)
  #define vgc_atomic_cas_u64(ptr, expected, desired) __atomic_compare_exchange_n((volatile uint64_t*)(ptr), (uint64_t*)(expected), (uint64_t)(desired), 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)
  #define vgc_atomic_exchange_u32(ptr, val) __atomic_exchange_n((volatile uint32_t*)(ptr), (uint32_t)(val), __ATOMIC_ACQ_REL)
  #define vgc_atomic_fence() __atomic_thread_fence(__ATOMIC_SEQ_CST)
#endif

// ============================================================
// OS memory allocation
// ============================================================
#ifdef _WIN32
  #ifndef WIN32_LEAN_AND_MEAN
    #define WIN32_LEAN_AND_MEAN
  #endif
  #include <windows.h>
  static inline void* vgc_os_alloc(size_t size) {
      return VirtualAlloc(NULL, size, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
  }
  // cx-home/v#56 lever 7: the nursery's address range, reserved untouched and
  // committed an arena at a time as its bump advances (vgc_nursery_alloc).
  static inline void* vgc_os_reserve(size_t size) {
      return VirtualAlloc(NULL, size, MEM_RESERVE, PAGE_NOACCESS);
  }
  static inline int vgc_os_commit(void* ptr, size_t size) {
      return VirtualAlloc(ptr, size, MEM_COMMIT, PAGE_READWRITE) != NULL;
  }
  // cx-home/v#69: the address-indexed tables (vgc_addr_tables_init); pages are
  // zero-filled on first touch.
  static inline void* vgc_os_alloc_lazy(size_t size) {
      return VirtualAlloc(NULL, size, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
  }
  // cx-home/v#69's test hook (VGC_TEST_ARENA_HINT): an arena mapped at a chosen
  // address; NULL when the range is taken.
  static inline void* vgc_os_alloc_at(size_t size, uintptr_t at) {
      return VirtualAlloc((void*)at, size, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
  }
  // cx-home/cx-core-code#282: an arena's base must be a multiple of the
  // collector's 8 KB page (its cards index absolute addresses >> 13);
  // VirtualAlloc's allocation granularity is 64 KB, so these are the plain calls.
  static inline void* vgc_os_alloc_aligned(size_t size, size_t align) {
      (void)align;
      return vgc_os_alloc(size);
  }
  static inline void* vgc_os_reserve_aligned(size_t size, size_t align) {
      (void)align;
      return vgc_os_reserve(size);
  }
  static inline void* vgc_os_alloc_at_aligned(size_t size, uintptr_t at, size_t align) {
      (void)align;
      return vgc_os_alloc_at(size, at);
  }
  // https://github.com/cx-home/v/issues/121 (VGC_TEST_NURSERY_HINT): the nursery's
  // range reserved at a chosen address; NULL when the range is taken.
  static inline void* vgc_os_reserve_at_aligned(size_t size, uintptr_t at, size_t align) {
      (void)align;
      return VirtualAlloc((void*)at, size, MEM_RESERVE, PAGE_NOACCESS);
  }
  static inline void vgc_os_free(void* ptr, size_t size) {
      (void)size;
      VirtualFree(ptr, 0, MEM_RELEASE);
  }
  static inline void vgc_os_decommit(void* ptr, size_t size) {
      VirtualFree(ptr, size, MEM_DECOMMIT);
  }
  // Undo vgc_os_decommit before a pooled span's pages are handed out again
  // (cx #360). On Windows MEM_DECOMMIT actually unmaps the commit, so touching
  // the pages without this call would fault.
  static inline void vgc_os_recommit(void* ptr, size_t size) {
      VirtualAlloc(ptr, size, MEM_COMMIT, PAGE_READWRITE);
  }
  #if defined(_MSC_VER) && defined(ALL_PROCESSOR_GROUPS)
    // cx-home/v#22: winbase.h declares it only for _WIN32_WINNT >= 0x0601, which
    // a V msvc build does not set (C4013); kernel32 exports it from Windows 7 on.
    WINBASEAPI DWORD WINAPI GetActiveProcessorCount(WORD GroupNumber);
  #endif
  static inline int vgc_num_cpus(void) {
  #if defined(ALL_PROCESSOR_GROUPS)
      DWORD count = GetActiveProcessorCount(ALL_PROCESSOR_GROUPS);
  #else
      // mingw-w64 and tcc headers below _WIN32_WINNT 0x0601 declare neither
      // ALL_PROCESSOR_GROUPS nor GetActiveProcessorCount: every vgc program
      // failed to compile on windows-2025 under gcc, msvc's fallback and tcc
      // (cx-private#517). The processor count of the process's group is the
      // same number on every machine with at most 64 logical CPUs.
      SYSTEM_INFO si;
      GetSystemInfo(&si);
      DWORD count = si.dwNumberOfProcessors;
  #endif
      return count > 0 ? (int)count : 1;
  }
  // Physical RAM in bytes; 0 = unknown. Used once, at vgc_init, to derive the
  // default effective arena ceiling (cx #282) — the hard heap wall sits at RAM
  // (where growth would become swap death anyway) unless VGC_MAX_ARENAS says
  // otherwise.
  static inline uint64_t vgc_phys_mem(void) {
      MEMORYSTATUSEX st;
      st.dwLength = sizeof(st);
      if (!GlobalMemoryStatusEx(&st)) return 0;
      return (uint64_t)st.ullTotalPhys;
  }
#else
  #include <sys/mman.h>
  #include <unistd.h>
  static inline void* vgc_os_alloc(size_t size) {
      void* p = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
      return (p == MAP_FAILED) ? NULL : p;
  }
  // cx-home/v#56 lever 7: the nursery's address range, reserved untouched
  // (PROT_NONE, no swap accounted) and committed an arena at a time as its
  // bump advances (vgc_nursery_alloc): a fixed mapping over the reserved part.
  #ifndef MAP_NORESERVE
    #define MAP_NORESERVE 0
  #endif
  static inline void* vgc_os_reserve(size_t size) {
      void* p = mmap(NULL, size, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
      return (p == MAP_FAILED) ? NULL : p;
  }
  static inline int vgc_os_commit(void* ptr, size_t size) {
      void* q = mmap(ptr, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED, -1, 0);
      return q != MAP_FAILED;
  }
  // cx-home/v#69: the address-indexed tables (vgc_addr_tables_init) — read and
  // written, but only the pages of the chunks in use are touched, so no swap is
  // reserved for the rest (MAP_NORESERVE; defined above where a system lacks it).
  static inline void* vgc_os_alloc_lazy(size_t size) {
      void* p = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
      return (p == MAP_FAILED) ? NULL : p;
  }
  // cx-home/v#69's test hook (VGC_TEST_ARENA_HINT): an arena mapped at a chosen
  // address, as a hint (never MAP_FIXED: nothing mapped is replaced); a mapping
  // the kernel placed elsewhere is returned all the same and the caller reads it.
  static inline void* vgc_os_alloc_at(size_t size, uintptr_t at) {
      void* p = mmap((void*)at, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
      return (p == MAP_FAILED) ? NULL : p;
  }
  // cx-home/cx-core-code#282: an arena's base must be a multiple of the
  // collector's 8 KB page (align): the cards (the write barrier's dirty bits,
  // the inline gate, vgc_cards_take, the permanent generation's page bits) are
  // indexed by the ABSOLUTE address >> 13 while a span sits at arena.base +
  // k * 8 KB. darwin arm64's mmap is 16 KB-aligned; darwin x86-64's and
  // Linux's only 4 KB-aligned — ardec-dev3 gave every 64 MB arena a base 4096
  // mod 8192 — and such an arena splits each logical page across two cards, so
  // vgc_cards_take(span) never re-scanned the upper half and a young object a
  // permanent one held there was swept. The plain mapping is kept when it is
  // already aligned (one call, arm64's case); otherwise it is replaced by one
  // over-mapped by align, its head and tail trimmed (munmap of whole OS pages:
  // align is a multiple of the OS page wherever this is reached).
  static inline void* vgc_os_map_aligned(void* hint, size_t size, size_t align, int prot, int flags) {
      void* p = mmap(hint, size, prot, flags, -1, 0);
      if (p == MAP_FAILED) return NULL;
      if (align == 0 || ((uintptr_t)p & (align - 1)) == 0) return p;
      munmap(p, size);
      size_t total = size + align;
      char* q = (char*)mmap(hint, total, prot, flags, -1, 0);
      if (q == (char*)MAP_FAILED) return NULL;
      char* a = (char*)(((uintptr_t)q + align - 1) & ~(uintptr_t)(align - 1));
      size_t head = (size_t)(a - q);
      size_t tail = total - head - size;
      if (head) munmap(q, head);
      if (tail) munmap(a + size, tail);
      return a;
  }
  static inline void* vgc_os_alloc_aligned(size_t size, size_t align) {
      return vgc_os_map_aligned(NULL, size, align, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS);
  }
  static inline void* vgc_os_reserve_aligned(size_t size, size_t align) {
      return vgc_os_map_aligned(NULL, size, align, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE);
  }
  static inline void* vgc_os_alloc_at_aligned(size_t size, uintptr_t at, size_t align) {
      return vgc_os_map_aligned((void*)at, size, align, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS);
  }
  // https://github.com/cx-home/v/issues/121 (VGC_TEST_NURSERY_HINT): the nursery's
  // range reserved at a chosen address, as a hint (never MAP_FIXED); the caller
  // checks where it landed.
  static inline void* vgc_os_reserve_at_aligned(size_t size, uintptr_t at, size_t align) {
      return vgc_os_map_aligned((void*)at, size, align, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE);
  }
  static inline void vgc_os_free(void* ptr, size_t size) {
      munmap(ptr, size);
  }
  // Return a cold pooled span's data pages to the OS (cx #360 pool trim):
  // REPLACE the range with fresh untouched anonymous zero-fill pages via
  // MAP_FIXED. This is the only variant that verifiably drops the task's
  // physical footprint on darwin — measured on 25.x, both MADV_DONTNEED and
  // MADV_FREE_REUSABLE left a 512 MB touched region's footprint unchanged,
  // while the MAP_FIXED replace took it to ~1 MB with the address range
  // preserved — and it behaves identically on linux/BSD. The pages stay
  // mapped PROT_READ|PROT_WRITE and fault back zero-filled on the next
  // touch, so no recommit call is needed for correctness (the madvise
  // fallback covers a hypothetical mmap failure: pages then remain valid,
  // merely not returned). Heavier than a madvise, which is why the caller
  // (vgc_pool_trim) is aged + budgeted + once-per-pool-residence.
  // HARDWARE-PAGE INNER RANGE (cx #360): vgc_page_size is 8 KB but the real MMU
  // page can be larger (16 KB on Apple Silicon). The kernel rounds mprotect/
  // mmap/madvise ranges OUT to hardware pages, so decommitting a span whose
  // bounds are only 8 KB-aligned would take out the NEIGHBORING live half of a
  // shared 16 KB page — measured as checksum corruption / thread-join failure
  // (writes landing in a sibling span's zeroed object), and pinned by the
  // VGC_TRIM_PROTECT detector: both fault addresses sat in the collateral half
  // of a 16 K-rounded 8 K decommit. Only the hardware-aligned INNER subrange of
  // a span may be returned; a span smaller than one hardware page (or whose
  // inner range is empty) is simply kept committed.
  static inline size_t vgc_os_page(void) {
      static size_t pg = 0;
      if (pg == 0) { long v = sysconf(_SC_PAGESIZE); pg = (v > 0) ? (size_t)v : 16384; }
      return pg;
  }
  static inline void vgc_os_decommit(void* ptr, size_t size) {
      size_t pg = vgc_os_page();
      uintptr_t lo = ((uintptr_t)ptr + pg - 1) & ~(uintptr_t)(pg - 1);
      uintptr_t hi = ((uintptr_t)ptr + size) & ~(uintptr_t)(pg - 1);
      if (hi <= lo) return;
  #ifdef VGC_TRIM_PROTECT
      // DEBUG (-cflags -DVGC_TRIM_PROTECT): make trimmed pages INACCESSIBLE
      // instead of replacing them — any reader of trimmed pool memory faults
      // AT the offending access instead of silently reading zeros.
      mprotect((void*)lo, hi - lo, PROT_NONE);
  #else
      // REPLACE the inner range with fresh untouched anonymous zero-fill pages:
      // the only variant that verifiably drops the task's physical footprint on
      // darwin (MADV_DONTNEED and MADV_FREE_REUSABLE both left a 512 MB touched
      // region's reported footprint unchanged on 25.x), and it behaves
      // identically on linux/BSD. The pages stay PROT_READ|PROT_WRITE and fault
      // back zero-filled on the next touch.
      void* q = mmap((void*)lo, hi - lo, PROT_READ | PROT_WRITE,
                     MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED, -1, 0);
      if (q == MAP_FAILED)
          madvise((void*)lo, hi - lo, MADV_DONTNEED);
  #endif
  }
  static inline void vgc_os_recommit(void* ptr, size_t size) {
  #ifdef VGC_TRIM_PROTECT
      // OUTWARD to hardware pages (cx-private#1886): the trim widens a decommit
      // over a cold pooled neighbour's share of a hardware page, so a popped
      // 8 KB span may sit in a PROT_NONE page its own inner range is empty of.
      // Re-enabling the whole page cannot fault anyone; it only lets the
      // detector miss a read of the cold half that shares it.
      size_t pg = vgc_os_page();
      uintptr_t lo = (uintptr_t)ptr & ~(uintptr_t)(pg - 1);
      uintptr_t hi = ((uintptr_t)ptr + size + pg - 1) & ~(uintptr_t)(pg - 1);
      if (hi <= lo) return;
      mprotect((void*)lo, hi - lo, PROT_READ | PROT_WRITE);
  #else
      (void)ptr; (void)size; // pages fault back zero-filled; nothing to undo
  #endif
  }
  // Physical RAM in bytes; 0 = unknown. Used once, at vgc_init, to derive the
  // default effective arena ceiling (cx #282) — the hard heap wall sits at RAM
  // (where growth would become swap death anyway) unless VGC_MAX_ARENAS says
  // otherwise. _SC_PHYS_PAGES is POSIX-adjacent but present on linux, darwin
  // and the BSDs; a platform without it reports 0 and the caller falls back to
  // the compiled architectural maximum.
  static inline uint64_t vgc_phys_mem(void) {
  #ifdef _SC_PHYS_PAGES
      long pages = sysconf(_SC_PHYS_PAGES);
      long psize = sysconf(_SC_PAGE_SIZE);
      if (pages <= 0 || psize <= 0) return 0;
      return (uint64_t)pages * (uint64_t)psize;
  #else
      return 0;
  #endif
  }
  static inline int vgc_num_cpus(void) {
      long count = sysconf(_SC_NPROCESSORS_ONLN);
      return count > 0 ? (int)count : 1;
  }
#endif

// ============================================================
// Stack pointer / frame address
// ============================================================
// vgc_real_sp reads the ACTUAL stack pointer register. This matters wherever the
// value is used as the low bound of a conservative root scan: __builtin_frame_address(0)
// returns the FRAME POINTER, which sits ABOVE this frame's locals (incl. the
// setjmp jmp_buf that holds the spilled callee-saved registers). A range anchored
// at the frame pointer would EXCLUDE that spill area, so a live mutator root held
// only in a callee-saved register — routine under -Os — would never be scanned and
// would be reclaimed while live. The real SP covers the whole current frame.
#if defined(__GNUC__) || defined(__clang__)
  __attribute__((always_inline)) static inline uintptr_t vgc_real_sp(void) {
      uintptr_t sp;
  #if defined(__aarch64__) || defined(__arm64__)
      __asm__ __volatile__("mov %0, sp" : "=r"(sp));
  #elif defined(__x86_64__)
      __asm__ __volatile__("mov %%rsp, %0" : "=r"(sp));
  #elif defined(__i386__)
      __asm__ __volatile__("mov %%esp, %0" : "=r"(sp));
  #else
      sp = (uintptr_t)__builtin_frame_address(0);
  #endif
      return sp;
  }
#elif defined(_MSC_VER)
  // cx-home/v#22: msvc has neither inline asm on x64 nor __builtin_frame_address.
  // A call answers its caller's SP: the return-address slot sits one word below
  // the SP the caller had at the call, so every caller local (the setjmp spill
  // buffer included) is at or above the value returned.
  #include <intrin.h>
  __declspec(noinline) static uintptr_t vgc_real_sp(void) {
      return (uintptr_t)_AddressOfReturnAddress() + sizeof(void*);
  }
#else
  static inline uintptr_t vgc_real_sp(void) { return (uintptr_t)__builtin_frame_address(0); }
#endif

// vgc_keep_alive(p): the object at p is live (and its stores done) up to here —
// a spill buffer must survive the collection that reads it.
#if defined(_MSC_VER) && !defined(__clang__)
  static void* volatile vgc__keep_alive_sink;
  #define vgc_keep_alive(p) do { vgc__keep_alive_sink = (void*)(p); _ReadWriteBarrier(); } while (0)
#else
  #define vgc_keep_alive(p) __asm__ __volatile__("" : : "r"(p) : "memory")
#endif

#if defined(_MSC_VER)
  #include <intrin.h>
  static inline void* vgc_get_sp(void) { return _AddressOfReturnAddress(); }
#else
  static inline void* vgc_get_sp(void) { return (void*)vgc_real_sp(); }
#endif

// ============================================================
// Stack bounds
// ============================================================
#if defined(__APPLE__)
  #include <pthread.h>
  static inline int vgc_get_stack_bounds(uintptr_t* lo, uintptr_t* hi) {
      void* stack_hi = pthread_get_stackaddr_np(pthread_self());
      size_t stack_size = pthread_get_stacksize_np(pthread_self());
      if (stack_hi == NULL || stack_size == 0) return 0;
      *hi = (uintptr_t)stack_hi;
      *lo = *hi - stack_size;
      return 1;
  }
#elif defined(__linux__) || defined(__ANDROID__)
  #include <pthread.h>
  static inline int vgc_get_stack_bounds(uintptr_t* lo, uintptr_t* hi) {
      pthread_attr_t attr;
      if (pthread_getattr_np(pthread_self(), &attr) != 0) return 0;
      void* stack_lo = NULL;
      size_t stack_size = 0;
      int ok = pthread_attr_getstack(&attr, &stack_lo, &stack_size) == 0 && stack_lo != NULL && stack_size != 0;
      pthread_attr_destroy(&attr);
      if (!ok) return 0;
      *lo = (uintptr_t)stack_lo;
      *hi = *lo + stack_size;
      return 1;
  }
#elif defined(__FreeBSD__) || defined(__DragonFly__) || defined(__NetBSD__) || defined(__OpenBSD__)
  #include <pthread.h>
  #if !defined(__NetBSD__)
    #include <pthread_np.h> // pthread_attr_get_np (an implicit declaration under -cstrict)
  #endif
  static inline int vgc_get_stack_bounds(uintptr_t* lo, uintptr_t* hi) {
      pthread_attr_t attr;
      if (pthread_attr_init(&attr) != 0) return 0;
      if (pthread_attr_get_np(pthread_self(), &attr) != 0) {
          pthread_attr_destroy(&attr);
          return 0;
      }
      void* stack_lo = NULL;
      size_t stack_size = 0;
      int ok = pthread_attr_getstack(&attr, &stack_lo, &stack_size) == 0 && stack_lo != NULL && stack_size != 0;
      pthread_attr_destroy(&attr);
      if (!ok) return 0;
      *lo = (uintptr_t)stack_lo;
      *hi = *lo + stack_size;
      return 1;
  }
#elif defined(_WIN32)
  // cx-home/v#20: a thread's stack is one VirtualAlloc reservation — its
  // AllocationBase is the low end (guard and uncommitted pages included), and
  // the regions that share that base run up to the top. Before, Windows took
  // the 0 answer below, so a registered thread's stack_base became sp - 8 MB:
  // the scan covered the dead space BELOW the thread's frames and none above.
  // VirtualQuery answers on every Windows and under msvc, gcc and tcc alike.
  static inline int vgc_get_stack_bounds(uintptr_t* lo, uintptr_t* hi) {
      MEMORY_BASIC_INFORMATION mbi;
      volatile char probe = 0;
      if (VirtualQuery((const void*)&probe, &mbi, sizeof(mbi)) == 0) return 0;
      uintptr_t base = (uintptr_t)mbi.AllocationBase;
      uintptr_t top = (uintptr_t)mbi.BaseAddress + (uintptr_t)mbi.RegionSize;
      for (;;) {
          MEMORY_BASIC_INFORMATION m2;
          if (VirtualQuery((const void*)top, &m2, sizeof(m2)) == 0) break;
          if ((uintptr_t)m2.AllocationBase != base) break;
          top = (uintptr_t)m2.BaseAddress + (uintptr_t)m2.RegionSize;
      }
      if (base == 0 || top <= base) return 0;
      *lo = base;
      *hi = top;
      return 1;
  }
#else
  static inline int vgc_get_stack_bounds(uintptr_t* lo, uintptr_t* hi) {
      (void)lo;
      (void)hi;
      return 0;
  }
#endif

// ============================================================
// Bitmap operations (for mark/alloc bitmaps)
// ============================================================
static inline int vgc_bitmap_get(const uint8_t* bits, uint32_t idx) {
    return (bits[idx >> 3] >> (idx & 7)) & 1;
}

static inline void vgc_bitmap_set(uint8_t* bits, uint32_t idx) {
    bits[idx >> 3] |= (uint8_t)(1u << (idx & 7));
}

static inline void vgc_bitmap_clear(uint8_t* bits, uint32_t idx) {
    bits[idx >> 3] &= (uint8_t)~(1u << (idx & 7));
}

// Returns 1 if bit was already set, 0 if newly set
static inline int vgc_bitmap_test_and_set(uint8_t* bits, uint32_t idx) {
    uint8_t mask = (uint8_t)(1u << (idx & 7));
    uint8_t* byte_ptr = &bits[idx >> 3];
    if (*byte_ptr & mask) return 1;
    *byte_ptr |= mask;
    return 0;
}

// The same, safe against other markers racing on the same byte (cx-home/v#16,
// parallel mark): a plain read-modify-write loses a neighbour's bit set between
// the read and the write, so a live object would go unmarked. Relaxed pre-check,
// then an atomic OR; returns 1 if the bit was already set.
static inline int vgc_bitmap_test_and_set_atomic(uint8_t* bits, uint32_t idx) {
    uint8_t mask = (uint8_t)(1u << (idx & 7));
    uint8_t* byte_ptr = &bits[idx >> 3];
    if (*byte_ptr & mask) return 1;
    return (vgc_atomic_fetch_or_u8(byte_ptr, mask) & mask) != 0;
}

// Index of the lowest set bit of a NON-ZERO byte (cx-home/v#15: the in-use
// span bitmap walk). Portable (tcc has no __builtin_ctz).
static inline int vgc_ctz8(uint8_t x) {
    int n = 0;
    while ((x & 1u) == 0) { x >>= 1; n++; }
    return n;
}

// Index of the lowest set bit of a NON-ZERO 64-bit word (cx-private#1910: the
// pool's non-empty-list summary words). The builtin where there is one.
static inline int vgc_ctz64(uint64_t x) {
#if defined(__GNUC__) || defined(__clang__)
    return __builtin_ctzll(x);
#else
    int n = 0;
    while ((x & 1ull) == 0) { x >>= 1; n++; }
    return n;
#endif
}

// Popcount on a byte - count number of set bits
static inline int vgc_popcount8(uint8_t x) {
    x = x - ((x >> 1) & 0x55);
    x = (x & 0x33) + ((x >> 2) & 0x33);
    return (x + (x >> 4)) & 0x0f;
}

// https://github.com/cx-home/v/issues/124: the span walks read a span's
// bitmaps (at most 136 bytes, inline in the descriptor) a word at a time — a
// permanent span's count, sweep and re-scan cost a few words, not a call a byte.
static inline uint64_t vgc_bits_load64(const uint8_t* p) {
    uint64_t v;
    memcpy(&v, p, sizeof(v));
    return v;
}

// The set bits of the first nbytes of p.
static inline uint32_t vgc_bits_popcount(const uint8_t* p, uint32_t nbytes) {
    uint32_t n = 0, b = 0;
    for (; b + 8 <= nbytes; b += 8) {
#if defined(__GNUC__) || defined(__clang__)
        n += (uint32_t)__builtin_popcountll(vgc_bits_load64(p + b));
#else
        uint64_t x = vgc_bits_load64(p + b);
        while (x) { x &= x - 1; n++; }
#endif
    }
    for (; b < nbytes; b++) n += (uint32_t)vgc_popcount8(p[b]);
    return n;
}

// 1 when any of the first nbytes of p is non-zero.
static inline int vgc_bits_any(const uint8_t* p, uint32_t nbytes) {
    uint32_t b = 0;
    for (; b + 8 <= nbytes; b += 8) {
        if (vgc_bits_load64(p + b) != 0) return 1;
    }
    for (; b < nbytes; b++) if (p[b] != 0) return 1;
    return 0;
}

// 1 when the first nbytes of a, b and c are equal.
static inline int vgc_bits_eq3(const uint8_t* a, const uint8_t* b, const uint8_t* c, uint32_t nbytes) {
    return memcmp(a, b, nbytes) == 0 && memcmp(b, c, nbytes) == 0;
}

// 1 when some byte of the first nbytes has a bit set in a and clear in m
// (an allocated, unmarked slot: the sweep's garbage).
static inline int vgc_bits_andnot_any(const uint8_t* a, const uint8_t* m, uint32_t nbytes) {
    uint32_t b = 0;
    for (; b + 8 <= nbytes; b += 8) {
        if ((vgc_bits_load64(a + b) & ~vgc_bits_load64(m + b)) != 0) return 1;
    }
    for (; b < nbytes; b++) if ((a[b] & (uint8_t)~m[b]) != 0) return 1;
    return 0;
}

// ============================================================
// Size class tables (translated from Go's runtime/sizeclasses.go)
// 68 classes (0 = unused, 1-67 = actual size classes)
// ============================================================

// Object sizes per class
static const uint32_t vgc_class_sizes[68] = {
    0,     8,     16,    24,    32,    48,    64,    80,
    96,    112,   128,   144,   160,   176,   192,   208,
    224,   240,   256,   288,   320,   352,   384,   416,
    448,   480,   512,   576,   640,   704,   768,   896,
    1024,  1152,  1280,  1408,  1536,  1792,  2048,  2304,
    2688,  3072,  3200,  3456,  4096,  4864,  5376,  6144,
    6528,  6784,  6912,  8192,  9472,  9728,  10240, 10880,
    12288, 13568, 14336, 16384, 18432, 19072, 20480, 21760,
    24576, 27264, 28672, 32768
};

// Pages per span for each class
static const uint32_t vgc_class_npages[68] = {
    0, 1, 1, 1, 1, 1, 1, 1,
    1, 1, 1, 1, 1, 1, 1, 1,
    1, 1, 1, 1, 1, 1, 1, 1,
    1, 1, 1, 1, 1, 1, 1, 1,
    1, 1, 1, 2, 1, 2, 1, 2,
    1, 3, 2, 3, 1, 3, 2, 3,
    4, 5, 6, 1, 7, 6, 5, 4,
    3, 5, 7, 2, 9, 7, 5, 8,
    3, 10, 7, 4
};

// Objects per span for each class
static const uint32_t vgc_class_nobjs[68] = {
    0,    1024, 512,  341,  256,  170,  128,  102,
    85,   73,   64,   56,   51,   46,   42,   39,
    36,   34,   32,   28,   25,   23,   21,   19,
    18,   17,   16,   14,   12,   11,   10,   9,
    8,    7,    6,    11,   5,    9,    4,    7,
    3,    8,    5,    7,    2,    5,    3,    4,
    5,    6,    7,    1,    6,    5,    4,    3,
    2,    3,    4,    1,    4,    3,    2,    3,
    1,    3,    2,    1
};

// Size-to-class lookup tables (computed at init). Entry i holds the smallest
// class whose size is >= the LARGEST size that maps to index i — i * 8 for
// vgc_s2c8, 1024 + i * 128 for vgc_s2c128 — so an exact class size lands in
// its own class (cx-private #1628: entry i used to hold (i + 1) * 8's class,
// one table step above every lookup, and 8 took a 16-byte slot).
static uint8_t vgc_s2c8[129];   // sizes 1..1024: index = (size+7)/8
static uint8_t vgc_s2c128[249]; // sizes 1025..32768: index = (size-1024+127)/128

static inline uint32_t vgc_get_class_size(int cls) { return vgc_class_sizes[cls]; }
static inline uint32_t vgc_get_class_npages(int cls) { return vgc_class_npages[cls]; }
static inline uint32_t vgc_get_class_nobjs(int cls) { return vgc_class_nobjs[cls]; }

// The start-up ladder (cx-home/v: the start-up carve). A span class's first
// span is a whole page, so a program whose module initialisers touch many size
// classes once each carved a page apiece for a few hundred bytes of objects (a
// start-up touching 64 span classes carved 62 pages for 21 KB of objects,
// vgc_start_carve_test). Until vgc_init() runs — module consts, globals and
// init() functions, all in _vinit — the tables answer only the power-of-two
// classes (8, 16, 32 .. 32768: 13 rungs), so start-up objects share at most 13
// span classes a scan kind; each object takes at most twice its size. vgc_init()
// builds the exact tables before main, so nothing main allocates is affected.
// A start-up that carves vgc_start_ladder_limit bytes leaves the ladder at
// once (vgc_start_ladder_check), which bounds what the rounding can cost.
static int vgc_start_ladder = 0; // 1 while the tables answer the ladder

static inline int vgc_is_rung(int cls) {
    uint32_t s = vgc_class_sizes[cls];
    return cls >= 67 || (s & (s - 1)) == 0;
}

static void vgc_build_size_tables(int ladder) {
    int cls = 1;
    for (int i = 0; i < 129; i++) {
        uint32_t size = (uint32_t)i * 8; // index (size+7)>>3 == i covers sizes (i-1)*8+1 .. i*8
        while (cls < 67 && (vgc_class_sizes[cls] < size || (ladder && !vgc_is_rung(cls)))) {
            cls++;
        }
        vgc_s2c8[i] = (uint8_t)cls;
    }
    cls = 33;
    for (int i = 0; i < 249; i++) {
        uint32_t size = 1024 + (uint32_t)i * 128; // index i covers 1024+(i-1)*128+1 .. 1024+i*128
        while (cls < 67 && (vgc_class_sizes[cls] < size || (ladder && !vgc_is_rung(cls)))) {
            cls++;
        }
        vgc_s2c128[i] = (uint8_t)cls;
    }
    vgc_start_ladder = ladder;
}

// The exact tables: every size takes the smallest class that holds it.
static void vgc_init_size_tables(void) {
    vgc_build_size_tables(0);
}

static inline int vgc_start_ladder_on(void) { return vgc_start_ladder; }

// cx-private cx-core-code#63: the size-class tables are pure data, built
// before main by a load-time constructor — vgc_init() runs only AFTER _vinit()
// (it must: _vinit zero-inits vgc_heap), so every allocation the program's
// module initialisers made saw empty tables, vgc_size_class answered 0, and
// each small object took the large path: a whole 8 KB page apiece (a cx
// process carved ~1,000 such pages, ~8 MB, for ~160 KB of start-up objects).
// The constructor builds the start-up ladder (above); vgc_init() builds the
// exact tables.
#if defined(__GNUC__) || defined(__clang__) || defined(__TINYC__)
__attribute__((constructor)) static void vgc_size_tables_ctor(void) {
    vgc_build_size_tables(1);
}
#elif defined(_MSC_VER)
// cx-home/v#22: msvc has no constructor attribute; the CRT runs every pointer
// in .CRT$XCU before main, the same point a GCC constructor runs.
static void __cdecl vgc_size_tables_ctor(void) { vgc_build_size_tables(1); }
#pragma section(".CRT$XCU", read)
__declspec(allocate(".CRT$XCU")) static void (__cdecl* vgc__size_tables_ctor_p)(void) = vgc_size_tables_ctor;
#endif

// Get size class for a given allocation size
static inline uint8_t vgc_size_class(uint32_t size) {
    if (size == 0) return 0;
    if (size <= 1024) {
        return vgc_s2c8[(size + 7) >> 3];
    }
    if (size <= 32768) {
        return vgc_s2c128[(size - 1024 + 127) >> 7];
    }
    return 0; // large allocation
}

// ============================================================
// Pause / yield for spinlocks
// ============================================================
#if defined(_MSC_VER) && !defined(__clang__) && (defined(_M_X64) || defined(_M_IX86))
  #define vgc_cpu_pause() _mm_pause() // cx-home/v#22: no inline asm on msvc x64
#elif defined(_MSC_VER) && !defined(__clang__) && defined(_M_ARM64)
  #define vgc_cpu_pause() __yield()
#elif defined(__x86_64__) || defined(__i386__) || defined(_M_X64) || defined(_M_IX86)
  #define vgc_cpu_pause() __asm__ __volatile__("pause")
#elif defined(__aarch64__) || defined(_M_ARM64)
  #define vgc_cpu_pause() __asm__ __volatile__("yield")
#else
  #define vgc_cpu_pause() ((void)0)
#endif

#ifdef _WIN32
  #define vgc_thread_yield() SwitchToThread()
#else
  #include <sched.h>
  #define vgc_thread_yield() sched_yield()
#endif

// vgc_usleep: a short sleep. msvc's CRT has no usleep (cx-home/v#22); Sleep's
// granularity is a millisecond, so a sub-millisecond wait sleeps one.
#if defined(_WIN32) && !defined(__MINGW32__)
  static inline void vgc_usleep(uint32_t us) { Sleep(us >= 1000 ? us / 1000 : 1); }
#else
  #include <unistd.h>
  static inline void vgc_usleep(uint32_t us) { usleep(us); }
#endif

// ============================================================
// Monotonic nanosecond clock — GC pacer overhead measurement (cx #71 adaptive
// headroom). Called once per GC cycle (never on the allocation path), so a
// plain syscall-backed read is fine.
// ============================================================
#ifdef _WIN32
static inline uint64_t vgc_now_ns(void) {
    static LARGE_INTEGER vgc__qpf = {0};
    LARGE_INTEGER c;
    if (vgc__qpf.QuadPart == 0) QueryPerformanceFrequency(&vgc__qpf);
    QueryPerformanceCounter(&c);
    return (uint64_t)((double)c.QuadPart * 1e9 / (double)vgc__qpf.QuadPart);
}
#else
#include <time.h>
static inline uint64_t vgc_now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}
#endif
// https://github.com/cx-home/v/issues/125 V1 (VGC_GCTRACE=2): a cycle's data-scan bytes, the pages
// asked of mincore, its calls and the time in vgc_touched_ranges; reset by the trace each cycle
// https://github.com/cx-home/v/issues/142: the collector's counters lie in the vnoscan section
// (the scalars' section the root scan leaves out, vgc_noscan_ranges). They are sums that grow
// through the arenas' address range — 4.5e9 is 4.5 s of stops or 4.5 GB of scanned data — and a
// root scan moves the words it reads (bytes scanned, pages asked): as plain statics in the
// scanned data, two root scans under one stop read two values, named two different objects, and
// -d vgc_cm_verify (whose re-mark is the second scan) reported the second object and what it
// reaches as 1 to 6 objects the cycle's mark missed, with no edge left for the blame pass, in
// cx's fused tests from e82e79ca36 on. The same word rooted a dead object for a cycle or more.
#if defined(__APPLE__)
#define VGC_COUNTER __attribute__((section("__DATA,__vnoscan")))
#elif defined(__linux__) || defined(__FreeBSD__)
#define VGC_COUNTER __attribute__((section("vnoscan")))
#else
#define VGC_COUNTER
#endif
VGC_COUNTER static uint64_t vgc_dsc[24]; // 0 data bytes scanned, 1 pages asked, 2 mincore calls, 8-11 the stop: wait / sweep_finish / locks / suspends (ns), 12 want, 13 suspends, 14 gated entries, 15 region queries, 16-17 settle polls / ns
static inline void vgc_dsc_add(uint64_t b) { __atomic_fetch_add(&vgc_dsc[0], b, __ATOMIC_RELAXED); }
static inline void vgc_dsc_addk(int k, uint64_t b) { __atomic_fetch_add(&vgc_dsc[k < 24 ? k : 0], b, __ATOMIC_RELAXED); }
static inline uint64_t vgc_dsc_get(int k) { return __atomic_load_n(&vgc_dsc[k < 24 ? k : 0], __ATOMIC_RELAXED); }
static inline void vgc_dsc_reset(void) { for (int k = 0; k < 24; k++) __atomic_store_n(&vgc_dsc[k], 0, __ATOMIC_RELAXED); }
static inline void vgc_dsc_spin_note(void) { __atomic_fetch_add(&vgc_dsc[16], 1, __ATOMIC_RELAXED); }
static inline void vgc_dsc_time_note(int k, uint64_t ns) { __atomic_fetch_add(&vgc_dsc[k < 24 ? k : 0], ns, __ATOMIC_RELAXED); }
// https://github.com/cx-home/v/issues/142: where counter k lies (vgc_counter_word_selftest)
static inline uint64_t* vgc_dsc_word(int k) { return &vgc_dsc[k < 24 ? k : 0]; }

// cx-home/v#42: the calling thread's CPU time, the pacer's measure of what a
// collection cost. Wall time counts the cycles a busy box keeps the collector
// off its core (a 4.5 ms pause read 65-70 ms with no extra work), so the
// headroom grew and the gates stood down for load the program did not make.
// Read twice per cycle by the collecting thread. Windows' thread times tick at
// the scheduler's 15.6 ms, coarser than most pauses: 0 there, and the pacer
// keeps the wall clock.
#ifdef _WIN32
static inline uint64_t vgc_thread_cpu_ns(void) { return 0; }
#else
static inline uint64_t vgc_thread_cpu_ns(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_THREAD_CPUTIME_ID, &ts) != 0) return 0;
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}
#endif

// The whole process's CPU time, every thread's (cx-home/v#101): what the
// mutators and the collector have run since the process began. The pacer reads
// it at a cycle's start and at the cycle before's end to learn how many cores'
// worth of work the program did between them. 0 where it is not read (Windows:
// the pacer then judges as before it had the reading).
#ifdef _WIN32
static inline uint64_t vgc_process_cpu_ns(void) { return 0; }
#else
static inline uint64_t vgc_process_cpu_ns(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &ts) != 0) return 0;
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}
#endif

// ============================================================
// Simple mutex (adaptive spinlock with backoff)
// ============================================================
// cx-private#1923 §1: past the spin tiers a contended lock blocks in the kernel
// on its word (0 free, 1 held, 2 held with waiters),
// instead of a sched_yield loop that keeps every waiter runnable (~14 % of the CPU at
// k = 24 json workers, the stash refills under free_spans_lock). Elsewhere: yield.
#if defined(__APPLE__)
  extern int __ulock_wait(uint32_t operation, void* addr, uint64_t value, uint32_t timeout_us);
  extern int __ulock_wake(uint32_t operation, void* addr, uint64_t wake_value);
  static inline void vgc_lockword_wait(volatile uint32_t* w) { (void)__ulock_wait(1u | 0x01000000u, (void*)w, 2, 1000); }
  static inline void vgc_lockword_wake(volatile uint32_t* w) { (void)__ulock_wake(1u | 0x01000000u, (void*)w, 0); }
#else
  static inline void vgc_lockword_wait(volatile uint32_t* w) { (void)w; vgc_thread_yield(); }
  static inline void vgc_lockword_wake(volatile uint32_t* w) { (void)w; }
#endif
static inline void vgc_mutex_lock(volatile uint32_t* lock) {
    for (int spin = 0; spin < 32; spin++) {
        uint32_t expected = 0;
        if (vgc_atomic_cas_u32(lock, &expected, 1)) {
            return;
        }
        if (spin < 16) {
            vgc_cpu_pause();
        } else {
            for (int i = 0; i < spin; i++) vgc_cpu_pause();
        }
    }
    while (__atomic_exchange_n(lock, 2, __ATOMIC_ACQUIRE) != 0) {
        vgc_lockword_wait(lock);
    }
}

static inline void vgc_mutex_unlock(volatile uint32_t* lock) {
    if (__atomic_exchange_n(lock, 0, __ATOMIC_RELEASE) == 2) {
        vgc_lockword_wake(lock);
    }
}

// ============================================================
// Arena address index for O(1) pointer-to-arena lookup
// Divides address space into 1GB chunks, maps to arena index.
// ============================================================
// Granularity MUST match the arena size (vgc_arena_size = 64MB = 1<<26): with the
// old 1GB shift, one map chunk spanned ~16 arenas but held a single arena index,
// so 15/16 of addresses in a populated chunk resolved to the WRONG arena and
// forced vgc_find_span's linear fallback on nearly every scanned heap-range word
// (catastrophic mark slowdown). At 64MB granularity each chunk maps to ~one arena,
// so the O(1) hint is right for the body of every arena and the linear fallback
// only fires for the rare unaligned boundary chunk shared by two adjacent arenas.
#define VGC_ADDR_SHIFT 26  // 64MB chunks (== vgc_arena_size)
// cx-home/v#69: 4,194,304 * 64MB = 256 TB, a 48-bit user address space whole.
// It was 65536 (4 TB), and macOS hands out mmap addresses of a few GB, but
// Linux hands them out near the top of the user address space (x86-64 ~127 TB,
// arm64 ~256 TB): every arena carve there was refused (vgc_chunk_cards_register)
// and a -gc e program died at its first allocation, 'out of memory … arenas 0'.
// The tables are no longer static arrays: at this size they would be 48 MB of
// .bss inside the data segments the root scan slices by address among the
// markers (vgc_roots_data_slice). vgc_addr_tables_init maps them once, lazily
// (MAP_NORESERVE), at the first arena carve — single-threaded, in _vinit, before
// any thread exists — and only the pages of the chunks in use are ever touched.
#define VGC_ADDR_MAP_SIZE 4194304 // 4194304 * 64MB = 256TB address coverage

// Maps (address >> VGC_ADDR_SHIFT) -> arena_index+1 (0 = not mapped), TWICE:
// an arena is an mmap of vgc_arena_size at whatever address the OS hands out,
// so it is not aligned to the map's chunks and every arena straddles two of
// them; with one entry per chunk the newer arena's registration overwrote the
// older one's in the chunk they share, the hint missed for the older arena's
// part of that chunk — the fraction of every arena below its first chunk
// boundary, up to the whole arena — and vgc_find_span fell back to the linear
// scan over every arena for each such address (cx-home/v#15 lever 3: 38 % of
// the mark workers' cycles on a 2.4 GB heap, vgc_find_span's own loop). A
// chunk holds the parts of at most two 64 MB arenas (an oversized
// single-object arena is larger, never smaller), so the second entry makes
// the lookup exact: the hint names one arena, vgc_addr_map2 the other, and
// the linear scan is left for a chunk that somehow holds a third.
static uint16_t* vgc_addr_map;  // VGC_ADDR_MAP_SIZE entries (vgc_addr_tables_init)
static uint16_t* vgc_addr_map2; // VGC_ADDR_MAP_SIZE entries
static unsigned char** vgc_chunk_cards; // VGC_ADDR_MAP_SIZE entries (the card tables by chunk, below)
static int vgc_addr_tables_ok;

// Maps the three address-indexed tables (cx-home/v#69): once, at the first arena
// carve (under the heap lock; the first carve runs in _vinit, single-threaded,
// so the pointers are written before any reader thread exists), or at vgc_init.
// Untouched pages cost no memory; MAP_NORESERVE charges no swap for them.
// Returns 0 when the mapping failed: the carve is refused (a loud out of memory).
static inline int vgc_addr_tables_init(void) {
    if (vgc_addr_tables_ok) return 1;
    size_t n = (size_t)VGC_ADDR_MAP_SIZE;
    size_t bytes = n * sizeof(uint16_t) * 2 + n * sizeof(unsigned char*);
    unsigned char* t = (unsigned char*)vgc_os_alloc_lazy(bytes);
    if (t == 0) return 0;
    vgc_chunk_cards = (unsigned char**)t;
    vgc_addr_map = (uint16_t*)(t + n * sizeof(unsigned char*));
    vgc_addr_map2 = vgc_addr_map + n;
    vgc_addr_tables_ok = 1;
    return 1;
}

static inline void vgc_addr_map_register(uintptr_t base, size_t size, int arena_idx) {
    if (!vgc_addr_tables_init()) return; // no map: lookups take the linear scan
    uintptr_t lo = base >> VGC_ADDR_SHIFT;
    uintptr_t hi = (base + size - 1) >> VGC_ADDR_SHIFT;
    uint16_t me = (uint16_t)(arena_idx + 1);
    for (uintptr_t i = lo; i <= hi && i < VGC_ADDR_MAP_SIZE; i++) {
        // RELEASE store: vgc_span_alloc (writer, under heap lock) publishes the chunk
        // hint; vgc_addr_to_arena reads it LOCK-FREE from vgc_find_span in the
        // vgc_free/vgc_realloc mutator hot path. A plain u16 write/read pair raced
        // (ThreadSanitizer: data race on global vgc_addr_map between vgc_span_alloc and
        // vgc_find_span under concurrent HTTP load) — the last unsynchronized
        // lock-free-reader/writer in the allocator after the narenas/page_span fixes.
        // The writer runs under vgc_heap.lock, so the two reads below are its own.
        uint16_t first = vgc_atomic_load_u16(&vgc_addr_map[i]);
        if (first == 0 || first == me) {
            vgc_atomic_store_u16(&vgc_addr_map[i], me);
        } else {
            // the chunk's first arena stays; this one is its second (a third
            // overwrites the second: the linear fallback still covers it)
            vgc_atomic_store_u16(&vgc_addr_map2[i], me);
        }
    }
}

// Returns arena index or -1
static inline int vgc_addr_to_arena(uintptr_t addr) {
    uintptr_t idx = addr >> VGC_ADDR_SHIFT;
    if (idx >= VGC_ADDR_MAP_SIZE || vgc_addr_map == 0) return -1;
    int v = (int)vgc_atomic_load_u16(&vgc_addr_map[idx]); // ACQUIRE (pairs with register's RELEASE)
    return v ? v - 1 : -1;
}

// The chunk's second arena (see vgc_addr_map2), or -1: tried when the first
// does not contain addr, before the linear scan.
static inline int vgc_addr_to_arena2(uintptr_t addr) {
    uintptr_t idx = addr >> VGC_ADDR_SHIFT;
    if (idx >= VGC_ADDR_MAP_SIZE || vgc_addr_map2 == 0) return -1;
    int v = (int)vgc_atomic_load_u16(&vgc_addr_map2[idx]);
    return v ? v - 1 : -1;
}

// cx-home/v#56 lever 10: the card tables by chunk. A card is one byte per
// 8 KB page (VGC_CHUNK_CARD_SHIFT = vgc_page_shift), and the cards of a 64 MB
// chunk of the address space are one table of 8,192 bytes, found from an
// address by one shift (vgc_chunk_cards[addr >> VGC_ADDR_SHIFT]) and indexed
// by the page's offset in the chunk — no arena lookup: the generated C's
// write-barrier gate (cgen's vgc_wb_gate, the native header's) reads any
// arena's card inline and vgc_wb_store sets it without vgc_find_arena. Before,
// every arena carried its own table and the gate read the record of ONE arena
// (the one at the range's low end, vgc_wb_hp), so a store into any other
// arena called vgc_wb_store, which resolved the arena out of line
// (vgc_wb_store_slow): under the young regime that arena was the nursery's
// first, where the young test already answers, and every store into an old
// object called — 45 % of binary-trees 18's samples in the cx image (A: 20 %
// under the permanent regime; measure/bin/collector-epic/w89/profile.md). A
// chunk's table is allocated when the first arena touching the chunk is
// carved (vgc_chunk_cards_register, under the heap lock, before the arena is
// published) and never freed; the list of registered chunks is the stop's
// walk (vgc_minor_cards, vgc_cards_count, vgc_cards_clear). Both tables are
// static tables the data-segment root scan leaves out (vgc_static_tables).
// cx-core-code#392 K1: a card byte is 512 B (8 bits, one for each 64 B
// granule: the gate's VGC_WB_GRAN_SHIFT), so a chunk's table is 128 KB of
// address space, resident only where stores land; the stop's walks read the
// arenas' carved extent, never a whole table (vgc_cards_piece).
#define VGC_CHUNK_CARD_SHIFT 9
#define VGC_CHUNK_CARDS (1u << (VGC_ADDR_SHIFT - VGC_CHUNK_CARD_SHIFT))
// https://github.com/cx-home/v/issues/134 (slice V1): the settled pages. One
// byte for each 8 KB heap page of the chunk, after the chunk's cards in the
// same table: non-zero while the page belongs to a settled permanent span
// (vgc_perm_settle sets it under a stop, vgc_perm_unsettle clears it). The
// permanent re-scan drops a word that points into such a page without
// resolving its span (vgc_scan_perm_obj). 8,192 bytes a chunk, resident only
// where a settled span lies.
#define VGC_CHUNK_SPAGE_SHIFT 13
#define VGC_CHUNK_SPAGES (1u << (VGC_ADDR_SHIFT - VGC_CHUNK_SPAGE_SHIFT))
// the registered chunks, in order (65536 chunks = 4 TB of arenas, past any
// heap the arena ceiling allows)
#define VGC_CHUNK_LIST_MAX 65536
static uint32_t vgc_chunk_list[VGC_CHUNK_LIST_MAX];
static int vgc_chunk_n;

// Registers the chunks [base, base + size) touches: a table for each that has
// none. Returns 0 when a table could not be allocated (the arena is not
// carved then: a store into it would set no card).
static inline int vgc_chunk_cards_register(uintptr_t base, size_t size) {
    uintptr_t lo = base >> VGC_ADDR_SHIFT;
    uintptr_t hi = (base + size - 1) >> VGC_ADDR_SHIFT;
    if (hi >= VGC_ADDR_MAP_SIZE || !vgc_addr_tables_init()) return 0;
    for (uintptr_t i = lo; i <= hi; i++) {
        if (vgc_atomic_load_u64(&vgc_chunk_cards[i]) != 0) continue;
        if (vgc_chunk_n >= VGC_CHUNK_LIST_MAX) return 0;
        unsigned char* t = (unsigned char*)vgc_os_alloc(VGC_CHUNK_CARDS + VGC_CHUNK_SPAGES);
        if (t == 0) return 0;
        vgc_chunk_list[vgc_chunk_n++] = (uint32_t)i;
        vgc_atomic_store_u64(&vgc_chunk_cards[i], (uint64_t)(uintptr_t)t); // RELEASE: the table before the arena
    }
    return 1;
}

// The table of the chunk addr lies in, or 0 (no arena touches that chunk).
static inline unsigned char* vgc_chunk_cards_of(uintptr_t addr) {
    uintptr_t i = addr >> VGC_ADDR_SHIFT;
    if (i >= VGC_ADDR_MAP_SIZE || vgc_chunk_cards == 0) return 0;
    return (unsigned char*)(uintptr_t)vgc_atomic_load_u64(&vgc_chunk_cards[i]);
}
// The settled-page byte of addr's page, or 0 (no arena touches that chunk).
static inline unsigned char* vgc_spage_ptr(uintptr_t addr) {
    unsigned char* t = vgc_chunk_cards_of(addr);
    if (t == 0) return 0;
    return t + VGC_CHUNK_CARDS + ((addr >> VGC_CHUNK_SPAGE_SHIFT) & (VGC_CHUNK_SPAGES - 1));
}
// The same byte's value for an address inside [vgc_arena_lo, vgc_arena_hi):
// every chunk an arena touches is below VGC_ADDR_MAP_SIZE and the table of
// tables exists (vgc_chunk_cards_register ran before the arena was carved),
// so the two bounds vgc_chunk_cards_of tests hold; a chunk between two arenas
// may have no table.
static inline int vgc_spage_in(uintptr_t addr) {
    const unsigned char* t = (const unsigned char*)(uintptr_t)vgc_atomic_load_u64(&vgc_chunk_cards[addr >> VGC_ADDR_SHIFT]);
    if (t == 0) return 0;
    return t[VGC_CHUNK_CARDS + ((addr >> VGC_CHUNK_SPAGE_SHIFT) & (VGC_CHUNK_SPAGES - 1))];
}
// vgc_perm_words_skip (the permanent re-scan's word loop, under a stop): from
// a, passes every word that needs nothing — a word outside the arena range
// [alo, alo + alen) that is no closure address ([clo, clo + clen)), and a word
// into a settled page — and returns the address of the first word that needs
// the full path (or the first address whose word would end past hi). The
// table of tables is read plainly: a chunk's table is published before its
// arena is carved and never freed, and no arena is carved under the stop.
// Seven instructions a word outside the arenas, fourteen a word into a
// settled page (arm64, -O2).
VGC_NO_ASAN static inline uintptr_t vgc_perm_words_skip(uintptr_t a, uintptr_t hi, uintptr_t alo, uintptr_t alen,
                                                        uintptr_t clo, uintptr_t clen) {
    unsigned char** const tabs = vgc_chunk_cards;
    if (hi < sizeof(uintptr_t) || a > hi - sizeof(uintptr_t)) return a;
    const uintptr_t* p = (const uintptr_t*)a;
    const uintptr_t* const last = (const uintptr_t*)(hi - sizeof(uintptr_t)); // a word at p <= last ends by hi
    for (; p <= last; p++) {
        const uintptr_t v = *p;
        if (v - alo >= alen) {
            if (v - clo < clen) break; // a closure address: the full path
            continue;
        }
        const unsigned char* t = tabs[v >> VGC_ADDR_SHIFT];
        if (t == 0 || t[VGC_CHUNK_CARDS + ((v >> VGC_CHUNK_SPAGE_SHIFT) & (VGC_CHUNK_SPAGES - 1))] == 0) break;
    }
    return (uintptr_t)p;
}
static inline int vgc_chunk_count(void) { return vgc_chunk_n; }
static inline uintptr_t vgc_chunk_base_at(int n) { return (uintptr_t)vgc_chunk_list[n] << VGC_ADDR_SHIFT; }
static inline unsigned char* vgc_chunk_table_at(int n) { return vgc_chunk_cards[vgc_chunk_list[n]]; }
// The table of tables, for the gate's global (vgc_wb_cards).
// vgc_init reads it once (single-threaded): the tables exist from then on.
static inline void* vgc_chunk_cards_table(void) { vgc_addr_tables_init(); return (void*)vgc_chunk_cards; }

// ============================================================
// Thread creation (for GC workers - avoids V's spawn which
// causes import cycles with builtin -> sync.threads -> builtin)
// ============================================================
typedef void (*vgc_thread_fn)(void);

#ifdef _WIN32
static inline void vgc_start_thread(vgc_thread_fn fn) {
    CreateThread(NULL, 0, (LPTHREAD_START_ROUTINE)fn, NULL, 0, NULL);
}
#else
#include <pthread.h>
static void* _vgc_thread_trampoline(void* arg) {
    vgc_thread_fn fn = (vgc_thread_fn)arg;
    fn();
    return NULL;
}
static inline void vgc_start_thread(vgc_thread_fn fn) {
    pthread_t tid;
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    pthread_create(&tid, &attr, _vgc_thread_trampoline, (void*)fn);
    pthread_attr_destroy(&attr);
}
// As vgc_start_thread, reporting failure: 0 = started (cx-home/v#16: the mark pool
// counts only threads that exist, or the collector would wait for a phantom).
static inline int vgc_start_thread_rc(vgc_thread_fn fn) {
    pthread_t tid;
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    int rc = pthread_create(&tid, &attr, _vgc_thread_trampoline, (void*)fn);
    pthread_attr_destroy(&attr);
    return rc;
}
#endif
#ifdef _WIN32
static inline int vgc_start_thread_rc(vgc_thread_fn fn) {
    return CreateThread(NULL, 0, (LPTHREAD_START_ROUTINE)fn, NULL, 0, NULL) == NULL ? 1 : 0;
}
#endif

// Give the core up (an idle marker spinning on termination, the collector
// waiting for the pool): under an oversubscribed box a pure spin steals the
// time the marker holding work needs.
#ifdef _WIN32
  static inline void vgc_yield(void) { SwitchToThread(); }
#else
  #include <sched.h>
  static inline void vgc_yield(void) { sched_yield(); }
#endif

// cx-private#1923 §2: the schedule-perturbation mode's draw (vgc_perturb). Each thread
// steps its own xorshift64 sequence, seeded from the mode's seed and the thread's
// stack address the first time it draws after vgc_perturb_set (a new generation).
// Answers 0 (no yield), 1 (give the core up) or 2 (sleep 50 us: off the core long
// enough for another thread to run its critical section through).
#if defined(VGC_TLS)
  static VGC_TLS uint64_t _vgc_perturb_rng = 0;
  static VGC_TLS uint64_t _vgc_perturb_rng_gen = 0;
#else
  static uint64_t _vgc_perturb_rng = 0;
  static uint64_t _vgc_perturb_rng_gen = 0;
#endif
static inline int vgc_perturb_draw(uint32_t permille, uint64_t seed, uint64_t gen) {
  uint64_t x = _vgc_perturb_rng;
  if (_vgc_perturb_rng_gen != gen || x == 0) {
    uint64_t here = (uint64_t)(uintptr_t)&x;
    x = (seed + 0x9E3779B97F4A7C15ull) ^ (here * 0xBF58476D1CE4E5B9ull);
    if (x == 0) x = 1;
    _vgc_perturb_rng_gen = gen;
  }
  x ^= x << 13; x ^= x >> 7; x ^= x << 17;
  _vgc_perturb_rng = x;
  if ((uint32_t)((x >> 20) % 1000u) >= permille) return 0;
  return ((x >> 8) & 7u) == 0 ? 2 : 1;
}
#ifdef _WIN32
  static inline int vgc_ncpu(void) { SYSTEM_INFO si; GetSystemInfo(&si); return (int)si.dwNumberOfProcessors; }
  static inline int vgc_box_busy(int ncpu) { (void)ncpu; return 0; }
  static inline int vgc_box_free_cpus(int ncpu, int own) { (void)own; return ncpu; }
#else
  #include <unistd.h>
  static inline int vgc_ncpu(void) { long n = sysconf(_SC_NPROCESSORS_ONLN); return n < 1 ? 1 : (int)n; }
  // cx-home/v#16: is the box oversubscribed right now? The 1-minute load
  // average against twice the online CPUs; a pool phase whose threads get no
  // core waits on the preempted one at the join, so the walks stay serial
  // then. Measured on 28 cores: at load 30-35 the eight walkers still paid
  // (T16 clear 1029 -> 220 us), at load 60-110 they lost (T8 clear 627 ->
  // 2321 us); the line sits between.
  static inline int vgc_box_busy(int ncpu) {
      double la[1];
      if (getloadavg(la, 1) != 1) return 0;
      return la[0] >= 2.0 * (double)ncpu;
  }
  // cx-home/v#16: the CPUs the rest of the box leaves this collection, for the
  // walks' count. The load average counts this process's own mutators, which
  // are parked while the walks run, so they are taken back out (`own`, the
  // registered mutators; a blocked one is subtracted too, which errs towards
  // walking). The twice-the-CPUs line above let four walkers run on a 4-vCPU CI
  // runner beside three other test processes (load 4-8): a phase's join then
  // waited a scheduler quantum on a preempted walker, and vgc_grow_gate_growing's
  // pause doubled (86 -> 130 ms, 158 -> 233 ms, CI vgc 38046128855/38047241158).
  static inline int vgc_box_free_cpus(int ncpu, int own) {
      double la[1];
      if (getloadavg(la, 1) != 1) return ncpu;
      double other = la[0] - (double)own;
      if (other < 0) other = 0;
      int fr = ncpu - (int)(other + 0.5);
      return fr < 0 ? 0 : fr;
  }
#endif

// ============================================================
// Thread-exit deregistration.
// A pthread-key destructor runs in normal thread context when a
// thread exits and calls back into the V GC, which marks the cache
// slot unregistered and reclaims it. This is what lets stop-the-world
// count only LIVE mutators (not every thread that ever registered)
// and keeps the fixed cache array from being exhausted by churn.
// ============================================================
#include <setjmp.h>
// Run a GC cycle with the COLLECTOR thread's callee-saved registers spilled
// onto this frame and its stack range recorded to include them. The triggering
// thread is typically mid-mutator-loop (e.g. holding `last` in a register), and
// its own root scan would otherwise miss those registers -> swept live data.
// `buf` stays alive across the whole collection (mark+sweep) since the body
// runs nested here. vgc_gc_start must NOT re-record the collector's own range.
extern VGC_V_EXPORT void vgc_gc_start(void);
// cx-home/v#66: the top of a spill trampoline's jmp_buf, word-aligned upward —
// the scan reads [sp, top) at aligned words only (vgc_scan_thread_stack): it is
// the trampoline's own frame below the spilled callee-saved registers, all of
// them aligned words, and a byte-offset read across two of them made a false
// root at -O2. 0 when the stack grows up or the buffer is not at the range's
// bottom, which keeps the byte-offset scan for the whole range.
static inline uintptr_t vgc_spill_top(uintptr_t sp, uintptr_t base, void* buf, size_t n) {
    uintptr_t top = ((uintptr_t)buf + n + sizeof(uintptr_t) - 1) & ~(uintptr_t)(sizeof(uintptr_t) - 1);
    if (base < sp || (uintptr_t)buf < sp || top > base) { return 0; }
    return top;
}
VGC_NO_ASAN static inline void vgc_run_gc_spilled(uintptr_t* lo, uintptr_t* hi, uintptr_t* spill_hi, uintptr_t base) {
    jmp_buf buf;
    setjmp(buf);
    // Anchor at the REAL stack pointer (not the frame pointer): `buf` holding the
    // spilled callee-saved registers lives BELOW the frame pointer, so a range
    // anchored there would miss it (see vgc_real_sp). Clamp to <= &buf so the spill
    // area is covered even on a target without an SP-read primitive.
    uintptr_t sp = vgc_real_sp();
    if ((uintptr_t)&buf < sp) { sp = (uintptr_t)&buf; }
    if (base >= sp) { *lo = sp; *hi = base; } else { *lo = base; *hi = sp; }
    *spill_hi = vgc_spill_top(sp, base, &buf, sizeof(buf));
    vgc_asan_note_thread(-1); // cx-home/v#92
    vgc_gc_start();
    vgc_keep_alive(&buf);
}

// cx-home/v#90: the words a thread holds before the heap's first mapping. The
// trampoline above spills the collecting thread's callee-saved registers every
// cycle, and a register main never writes keeps what the process start left in
// it for the life of the process: darwin x86-64's dyld leaves r13 naming a page
// it had freed, the heap's first arena was mapped over it in more runs than not,
// and in about one in eight the span carved at that page held vgc_perm_test's
// transient, rooted for good (9,375 KB). Before the first mapping no word can
// reference the heap, so vgc_preheap_guard takes the registers (a setjmp, as
// the trampoline does) and every word from that buffer to the stack's top, and
// maps one PROT_NONE page at each page they name that is FREE: no arena can be
// mapped over it, so those words never name a heap object. A page already
// mapped (an image, dyld's data, the stack) is left alone; the stack's own
// addresses are skipped. Once, under the heap lock (vgc_preheap_guard_once,
// before the carve's or the nursery's mapping); at most VGC_PREHEAP_PAGES pages
// and VGC_PREHEAP_BYTES of stack. inherited_regs/inherited.v reads the registers.
#define VGC_PREHEAP_PAGES 64
#define VGC_PREHEAP_BYTES (256 * 1024)
static int vgc_preheap_ran = 0;
static int vgc_preheap_pages = 0;
#if defined(_WIN32)
  static inline void vgc_preheap_guard_once(void) { vgc_preheap_ran = 1; }
#else
  static inline int vgc_preheap_guard_page(uintptr_t pg, size_t ps) {
    #if defined(MAP_FIXED_NOREPLACE)
      void* p = mmap((void*)pg, ps, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE | MAP_FIXED_NOREPLACE, -1, 0);
    #else
      void* p = mmap((void*)pg, ps, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
    #endif
      if (p == MAP_FAILED) return 0;
      // a hint the kernel did not take: the page is mapped already
      if ((uintptr_t)p != pg) { munmap(p, ps); return 0; }
      return 1;
  }
  VGC_NO_ASAN __attribute__((noinline)) static int vgc_preheap_guard(void) {
      jmp_buf buf;
      setjmp(buf);
      uintptr_t from = ((uintptr_t)&buf + sizeof(uintptr_t) - 1) & ~(uintptr_t)(sizeof(uintptr_t) - 1);
      uintptr_t to = (uintptr_t)&buf + sizeof(buf);
      uintptr_t slo = 0, shi = 0;
      if (vgc_get_stack_bounds(&slo, &shi) && from >= slo && from < shi) {
          to = shi - from > VGC_PREHEAP_BYTES ? from + VGC_PREHEAP_BYTES : shi;
      } else {
          slo = 0; shi = 0;
      }
      size_t ps = (size_t)getpagesize();
      uintptr_t seen[VGC_PREHEAP_PAGES];
      int nseen = 0, got = 0;
      for (uintptr_t a = from; a + sizeof(uintptr_t) <= to && nseen < VGC_PREHEAP_PAGES; a += sizeof(uintptr_t)) {
          uintptr_t v = *(volatile uintptr_t*)a;
          if (v < 0x10000) continue;
      #if UINTPTR_MAX > 0xFFFFFFFFu
          if (v >= (uintptr_t)0x800000000000ull) continue; // above user space
      #endif
          if (v >= slo && v < shi) continue; // this thread's stack
          uintptr_t pg = v & ~(uintptr_t)(ps - 1);
          int dup = 0;
          for (int i = 0; i < nseen; i++) { if (seen[i] == pg) { dup = 1; break; } }
          if (dup) continue;
          seen[nseen++] = pg;
          got += vgc_preheap_guard_page(pg, ps);
      }
      vgc_keep_alive(&buf);
      return got;
  }
  static inline void vgc_preheap_guard_once(void) {
      if (vgc_preheap_ran) return;
      vgc_preheap_ran = 1;
      vgc_preheap_pages = vgc_preheap_guard();
  }
#endif
static inline int vgc_preheap_guarded(void) { return vgc_preheap_pages; }

// cx-home/v#51: the frames between a collection's caller and the trampoline
// above (gc_collect and the runtime calls under it, the jmp_buf whose signal
// mask setjmp leaves unwritten) are carved out of stack that earlier calls at
// that depth used. A slot they reserve but never write keeps what a returned
// call left there, and the conservative scan of [trampoline sp, top] reads it
// as a root: CI 39107667199 marked a dropped node at an arena's base in the
// last cycle that no word held once the program's later calls had written
// over the stack (and with it a 1 KB buffer's span);
// bench/parallel-alloc/vgc_dead_stack_test.v plants the case. vgc_clear_dead_stack zeroes
// VGC_DEAD_STACK_BYTES of the dead stack below its caller in a frame of its
// own (a real local array, so a signal handler's frame never lands in what is
// being written), so the collection's frames read zero where they do not
// write. It is skipped when the thread's known stack lacks the room or the SP
// is off it (a foreign stack, cx #743).
#define VGC_DEAD_STACK_BYTES 8192
#if defined(_MSC_VER) && !defined(__clang__)
  __declspec(noinline) static void vgc_zero_dead_stack(void) {
#else
  VGC_NO_ASAN __attribute__((noinline)) static void vgc_zero_dead_stack(void) {
#endif
    volatile uintptr_t pad[VGC_DEAD_STACK_BYTES / sizeof(uintptr_t)];
    for (size_t i = 0; i < VGC_DEAD_STACK_BYTES / sizeof(uintptr_t); i++) pad[i] = 0;
}
static inline void vgc_clear_dead_stack(uintptr_t limit_lo, uintptr_t limit_hi) {
    uintptr_t sp = vgc_real_sp();
    if (limit_lo < limit_hi && (sp < limit_lo + 8 * VGC_DEAD_STACK_BYTES || sp > limit_hi)) return;
    vgc_zero_dead_stack();
}
// cx-home/v#102: the clear above runs in the frame of the collection's entry
// (gc_collect, vgc_force_collect), which is laid before it: a slot that frame
// reserves and writes only after the collection kept a dropped block a sibling
// call left at that depth (vgc_force_collect's fp-0x10 under clang -O0 without
// -d vgc_concurrent: vgc_const_word_test's 4 MB carve). vgc_clear_caller_dead_stack
// is what an entry calls FIRST, from a frame with no locals of its own, so the
// entry's body, called next from the same frame, is laid on cleared stack.
// No C frame can clear the stack it is laid on: whatever slot it reserves and
// does not write stays (the x86_64 stack-protector canary's alignment hole at
// rbp-0x10, the 8 bytes under arm64's saved x27/x28 — the body's own slots
// there read a dropped block: vgc_const_word_test rc 3 on ardec-dev3). So the
// VGC_CALLER_CLEAR_BYTES under the stack pointer are zeroed first in the
// entry's own frame (inlined, no frame of its own: gcc / clang on arm64 and
// x86_64; nothing below the stack pointer is live in a frame that calls out),
// then the 8 KB below as vgc_clear_dead_stack zeroes them, under its guard
// (the thread's known stack lacks the room, or the SP is off it) read from
// the thread's own bounds — no argument, so the caller keeps no local.
#define VGC_CALLER_CLEAR_BYTES 512
#if defined(_MSC_VER) && !defined(__clang__)
  __declspec(noinline) static void vgc_clear_caller_dead_stack_below(void) {
#else
  VGC_NO_ASAN __attribute__((noinline)) static void vgc_clear_caller_dead_stack_below(void) {
#endif
    uintptr_t lo = 0, hi = 0;
    uintptr_t sp = vgc_real_sp();
    if (vgc_get_stack_bounds(&lo, &hi) && lo < hi && (sp < lo + 8 * VGC_DEAD_STACK_BYTES || sp > hi)) return;
    vgc_zero_dead_stack();
}
#if (defined(__clang__) || defined(__GNUC__)) && !defined(__TINYC__) && (defined(__aarch64__) || defined(__x86_64__))
  __attribute__((always_inline)) static inline void vgc_clear_caller_dead_stack(void) {
  #if defined(__aarch64__)
    __asm__ __volatile__(
        "mov x9, sp\n\t"
        "sub x10, x9, #" "512" "\n\t"
        "1:\n\t"
        "stp xzr, xzr, [x10], #16\n\t"
        "cmp x10, x9\n\t"
        "b.lo 1b\n\t"
        ::: "x9", "x10", "memory", "cc");
  #else
    __asm__ __volatile__(
        "lea -512(%%rsp), %%rdi\n\t"
        "mov $64, %%ecx\n\t"
        "xor %%eax, %%eax\n\t"
        "cld\n\t"
        "rep stosq\n\t"
        ::: "rdi", "rcx", "rax", "memory", "cc");
  #endif
    vgc_clear_caller_dead_stack_below();
  }
#else
  static inline void vgc_clear_caller_dead_stack(void) { vgc_clear_caller_dead_stack_below(); }
#endif

// ── Waiting out a stop-the-world (cx-private#1893) ─────────────────────────
// A mutator parked at a safepoint used to spin on gc_stop_flag with the CPU's
// pause/yield hint for the WHOLE collection (mark + sweep, milliseconds under a
// server's heap). Every parked mutator then stays runnable, so on a box with
// more registered threads than cores (an http server: reactors + the executor
// pool + the load generator) the spinners compete with the collector for
// cores and the collection — the pause every mutator waits out — stretches
// (the sampled hot spot: the `yield; ldapr; cbnz` loop, cx-examples#369).
// vgc_wait_flag_clear spins briefly (a back-to-back cycle or a short sweep is
// answered with no syscall), then BLOCKS in the kernel on the flag's address
// (darwin __ulock_wait, linux futex), bounded by a 1 ms timeout so a missed
// wake costs at most that; vgc_wake_flag_waiters wakes them all when the
// collector drops the flag. How the flag-drop is awaited is irrelevant to
// soundness: the parker's spilled registers and recorded [sp, base] range are
// unchanged while it sleeps, and the kernel wait's frames are below sp.
#define VGC_PARK_SPINS 2000
#if defined(__APPLE__)
  extern int __ulock_wait(uint32_t operation, void* addr, uint64_t value, uint32_t timeout_us);
  extern int __ulock_wake(uint32_t operation, void* addr, uint64_t wake_value);
  #define VGC_UL_COMPARE_AND_WAIT 1u
  #define VGC_ULF_WAKE_ALL 0x00000100u
  #define VGC_ULF_NO_ERRNO 0x01000000u
  static inline void vgc_flag_block(uint32_t* flag) {
      (void)__ulock_wait(VGC_UL_COMPARE_AND_WAIT | VGC_ULF_NO_ERRNO, (void*)flag, 1, 1000);
  }
  static inline void vgc_wake_flag_waiters(uint32_t* flag) {
      (void)__ulock_wake(VGC_UL_COMPARE_AND_WAIT | VGC_ULF_WAKE_ALL | VGC_ULF_NO_ERRNO, (void*)flag, 0);
  }
#elif defined(__linux__)
  #include <linux/futex.h>
  #include <sys/syscall.h>
  #include <unistd.h>
  #include <time.h>
  #include <limits.h>
  static inline void vgc_flag_block(uint32_t* flag) {
      struct timespec ts = { 0, 1000000 };
      (void)syscall(SYS_futex, (void*)flag, FUTEX_WAIT_PRIVATE, 1, &ts, NULL, 0);
  }
  static inline void vgc_wake_flag_waiters(uint32_t* flag) {
      (void)syscall(SYS_futex, (void*)flag, FUTEX_WAKE_PRIVATE, INT_MAX, NULL, NULL, 0);
  }
#elif defined(_WIN32)
  static inline void vgc_flag_block(uint32_t* flag) { (void)flag; Sleep(0); }
  static inline void vgc_wake_flag_waiters(uint32_t* flag) { (void)flag; }
#else
  #include <unistd.h>
  static inline void vgc_flag_block(uint32_t* flag) { (void)flag; usleep(50); }
  static inline void vgc_wake_flag_waiters(uint32_t* flag) { (void)flag; }
#endif
// ============================================================
// Mark pool (cx-home/v#16): a parked mark worker waits while *flag == val
// (no timeout: the collector wakes it by advancing the generation), the
// collector wakes every waiter. macOS ulock / Linux futex; elsewhere a short
// sleep poll (FreeBSD: a worker's wake latency is then <= 200 us).
// ============================================================
#if defined(__APPLE__)
  static inline void vgc_mark_wait(uint32_t* flag, uint32_t val) {
      (void)__ulock_wait(VGC_UL_COMPARE_AND_WAIT | VGC_ULF_NO_ERRNO, (void*)flag, (uint64_t)val, 0);
  }
  static inline void vgc_mark_wake(uint32_t* flag) {
      (void)__ulock_wake(VGC_UL_COMPARE_AND_WAIT | VGC_ULF_WAKE_ALL | VGC_ULF_NO_ERRNO, (void*)flag, 0);
  }
#elif defined(__linux__)
  static inline void vgc_mark_wait(uint32_t* flag, uint32_t val) {
      (void)syscall(SYS_futex, (void*)flag, FUTEX_WAIT_PRIVATE, val, NULL, NULL, 0);
  }
  static inline void vgc_mark_wake(uint32_t* flag) {
      (void)syscall(SYS_futex, (void*)flag, FUTEX_WAKE_PRIVATE, INT_MAX, NULL, NULL, 0);
  }
#elif defined(_WIN32)
  static inline void vgc_mark_wait(uint32_t* flag, uint32_t val) { if (vgc_atomic_load_u32(flag) == val) Sleep(1); }
  static inline void vgc_mark_wake(uint32_t* flag) { (void)flag; }
#else
  #include <unistd.h>
  static inline void vgc_mark_wait(uint32_t* flag, uint32_t val) { if (vgc_atomic_load_u32(flag) == val) usleep(200); }
  static inline void vgc_mark_wake(uint32_t* flag) { (void)flag; }
#endif
static inline void vgc_wait_flag_clear(uint32_t* flag) {
    int spins = 0;
    while (vgc_atomic_load_u32(flag) != 0) {
        if (spins < VGC_PARK_SPINS) {
            spins++;
            vgc_cpu_pause();
        } else {
            vgc_flag_block(flag);
        }
    }
}

// Park at a safepoint with callee-saved registers spilled onto THIS frame, so
// the GC's conservative stack scan sees roots that live only in registers (a
// hot loop variable like `last` is often kept in a callee-saved register and
// never written to the stack). `buf` is kept alive across the spin so the
// recorded [lo,hi] range, which covers this frame, includes the spilled regs.
VGC_NO_ASAN static inline void vgc_park_spill(uint32_t* stop_flag, uint32_t* stop_seq,
                                  uint32_t* stopped_count, uint32_t* my_stopped,
                                  uint32_t* my_park_seq, uintptr_t* range_lo,
                                  uintptr_t* range_hi, uintptr_t* spill_hi,
                                  uintptr_t stack_base) {
    jmp_buf buf;
    setjmp(buf);
    // Real SP, not the frame pointer: the spilled-register jmp_buf lives below the
    // frame pointer and must be inside the scanned range (see vgc_real_sp).
    uintptr_t sp = vgc_real_sp();
    if ((uintptr_t)&buf < sp) { sp = (uintptr_t)&buf; }
    if (stack_base >= sp) { *range_lo = sp; *range_hi = stack_base; }
    else { *range_lo = stack_base; *range_hi = sp; }
    *spill_hi = vgc_spill_top(sp, stack_base, &buf, sizeof(buf));
    vgc_asan_note_thread(-1); // cx-home/v#92
    // Stamp WHICH stop-cycle this park answers, BEFORE publishing stopped=1 (a
    // collector that trusts stopped therefore also sees a matching seq). A stale
    // stopped=1 from the previous cycle otherwise lets a back-to-back GC count a
    // WAKING thread as parked while it runs through mark+sweep — the mid-GC
    // mutator behind the #57/#58/#63/#145 sweep-while-live lineage.
    *my_park_seq = vgc_atomic_load_u32(stop_seq);
    vgc_atomic_store_u32(my_stopped, 1);
    vgc_atomic_add_u32(stopped_count, 1);
    vgc_wait_flag_clear(stop_flag);
    vgc_atomic_store_u32(my_stopped, 0);
    vgc_keep_alive(&buf);
}

// ── GC-safe blocking regions (cx #316) ──────────────────────────────────────
// A thread about to block indefinitely in an OS primitive (a parked executor's
// private-semaphore wait) registers as a GC-SAFE REGION so the cooperative
// collector treats it as already stopped: it is excluded from the park-wait
// count, never mach-suspended/resumed, and its cond_wait is never signal-
// interrupted — the STW suspend set becomes the AWAKE set, not the thread count.
//
// CONTRACT (soundness; every call site must satisfy it): between enter and
// exit the thread must NOT (1) allocate from the GC heap (the collector also
// reads+resets this thread's un-flushed live_delta accounting under STW),
// (2) store a GC-heap POINTER anywhere (scalar stores to already-reachable
// objects — semaphore counters, pthread internals — are fine), or (3) acquire
// a reference to a GC object it uses after exit beyond what is reachable at
// entry from [range_lo, stack_base], from the reg_save snapshot, or from other
// roots that stay live for the whole region. The collector then scans the
// ENTRY-time stack prefix conservatively plus the off-stack register snapshot;
// frames the blocking call pushes BELOW range_lo are unscanned by construction
// (per the contract they hold no GC state the thread relies on after exit).
// Scanning the prefix while the thread wakes concurrently is sound: the region
// above range_lo is quiescent by contract, aligned word loads cannot tear, and
// anything newly observed is either a non-pointer (over-retention at worst) or
// an already-reachable pointer.
//
// The callee-saved registers are captured at the entry's first statement
// (VGC_ENTRY_REGS below: asm on arm64 / x86-64, setjmp elsewhere), not in
// this function, and copied OFF-STACK into reg_save (this thread's slot in
// vgc_heap.caches[]): unlike the parker — whose frame stays alive across the
// whole spin — THIS frame dies when enter returns and the blocking call's
// frames reuse its addresses, so a stack-resident spill would be overwritten
// while the collector still needs it. That off-stack copy is the one delta
// from the field-proven park_spill shape.
// On BSD-lineage libcs (darwin included) plain setjmp SAVES THE SIGNAL MASK —
// a sigprocmask SYSCALL per call. vgc_park_spill can afford that (it runs once
// per thread per STW); this primitive runs at PARK FREQUENCY (every executor
// park under load), where a per-call syscall measurably drags dispatch
// throughput. _setjmp spills the same callee-saved registers without the
// mask — and the mask is not a GC root.
#if defined(__APPLE__) || defined(__FreeBSD__) || defined(__NetBSD__) || defined(__OpenBSD__)
  #define VGC_SPILL_SETJMP(b) _setjmp(b)
#else
  #define VGC_SPILL_SETJMP(b) setjmp(b) // glibc/musl setjmp does not save the mask
#endif
// vgc_spill_regs (cx-private#1886): the calling thread's callee-saved
// registers into `regs` (setjmp's buffer, word by word) and its real SP, for a
// thread that scans its OWN stack (vgc_safe_cache_quarantine).
VGC_NO_ASAN static inline uintptr_t vgc_spill_regs(uintptr_t* regs, int reg_max) {
    jmp_buf buf;
    memset(&buf, 0, sizeof(buf));
    VGC_SPILL_SETJMP(buf);
    uintptr_t sp = vgc_real_sp();
    if ((uintptr_t)&buf < sp) { sp = (uintptr_t)&buf; }
    size_t buf_bytes = sizeof(buf);
    int n = (int)(buf_bytes / sizeof(uintptr_t));
    if (n > reg_max) { n = reg_max; }
    const uintptr_t* w = (const uintptr_t*)&buf;
    for (int i = 0; i < n; i++) { regs[i] = w[i]; }
    for (int i = n; i < reg_max; i++) { regs[i] = 0; }
    vgc_keep_alive(&buf);
    return sp;
}
// VGC_ENTRY_REGS(regs, reg_max): the calling function's callee-saved registers
// AS THE FUNCTION WAS ENTERED, into regs[0..reg_max) (reg_max >= 19; the tail
// zeroed, unused words shade nothing). Its one user is
// vgc_safe_region_enter_capture below: the FIRST statement of a function that
// takes no argument, with no call before it (regs is left uninitialised — a
// zeroing call before the capture made clang x86-64 hold the buffer's address
// in rbx across the bzero), whose caller blocks after it returns.
//
// Why not a setjmp: setjmp records the registers as they are at the call, and
// by then the compiler may have moved a value into a callee-saved register —
// anything it needs after the call (clang -O2 arm64 put the buffer's own
// address in x19 before the _setjmp; the earlier vgc_safe_enter_spill had its
// six arguments in x19..x24). The caller's values were then only in the
// prologue's save slots, in a frame that dies before the blocking call opens
// its frames on it (vgc_safe_region_callee_saved_test: a block held in x19
// across pthread_join freed). Here an asm statement stores the callee-saved
// registers itself and DECLARES THEM CLOBBERED: the compiler may keep no value
// in them across the statement, so nothing before it in a function with no
// argument (the address operand is pinned to a scratch register) has given
// them a value, and the prologue only stored them. What it captures:
//   arm64 (AAPCS64, darwin and linux): x19..x28 and d8..d15 (18 words);
//   x86-64 SysV: rbx, r12..r15 (5 words); Win64 also rdi and rsi;
// then one more word, the caller's frame pointer (x29 / rbp): it cannot be
// named as a clobber where frames keep it, and where frames omit it (x86-64
// -fomit-frame-pointer) rbp is a general callee-saved register; using
// __builtin_frame_address(0) gives this function a frame record whose first
// word is the caller's x29 / rbp as it was at entry.
// Other targets (i386, riscv64, msvc x64) keep a setjmp at the first statement,
// the e8e77367bb snapshot taken earlier: not proven against the hoist above.
#define VGC_ENTRY_WORDS 32 // = vgc_safe_spill_words (vlib/builtin)
static inline void vgc_entry_regs_tail(uintptr_t* regs, int k, int reg_max, uintptr_t caller_fp) {
    int i = k;
    if (i < reg_max) { regs[i++] = caller_fp; }
    for (; i < reg_max; i++) { regs[i] = 0; }
}
static inline void vgc_entry_regs_copy(uintptr_t* regs, int reg_max, const uintptr_t* w,
                                       size_t buf_bytes, uintptr_t caller_fp) {
    // jmp_buf is int[] on macOS: count WORDS of its byte size (a bare
    // sizeof(buf)/sizeof(uintptr_t) trips clang's -Wsizeof-array-div under -cstrict).
    int n = (int)(buf_bytes / sizeof(uintptr_t));
    if (n > reg_max) { n = reg_max; }
    for (int i = 0; i < n; i++) { regs[i] = w[i]; }
    vgc_entry_regs_tail(regs, n, reg_max, caller_fp);
}
#if defined(_MSC_VER) && !defined(__clang__)
  #define VGC_CALLER_FP() ((uintptr_t)0)
#else
  #define VGC_CALLER_FP() (*(const volatile uintptr_t*)__builtin_frame_address(0))
#endif
#if (defined(__aarch64__) || defined(__arm64__)) && (defined(__GNUC__) || defined(__clang__))
  #define VGC_ENTRY_REGS(regs, reg_max) do { \
        register uintptr_t* vgc_entry_p_ __asm__("x9") = (uintptr_t*)(regs); \
        __asm__ __volatile__( \
            "stp x19, x20, [%0, #0]\n\t" \
            "stp x21, x22, [%0, #16]\n\t" \
            "stp x23, x24, [%0, #32]\n\t" \
            "stp x25, x26, [%0, #48]\n\t" \
            "stp x27, x28, [%0, #64]\n\t" \
            "stp d8, d9, [%0, #80]\n\t" \
            "stp d10, d11, [%0, #96]\n\t" \
            "stp d12, d13, [%0, #112]\n\t" \
            "stp d14, d15, [%0, #128]\n\t" \
            : : "r"(vgc_entry_p_) \
            : "memory", "x19", "x20", "x21", "x22", "x23", "x24", "x25", "x26", "x27", \
              "x28", "v8", "v9", "v10", "v11", "v12", "v13", "v14", "v15"); \
        vgc_entry_regs_tail((uintptr_t*)(regs), 18, (int)(reg_max), VGC_CALLER_FP()); \
    } while (0)
#elif defined(__x86_64__) && (defined(__GNUC__) || defined(__clang__)) && defined(_WIN64)
  #define VGC_ENTRY_REGS(regs, reg_max) do { \
        __asm__ __volatile__( \
            "movq %%rbx, 0(%0)\n\t" "movq %%r12, 8(%0)\n\t" "movq %%r13, 16(%0)\n\t" \
            "movq %%r14, 24(%0)\n\t" "movq %%r15, 32(%0)\n\t" \
            "movq %%rdi, 40(%0)\n\t" "movq %%rsi, 48(%0)\n\t" \
            : : "a"((uintptr_t*)(regs)) \
            : "memory", "rbx", "r12", "r13", "r14", "r15", "rdi", "rsi"); \
        vgc_entry_regs_tail((uintptr_t*)(regs), 7, (int)(reg_max), VGC_CALLER_FP()); \
    } while (0)
#elif defined(__x86_64__) && (defined(__GNUC__) || defined(__clang__))
  #define VGC_ENTRY_REGS(regs, reg_max) do { \
        __asm__ __volatile__( \
            "movq %%rbx, 0(%0)\n\t" "movq %%r12, 8(%0)\n\t" "movq %%r13, 16(%0)\n\t" \
            "movq %%r14, 24(%0)\n\t" "movq %%r15, 32(%0)\n\t" \
            : : "a"((uintptr_t*)(regs)) \
            : "memory", "rbx", "r12", "r13", "r14", "r15"); \
        vgc_entry_regs_tail((uintptr_t*)(regs), 5, (int)(reg_max), VGC_CALLER_FP()); \
    } while (0)
#else
  #define VGC_ENTRY_REGS(regs, reg_max) do { \
        jmp_buf vgc_entry_buf_; \
        memset(&vgc_entry_buf_, 0, sizeof(vgc_entry_buf_)); \
        VGC_SPILL_SETJMP(vgc_entry_buf_); \
        vgc_entry_regs_copy((uintptr_t*)(regs), (int)(reg_max), \
            (const uintptr_t*)&vgc_entry_buf_, sizeof(vgc_entry_buf_), VGC_CALLER_FP()); \
        vgc_keep_alive(&vgc_entry_buf_); \
    } while (0)
#endif
// vgc_safe_region_enter_capture: the GC-safe region's entry (vgc_safe_region_enter
// is a one-call wrapper over it). The snapshot is taken in THIS frame, first,
// into an uninitialised buffer, and handed to the rest of the entry
// (vgc_safe_region_enter_with, in vlib/builtin), which copies it into the
// thread's record; this frame and every one below it die before the caller's
// blocking call, so the record's copy is what the collector scans.
void vgc_safe_region_enter_with(void* entry_regs);
#if defined(__has_attribute)
  #if __has_attribute(uninitialized)
    #define VGC_ENTRY_UNINIT __attribute__((uninitialized))
  #endif
#endif
#ifndef VGC_ENTRY_UNINIT
  #define VGC_ENTRY_UNINIT
#endif
#if defined(_MSC_VER) && !defined(__clang__)
  __declspec(noinline) static void vgc_safe_region_enter_capture(void) {
#else
  VGC_NO_ASAN __attribute__((noinline)) static void vgc_safe_region_enter_capture(void) {
#endif
    // uninitialized: -gc e builds pass -ftrivial-auto-var-init=zero, whose
    // zeroing call would come before the capture (VGC_ENTRY_REGS fills every word)
    VGC_ENTRY_UNINIT uintptr_t regs[VGC_ENTRY_WORDS];
    VGC_ENTRY_REGS(regs, VGC_ENTRY_WORDS);
    vgc_safe_region_enter_with(regs);
    vgc_keep_alive(regs);
}
// vgc_safe_enter_spill records the region's stack range from HERE (the frames
// above lie within it) and publishes entry_regs, the VGC_ENTRY_WORDS words
// vgc_safe_region_enter_capture took, into the thread's record (reg_save).
static inline void vgc_safe_enter_spill(uint32_t* my_safe, uintptr_t* range_lo,
                                        uintptr_t* range_hi, uintptr_t stack_base,
                                        const uintptr_t* entry_regs,
                                        uintptr_t* reg_save, int reg_max) {
    uintptr_t sp = vgc_real_sp();
    if (stack_base >= sp) { *range_lo = sp; *range_hi = stack_base; }
    else { *range_lo = stack_base; *range_hi = sp; }
    int n = reg_max < VGC_ENTRY_WORDS ? reg_max : VGC_ENTRY_WORDS;
    int i = 0;
    for (; i < n; i++) { reg_save[i] = entry_regs[i]; }
    for (; i < reg_max; i++) { reg_save[i] = 0; }
    // Publish LAST (seq_cst): a collector that loads safe==1 (its load is after
    // its own seq_cst store of gc_stop_flag) is guaranteed to observe the
    // recorded range and the completed snapshot.
    vgc_atomic_store_u32(my_safe, 1);
}

// Leave the safe region. The order is load-bearing (the classic Dekker pairing
// against STW initiation): (1) seq_cst store safe=0 announces "about to run";
// (2) THEN load the stop flag. The collector does the mirror image — seq_cst
// store gc_stop_flag=1, THEN load safe — so seq_cst forbids the unsound
// interleaving where the collector still sees safe==1 (skips suspension) while
// this thread sees stop_flag==0 (runs through mark+sweep unscanned). Either
// the collector sees safe==0 and mach-suspends this thread as a straggler
// (externally scanned — sound), or this thread sees stop_flag==1 and spins
// here until the world resumes (its entry-time roots stay valid throughout —
// it has created no new GC state since enter, per the contract).
// Wait shape: a SLEEPING wait, not a burn. A wake that collides with an
// in-flight STW must idle until the world resumes (multi-ms under load); a
// cpu_pause busy-spin here put every collided waker on a core for the WHOLE
// pause — measured (sample, no-op serve at CX_HTTP_HOT=16): the spin was the
// 4th-hottest leaf in the process and throughput dropped ~20% vs baseline,
// because the spinners starve the single-threaded collector (and the serve
// plane) of cores exactly while the pause runs. A short pause-spin covers the
// common tail-of-pause collision; past it, usleep hands the core back (the
// resume latency cost is bounded by the sleep quantum and only paid by wakes
// that collided with a GC). The Dekker ordering above is unaffected — how the
// flag-drop is awaited is irrelevant to soundness.
// The two sides of the Dekker pair (cx-private#2079): the exiting thread
// stores safe=0, then loads gc_stop_flag (vgc_safe_exit_publish answers the
// load); the collector stores gc_stop_flag=1 (vgc_stop_flag_raise), then loads
// each thread's safe word. bench/parallel-alloc/vgc_safe_exit_dekker_test.v
// runs the two on two threads. Each side's store and its load of the other's
// word need a full fence between them: a release store and an acquire load give
// no store->load order (arm64: STLR then LDAPR; x86-64: a plain store then a
// plain load), so both sides could read the other's old value — the collector
// safe==1, the thread gc_stop_flag==0 — and the thread ran through mark and
// sweep unscanned, the sweep freeing what it allocated meanwhile (g1q6's
// fa_range_groups `parts`, 1 run in 30 on pbm1).
static inline uint32_t vgc_safe_exit_publish(uint32_t* my_safe, uint32_t* stop_flag) {
    vgc_atomic_store_u32(my_safe, 0);
    vgc_atomic_fence();
    return vgc_atomic_load_u32(stop_flag);
}
static inline void vgc_stop_flag_raise(uint32_t* stop_flag) {
    vgc_atomic_store_u32(stop_flag, 1);
    vgc_atomic_fence();
}
static inline void vgc_safe_exit_handshake(uint32_t* my_safe, uint32_t* stop_flag) {
    if (vgc_safe_exit_publish(my_safe, stop_flag) == 0) {
        return;
    }
    int spins = 0;
    while (vgc_atomic_load_u32(stop_flag) != 0) {
        if (++spins < 1000) {
            vgc_cpu_pause();
        } else {
#ifdef _WIN32
            Sleep(0);
#else
            usleep(100);
#endif
        }
    }
}

#ifndef _WIN32
extern VGC_V_EXPORT void vgc_thread_exit_cb(int idx);
static pthread_key_t _vgc_exit_key;
static pthread_once_t _vgc_exit_once = PTHREAD_ONCE_INIT;
static void _vgc_exit_destructor(void* val) {
    int idx = (int)(intptr_t)val - 1;
    if (idx >= 0) vgc_thread_exit_cb(idx);
}
static void _vgc_exit_key_init(void) {
    pthread_key_create(&_vgc_exit_key, _vgc_exit_destructor);
}
static inline void vgc_install_thread_exit(int idx) {
    pthread_once(&_vgc_exit_once, _vgc_exit_key_init);
    pthread_setspecific(_vgc_exit_key, (void*)(intptr_t)(idx + 1));
}
#else
// cx-home/v#20: Windows has no pthread-key destructor, so an exiting thread
// never left its slot: live_threads never fell, the cooperative STW waited for
// a dead thread to park (mt_sound T=8 did not finish in 58 min on windows-2025)
// and its freed stack range stayed registered. A fiber-local-storage callback
// fires when the thread exits (FlsAlloc, Vista+), looked up at run time so the
// mingw/tcc headers below _WIN32_WINNT 0x0600 need not declare it. It is
// skipped while the process shuts down (RtlDllShutdownInProgress): ExitProcess
// has already terminated the other threads, and one of them may hold
// cache_lock.
extern VGC_V_EXPORT void vgc_thread_exit_cb(int idx);
typedef void (WINAPI *vgc_fls_cb_t)(void*);
typedef DWORD (WINAPI *vgc_fls_alloc_t)(vgc_fls_cb_t);
typedef BOOL (WINAPI *vgc_fls_set_t)(DWORD, void*);
typedef BOOLEAN (WINAPI *vgc_shutdown_q_t)(void);
static volatile LONG _vgc_fls_state = 0; // 0 = not set up, 1 = setting up, 2 = ready
static DWORD _vgc_fls_idx = 0xFFFFFFFFu;  // FLS_OUT_OF_INDEXES
static vgc_fls_set_t _vgc_fls_set = 0;
static vgc_shutdown_q_t _vgc_shutdown_q = 0;
static void WINAPI _vgc_fls_destructor(void* val) {
    int idx = (int)(intptr_t)val - 1;
    if (idx < 0) return;
    if (_vgc_shutdown_q != 0 && _vgc_shutdown_q()) return;
    vgc_thread_exit_cb(idx);
}
static inline void vgc_install_thread_exit(int idx) {
  #ifdef VGC_NO_FLS_EXIT
    (void)idx;
    return; // A/B lever: no exit callback (slots never leave, the pre-#20 behaviour)
  #endif
    if (InterlockedCompareExchange(&_vgc_fls_state, 1, 0) == 0) {
        HMODULE k32 = GetModuleHandleA("kernel32.dll");
        HMODULE nt = GetModuleHandleA("ntdll.dll");
        vgc_fls_alloc_t fa = k32 ? (vgc_fls_alloc_t)(void*)GetProcAddress(k32, "FlsAlloc") : 0;
        _vgc_fls_set = k32 ? (vgc_fls_set_t)(void*)GetProcAddress(k32, "FlsSetValue") : 0;
        _vgc_shutdown_q = nt ? (vgc_shutdown_q_t)(void*)GetProcAddress(nt, "RtlDllShutdownInProgress") : 0;
        if (fa != 0 && _vgc_fls_set != 0) _vgc_fls_idx = fa(_vgc_fls_destructor);
        InterlockedExchange(&_vgc_fls_state, 2);
    }
    while (InterlockedCompareExchange(&_vgc_fls_state, 2, 2) != 2) Sleep(0);
    if (_vgc_fls_set != 0 && _vgc_fls_idx != 0xFFFFFFFFu)
        _vgc_fls_set(_vgc_fls_idx, (void*)(intptr_t)(idx + 1));
}
#endif

// ============================================================
// OS-level stop-the-world (darwin/mach) — the CORRECT STW for the minimal
// backstop collector. Unlike cooperative alloc-path safepoints, mach
// thread_suspend stops a thread in ANY state (incl. blocked in a syscall or a
// tight non-allocating loop), and thread_get_state yields its SP + full
// register file for root scanning. The suspend_world + stw_root_scan
// primitives were validated standalone before integration.
// ============================================================

// ============================================================
// Per-slot suspend records (cx-home/v#27, v#28, cx-core-code#116)
// Test hook (cx-private#2078, vgc_settle_resume_test): the next settle of the
// thread whose suspend handle is `t` takes one of its failure returns — mode 1
// the record no longer naming the target, mode 2 thread_info failing — once.
// Unset (mode 0) it costs the settle one load. darwin settles read it.
static volatile int vgc_test_settle_mode = 0;
static volatile uint32_t vgc_test_settle_port = 0;
static volatile int vgc_test_settle_taken = 0;
static inline void vgc_test_settle_fail(int mode, uint32_t t) {
    __atomic_store_n(&vgc_test_settle_port, t, __ATOMIC_RELAXED);
    __atomic_store_n(&vgc_test_settle_mode, mode, __ATOMIC_RELEASE);
}
static inline int vgc_test_settle_fail_taken(void) {
    return __atomic_load_n(&vgc_test_settle_taken, __ATOMIC_ACQUIRE);
}
static inline int vgc_test_settle_take(int mode, uint32_t t) {
    if (__builtin_expect(__atomic_load_n(&vgc_test_settle_mode, __ATOMIC_ACQUIRE) != mode, 1)) return 0;
    if (t == 0 || __atomic_load_n(&vgc_test_settle_port, __ATOMIC_RELAXED) != t) return 0;
    __atomic_store_n(&vgc_test_settle_mode, 0, __ATOMIC_RELAXED);
    __atomic_add_fetch(&vgc_test_settle_taken, 1, __ATOMIC_RELEASE);
    return 1;
}

// One record per mutator slot, indexed by the slot's cache index (the V layer's
// idx), in chunks of VGC_SUSP_CHUNK records allocated with vgc_os_alloc on
// demand (vgc_susp_chunk_ensure, called under cache_lock from the V-side
// chunk growth) — the former fixed vgc_{mac,lin,win}_slots[1024] tables with
// their linear port searches (O(N) per suspend, O(N^2) per stop-the-world) are
// gone. The collector names a record by slot index; a signal handler finds its
// own through the thread's TLS cache index (vgc_get_cache_idx — the target set
// it at registration, before it could become a suspend target). The forensic
// walks run to vgc_susp_hwm, the slots ever made addressable.
// ============================================================
#define VGC_SUSP_MAXREG 96   // 29 GP + fp + lr + 64 NEON lanes = 95 (arm64); x86_64 fills 15 + 32 XMM lanes (Windows, darwin) + 32 YMM-upper lanes (darwin with AVX) = 79
#define VGC_SUSP_CHUNK_SHIFT 6
#define VGC_SUSP_CHUNK (1 << VGC_SUSP_CHUNK_SHIFT)
#define VGC_SUSP_MAX_CHUNKS 4096 // == vgc_max_cache_chunks (vgc_d_vgc.c.v)
#if defined(__APPLE__)
  #include <mach/mach.h>
  #include <pthread.h>
#endif
typedef struct {
    volatile uint32_t port;    // this cycle's target (== caches[].mach_port); 0 = no suspend in flight
    volatile uint32_t acked;   // suspended + settled + registers captured (signal paths: handler parked)
    volatile uint32_t release; // signal paths: the collector asks the handler to leave
    volatile uintptr_t sp;     // captured stack pointer
    volatile int nregs;
    uintptr_t regs[VGC_SUSP_MAXREG];
#if defined(VGC_ASAN)
    void* volatile asan_fake;  // cx-home/v#92: the thread's ASan fake stack (vgc_asan_note_thread)
#endif
#if defined(__APPLE__) && defined(VGC_SIGNAL_SUSPEND)
    pthread_t pt;              // unused since cx-home/v#43 (the port is the key; kept for layout)
    semaphore_t sem;           // park semaphore (created once per slot, reused)
    volatile uint32_t sem_init;
#endif
#ifdef _WIN32
    HANDLE h;                  // open while suspended; closed at resume
#endif
} vgc_susp;
static vgc_susp* volatile vgc_susp_chunks[VGC_SUSP_MAX_CHUNKS];
static volatile int vgc_susp_hwm = 0;
// The mutator slot table itself (the V layer's VGC_Cache chunks, slot_size
// each) lives here too, beside the suspend records: _vinit zero-inits the V
// global vgc_heap after the module initialisers' first allocations registered
// the main thread, and a pointer table inside it would be wiped under main's
// TLS index (vgc_init re-registers main afterwards; see VGC_Heap).
static void* volatile vgc_cache_chunk_tab[VGC_SUSP_MAX_CHUNKS];
static volatile int vgc_ncache_chunk_cnt = 0;
static inline void* vgc_cache_chunk(int ci) { return vgc_cache_chunk_tab[ci]; }
static inline int vgc_ncache_chunks(void) { return vgc_ncache_chunk_cnt; }
static inline vgc_susp* vgc_susp_at(int idx) {
    if (idx < 0) return 0;
    int ci = idx >> VGC_SUSP_CHUNK_SHIFT;
    if (ci >= VGC_SUSP_MAX_CHUNKS) return 0;
    vgc_susp* c = vgc_susp_chunks[ci]; // volatile load; the record is reached through the pointer (dependency order)
    return c ? &c[idx & (VGC_SUSP_CHUNK - 1)] : 0;
}
// cx-home/v#92: ASan's fake stacks (VGC_NO_ASAN doc). vgc_asan_note_thread
// records the calling thread's fake stack in its suspend record (slot idx; -1 =
// the thread's own TLS slot). __asan_get_current_fake_stack creates the stack
// when detect_stack_use_after_return is on and answers 0 when it is off.
// vgc_asan_fake_frame answers 1 and the frame's [beg, end) when v lies in a
// live fake frame of slot idx's thread, 0 otherwise (always 0 without ASan).
#if defined(VGC_ASAN)
  extern void* __asan_get_current_fake_stack(void);
  extern void* __asan_addr_is_in_fake_stack(void* fake_stack, void* addr, void** beg, void** end);
  static inline void vgc_asan_note_thread(int idx) {
      if (idx < 0) idx = vgc_get_cache_idx();
      vgc_susp* r = vgc_susp_at(idx);
      if (r) r->asan_fake = __asan_get_current_fake_stack();
  }
  static inline int vgc_asan_fake_frame(int idx, uintptr_t v, uintptr_t* beg, uintptr_t* end) {
      vgc_susp* r = vgc_susp_at(idx);
      void* fs = r ? r->asan_fake : 0;
      if (!fs || v == 0) return 0;
      void* b = 0;
      void* e = 0;
      if (!__asan_addr_is_in_fake_stack(fs, (void*)v, &b, &e) || !b || (uintptr_t)e <= (uintptr_t)b) return 0;
      *beg = (uintptr_t)b;
      *end = (uintptr_t)e;
      return 1;
  }
#else
  static inline void vgc_asan_note_thread(int idx) { (void)idx; }
  static inline int vgc_asan_fake_frame(int idx, uintptr_t v, uintptr_t* beg, uintptr_t* end) {
      (void)idx; (void)v; (void)beg; (void)end;
      return 0;
  }
#endif
// Make slot idx's cache record and suspend record addressable (under
// cache_lock, from the V side's registration). 0 = the pointer table is
// exhausted or the OS refused a chunk. Both chunks are zero-filled.
static inline int vgc_cache_chunks_ensure(int idx, size_t slot_size) {
    if (idx < 0) return 0;
    int ci = idx >> VGC_SUSP_CHUNK_SHIFT;
    if (ci >= VGC_SUSP_MAX_CHUNKS) return 0;
    // The high-water mark moves for EVERY slot, not only for a new chunk: the
    // handler's fallback walk and the forensic walks run to it (an early return
    // here left it at 1 and the walk at slot 0 — the fixed tcc lane still wedged).
    if (idx + 1 > vgc_susp_hwm) vgc_susp_hwm = idx + 1;
    if (ci < vgc_ncache_chunk_cnt) return 1;
    if (vgc_susp_chunks[ci] == 0) {
        void* p = vgc_os_alloc(sizeof(vgc_susp) * VGC_SUSP_CHUNK);
        if (p == 0) return 0;
        vgc_susp_chunks[ci] = (vgc_susp*)p;
    }
    if (vgc_cache_chunk_tab[ci] == 0) {
        void* p = vgc_os_alloc(slot_size * VGC_SUSP_CHUNK);
        if (p == 0) return 0;
        vgc_cache_chunk_tab[ci] = p;
    }
    vgc_atomic_fence(); // both zeroed chunks and their pointers are visible before the count moves
    vgc_ncache_chunk_cnt = ci + 1;
    return 1;
}
// #58 forensic: is `val` present in ANY currently-suspended thread's captured
// register file? Returns slot index+1, or 0. Collector-context only (records
// are stable while the world is stopped).
static inline int vgc_captured_regs_contain(uintptr_t val) {
    int n = vgc_susp_hwm;
    for (int i = 0; i < n; i++) {
        vgc_susp* s = vgc_susp_at(i);
        if (s == 0 || vgc_atomic_load_u32(&s->port) == 0 || vgc_atomic_load_u32(&s->acked) == 0) continue;
        int nr = s->nregs;
        for (int r = 0; r < nr; r++)
            if (s->regs[r] == val) return i + 1;
    }
    return 0;
}
// #58 forensic: is slot idx currently suspended/parked (acked, not yet resumed)?
static inline int vgc_slot_is_acked(int idx) {
    vgc_susp* s = vgc_susp_at(idx);
    return (s != 0 && vgc_atomic_load_u32(&s->port) != 0 && vgc_atomic_load_u32(&s->acked) != 0) ? 1 : 0;
}
// A signal handler's own record: the slot the thread's TLS cache index names,
// when that record is armed for this thread (port == key) — O(1). Otherwise a
// walk of the armed records to the high-water mark: under the pthread-key TLS
// (tcc, VGC_FORCE_TLS_BY_KEY) the index is GONE while the thread runs its exit
// destructors — glibc's __nptl_deallocate_tsd and darwin's _pthread_tsd_cleanup
// clear every key's value before calling its destructor, and the cache-index
// key is created before the exit key — so an exiting builder spinning on
// cache_lock in vgc_thread_exit_cb while the collector's pass 1 signals it read
// -1 here, never acked, and the collector waited in settle for ever (CI vgc
// 38065594231 / 38070815065: Linux and FreeBSD, both on tcc, wedged in
// vgc_parallel_mark_test's child with the stop flag up; macOS falls back to
// cc, Windows has no handler). The walk is bounded by the live slots and only
// runs for a thread whose index does not name its record.
static inline vgc_susp* vgc_susp_self(int tls_idx, uint32_t key) {
    vgc_susp* s = vgc_susp_at(tls_idx);
    if (s != 0 && vgc_atomic_load_u32(&s->port) == key) return s;
    int n = vgc_susp_hwm;
    for (int i = 0; i < n; i++) {
        vgc_susp* c = vgc_susp_at(i);
        if (c != 0 && vgc_atomic_load_u32(&c->port) == key) return c;
    }
    return 0;
}
// The byte range of chunk ci's suspend records up to the high-water mark, for
// the collector's conservative scan (vgc_mark_roots). The fixed BSS tables these
// records replaced (vgc_mac/lin/win_slots[1024]) sat in the data segment and
// were scanned whole every cycle — captured register files of earlier cycles
// included — and the chunked records are vgc_os_alloc memory, outside it; the
// scan keeps that coverage. Returns 0 when the chunk holds no record.
// cx-private#1910: a fork child's suspend records. The parent's other threads
// did not survive the fork; a record whose handler instance had not left yet
// (acked still 1 — the straggler the scheduler had not run since the resume)
// would spin the child's first vgc_suspend_request forever (0x0acf). With the
// concurrent cycle the fork window covers the whole middle, not the few
// microseconds after a stop-the-world cycle's resume. Called from the child's
// atfork handler, single-threaded.
static inline void vgc_susp_reset_all(void) {
    for (int ci = 0; ci < VGC_SUSP_MAX_CHUNKS; ci++) {
        vgc_susp* c = vgc_susp_chunks[ci];
        if (c == 0) continue;
        for (int k = 0; k < VGC_SUSP_CHUNK; k++) { c[k].port = 0; c[k].acked = 0; c[k].release = 0; }
    }
}
static inline int vgc_susp_chunk_bounds(int ci, uintptr_t* lo, uintptr_t* hi) {
    if (ci < 0 || ci >= VGC_SUSP_MAX_CHUNKS) return 0;
    vgc_susp* c = vgc_susp_chunks[ci];
    int n = vgc_susp_hwm - (ci << VGC_SUSP_CHUNK_SHIFT);
    if (c == 0 || n <= 0) return 0;
    if (n > VGC_SUSP_CHUNK) n = VGC_SUSP_CHUNK;
    *lo = (uintptr_t)c;
    *hi = (uintptr_t)c + (uintptr_t)n * sizeof(vgc_susp);
    return 1;
}
// Read the SP + registers captured for slot idx. Returns 0 if the slot was not
// suspended this cycle (gone thread, skipped, or self-parked).
static inline int vgc_thread_regs(int idx, uintptr_t* sp_out, uintptr_t* regs, int max) {
    vgc_susp* s = vgc_susp_at(idx);
    if (s == 0 || vgc_atomic_load_u32(&s->acked) == 0) return 0;
    *sp_out = s->sp;
    int n = s->nregs < max ? s->nregs : max;
    for (int i = 0; i < n; i++) regs[i] = s->regs[i];
    return n;
}

#if defined(__APPLE__)
  #include <mach/mach.h>
  #include <mach/thread_act.h>
  #include <signal.h>
  #include <sys/ucontext.h>
  #include <pthread.h>
  #include <sched.h>
  #include <string.h>
  #include <errno.h> // ESRCH: distinguish a genuinely-gone thread from a transient pthread_kill failure

#if defined(VGC_MACH_SUSPEND)
  #error "VGC_MACH_SUSPEND (legacy heuristic-settle mach STW) was removed by cx #743: mach suspension IS the darwin default now, with a kernel-authoritative settle replacing the SP/PC-stability heuristic (which a 1-instruction spin loop defeats while still running). Build without the flag, or -DVGC_SIGNAL_SUSPEND for the signal path."
#endif
#if !defined(VGC_SIGNAL_SUSPEND)
  // ---- darwin DEFAULT: signal-free mach suspension (cx #743) -----------------
  // The suspend signal is DEAD under a signal-owning host runtime. libcx ships
  // as a -shared artifact linked/dlopened into foreign hosts; Go (>=1.14) owns
  // SIGURG for goroutine preemption, and Go >=1.26 initsig() installs its
  // handler over EVERY notify-class signal at runtime init (which runs AFTER
  // our dyld load-constructor vgc_init) and its sigfwdgo() never forwards
  // user-generated (SI_USER) signals to a pre-existing C handler — so a
  // pthread_kill-based suspend on ANY signal number is consumed by the host
  // and the ack never arrives (the 0x0acd unbounded wait observed in the Go
  // conformance lane). The reverse install order is as bad: our handler over
  // the host's breaks the host's async preemption, and the host's own STW then
  // wedges the whole process. Both directions + the mach control are pinned by
  // tools/vgc-debug/probes/go_host_suspend_probe (cx-private).
  //
  // thread_suspend/thread_get_state needs no signal delivery at all — the
  // structurally right suspension for a shared-library collector (Boehm does
  // the same on darwin). Under the DEFAULT cooperative-safepoint collector
  // this path only ever stops STRAGGLERS: threads blocked in a syscall
  // (external capture PROVEN complete for that class — GAP-1,
  // probes/neon_syscall_probe.c) or in tight non-allocating loops. The legacy
  // heuristic settle (spin until SP/PC stable across two reads — defeated by a
  // 1-instruction spin loop that is STILL RUNNING; the #145 capture window) is
  // replaced by a KERNEL-AUTHORITATIVE settle: after thread_suspend() returns,
  // poll thread_info() until run_state leaves TH_STATE_RUNNING — the target is
  // then off-CPU with suspend_count > 0, its user register file frozen until
  // thread_resume, and thread_get_state reads a stable snapshot at an
  // instruction boundary. The soundness invariant is unchanged: NEVER proceed
  // with a still-running mutator (a stale scanned window is a use-after-free
  // class) — the settle wait is unbounded with a loud periodic diagnostic
  // (0x0ace), and only a genuinely-gone thread (dead port) is skipped.
  // cx-home/v#28: the stop-the-world is two passes. vgc_suspend_request
  // thread_suspends the target (one mach trap, no settle); vgc_suspend_settle
  // then runs the kernel-authoritative settle + capture for each requested
  // slot. A target that was running when pass 1 reached it goes off-CPU while
  // pass 1 continues with the others, so the pause pays the per-thread
  // scheduling latency once, not once per thread.
  #define VGC_MAC_MAXREG VGC_SUSP_MAXREG
  #if defined(__x86_64__)
  // vgc_mac_x86_vector_regs: append a suspended thread's XMM0-15 (two 64-bit lanes each) and,
  // when the AVX state reads, the YMM upper halves (two lanes each) to regs[c..max); returns the
  // new count. The AVX state's first part is the float state, so one read serves both; without
  // AVX the float state alone (cx-home/cx-core-code#282).
  static inline int vgc_mac_x86_lanes(const struct __darwin_xmm_reg* x, int n, uintptr_t* regs, int c, int max) {
      for (int i = 0; i < n && c + 1 < max; i++) {
          uint64_t lo, hi;
          memcpy(&lo, &x[i].__xmm_reg[0], 8);
          memcpy(&hi, &x[i].__xmm_reg[8], 8);
          regs[c++] = (uintptr_t)lo;
          regs[c++] = (uintptr_t)hi;
      }
      return c;
  }
  static inline int vgc_mac_x86_vector_regs(thread_act_t t, uintptr_t* regs, int c, int max) {
      x86_avx_state64_t av;
      mach_msg_type_number_t na = x86_AVX_STATE64_COUNT;
      if (thread_get_state(t, x86_AVX_STATE64, (thread_state_t)&av, &na) == KERN_SUCCESS) {
          c = vgc_mac_x86_lanes(&av.__fpu_xmm0, 16, regs, c, max);
          return vgc_mac_x86_lanes(&av.__fpu_ymmh0, 16, regs, c, max);
      }
      x86_float_state64_t fs;
      mach_msg_type_number_t nf = x86_FLOAT_STATE64_COUNT;
      if (thread_get_state(t, x86_FLOAT_STATE64, (thread_state_t)&fs, &nf) == KERN_SUCCESS) {
          return vgc_mac_x86_lanes(&fs.__fpu_xmm0, 16, regs, c, max);
      }
      vgc_say(0xdead7, (uint64_t)t); // vector state unreadable: the general registers only (visible, not silent)
      return c;
  }
  #endif
  // Thread registration key. Signal-free: no handler install, no sigmask edit —
  // a shared-library collector must not touch the host process's signal state
  // (the old install over Go's SIGURG handler silently broke the HOST's
  // preemption even when no collection ever ran).
  static inline uint32_t vgc_thread_self_port(void) {
      return (uint32_t)pthread_mach_thread_np(pthread_self());
  }
  static inline int vgc_suspend_request(int idx, uint32_t t) {
      if (t == 0) return 0;
      vgc_susp* s = vgc_susp_at(idx);
      if (s == 0) { vgc_say(0xdead3, (uint64_t)t); return 0; } // no record (should not happen: ensured at registration)
      s->acked = 0; s->sp = 0; s->nregs = 0;
      if (thread_suspend((thread_act_t)t) != KERN_SUCCESS) {
          vgc_say(0xdea52, (uint64_t)t); // target genuinely gone (dead port)
          return 0;
      }
      __atomic_store_n(&s->port, t, __ATOMIC_RELEASE);
      return 1;
  }
  // Settle + capture. Returns 1 once the target is provably frozen with its
  // register file captured; 0 ONLY if the target is genuinely GONE (dead port)
  // or — the impossible-by-construction capture failure — after resuming it, so
  // a live thread is never left frozen NOR reported covered.
  // cx-private#2078: the settle runs only for a slot whose request returned 1,
  // i.e. after a thread_suspend that SUCCEEDED, and the resume loop resumes
  // only the slots whose settle returned 1. So every return 0 below must
  // thread_resume first — a suspend no return pairs is a thread frozen for the
  // process's life (pbm1: 121 threads held in time.sleep's nanosleep for hours,
  // the world running). thread_resume on a genuinely dead port fails harmlessly.
  static inline int vgc_suspend_settle(int idx, uint32_t t) {
      vgc_susp* s = vgc_susp_at(idx);
      if (s == 0) return 0; // the request found no record either: it suspended nothing
      if (__atomic_load_n(&s->port, __ATOMIC_ACQUIRE) != t || vgc_test_settle_take(1, t)) {
          vgc_say(0xdead8, (uint64_t)t); // record no longer names the target: resume, report uncovered
          thread_resume((thread_act_t)t);
          return 0;
      }
      // Kernel-authoritative settle: suspend_count is already > 0, so once the
      // target is observed off-CPU it cannot be dispatched again until resume.
      // Unbounded for a live thread (never scan a maybe-running mutator), loud
      // if abnormally long; a port that dies mid-settle is a gone thread.
      const uint64_t vgc_st0 = vgc_now_ns(); // https://github.com/cx-home/v/issues/125 V1 diagnostic
      for (uint64_t spins = 1;; spins++) {
          vgc_dsc_spin_note();
          struct thread_basic_info info;
          mach_msg_type_number_t cnt = THREAD_BASIC_INFO_COUNT;
          kern_return_t kr = thread_info((thread_act_t)t, THREAD_BASIC_INFO, (thread_info_t)&info, &cnt);
          if (vgc_test_settle_take(2, t)) kr = KERN_INVALID_ARGUMENT;
          if (kr != KERN_SUCCESS) {
              vgc_say(0xdead5, (uint64_t)t); // thread_info failed: resume (a no-op on a dead port), report uncovered
              __atomic_store_n(&s->port, 0, __ATOMIC_RELEASE);
              thread_resume((thread_act_t)t);
              return 0;
          }
          if (info.run_state != TH_STATE_RUNNING) break; // off-CPU => user context frozen
          if ((spins & 0xfffff) == 0) vgc_say(0x0ace, (uint64_t)t); // abnormal: still running (visible, not silent)
          sched_yield();
      }
      int c = 0;
      uintptr_t sp = 0;
      const uint64_t vgc_st1 = vgc_now_ns();
      vgc_dsc_time_note(17, vgc_st1 - vgc_st0);
    #if defined(__arm64__) || defined(__aarch64__)
      arm_thread_state64_t st;
      mach_msg_type_number_t n = ARM_THREAD_STATE64_COUNT;
      if (thread_get_state((thread_act_t)t, ARM_THREAD_STATE64, (thread_state_t)&st, &n) != KERN_SUCCESS) {
          vgc_say(0xdead6, (uint64_t)t); // capture failed: resume, report uncovered-and-gone
          __atomic_store_n(&s->port, 0, __ATOMIC_RELEASE);
          thread_resume((thread_act_t)t);
          return 0;
      }
      sp = (uintptr_t)arm_thread_state64_get_sp(st);
      for (int i = 0; i < 29 && c < VGC_MAC_MAXREG; i++) s->regs[c++] = (uintptr_t)st.__x[i];
      if (c < VGC_MAC_MAXREG) s->regs[c++] = (uintptr_t)arm_thread_state64_get_fp(st);
      if (c < VGC_MAC_MAXREG) s->regs[c++] = (uintptr_t)arm_thread_state64_get_lr(st);
      arm_neon_state64_t ns;
      mach_msg_type_number_t nn = ARM_NEON_STATE64_COUNT;
      if (thread_get_state((thread_act_t)t, ARM_NEON_STATE64, (thread_state_t)&ns, &nn) == KERN_SUCCESS) {
          const uint64_t* q = (const uint64_t*)&ns.__v[0]; // 32 × 128-bit = 64 × u64 lanes
          for (int i = 0; i < 64 && c < VGC_MAC_MAXREG; i++) s->regs[c++] = (uintptr_t)q[i];
      }
    #elif defined(__x86_64__)
      x86_thread_state64_t st;
      mach_msg_type_number_t n = x86_THREAD_STATE64_COUNT;
      if (thread_get_state((thread_act_t)t, x86_THREAD_STATE64, (thread_state_t)&st, &n) != KERN_SUCCESS) {
          vgc_say(0xdead6, (uint64_t)t);
          __atomic_store_n(&s->port, 0, __ATOMIC_RELEASE);
          thread_resume((thread_act_t)t);
          return 0;
      }
      sp = (uintptr_t)st.__rsp;
      uintptr_t r[15] = { st.__rax, st.__rbx, st.__rcx, st.__rdx, st.__rsi, st.__rdi,
                          st.__rbp, st.__r8, st.__r9, st.__r10, st.__r11, st.__r12,
                          st.__r13, st.__r14, st.__r15 };
      for (int i = 0; i < 15 && c < VGC_MAC_MAXREG; i++) s->regs[c++] = r[i];
      // The vector registers too (cx-home/cx-core-code#282): clang copies a 16-byte V string
      // ({ptr, len}) through one XMM register and libsystem's memmove uses YMM, so a thread
      // suspended between such a load and its store holds the only reference there. arm64
      // records its 64 NEON lanes above; here XMM0-15 (two lanes each) and, with AVX, the YMM
      // upper halves: 15 + 32 + 32 = 79 <= VGC_MAC_MAXREG.
      c = vgc_mac_x86_vector_regs((thread_act_t)t, s->regs, c, VGC_MAC_MAXREG);
    #else
      vgc_say(0xdead6, (uint64_t)t);
      __atomic_store_n(&s->port, 0, __ATOMIC_RELEASE);
      thread_resume((thread_act_t)t);
      return 0;
    #endif
      s->sp = sp;
      s->nregs = c;
      __atomic_store_n(&s->acked, 1, __ATOMIC_RELEASE);
      return 1;
  }
  static inline void vgc_resume_slot(int idx, uint32_t t) {
      vgc_susp* s = vgc_susp_at(idx);
      if (s == 0 || __atomic_load_n(&s->port, __ATOMIC_ACQUIRE) != t) return; // never suspended this cycle
      __atomic_store_n(&s->acked, 0, __ATOMIC_RELEASE);
      __atomic_store_n(&s->port, 0, __ATOMIC_RELEASE);
      thread_resume((thread_act_t)t);
  }

#else
  // ---- macOS SIGNAL-based STW (-DVGC_SIGNAL_SUSPEND; the #145 fix lineage) --
  // Retained for A/B against the default mach path above. Mirrors the Linux
  // signal-suspend: each target captures its OWN interrupted register file
  // from the signal ucontext at a clean instruction boundary, ACKs, and PARKS
  // inside the handler until released; the collector spins on the ACK before
  // trusting the captured SP/regs.
  // NOT viable in a shared library under a signal-owning host runtime (the
  // cx #743 class — see the default branch): whichever of host/vgc installed
  // its handler last, one side loses — the host consumes the suspend signal
  // (the ack never arrives, 0x0acd forever) or vgc consumes the host's (the
  // host's own preemption/STW wedges). Default signal: SIGXCPU (Boehm
  // precedent; SIGURG — the previous default — is owned by Go >=1.14 for
  // goroutine preemption). Override with -DVGC_SUSPEND_SIGNAL=N, or
  // -d vgc_suspend_signal=N (plumbed through as VGC_SUSPEND_SIGNAL_D).
  #if defined(VGC_SUSPEND_SIGNAL_D) && (VGC_SUSPEND_SIGNAL_D) > 0 && !defined(VGC_SUSPEND_SIGNAL)
    #define VGC_SUSPEND_SIGNAL (VGC_SUSPEND_SIGNAL_D)
  #endif
  #ifndef VGC_SUSPEND_SIGNAL
    #define VGC_SUSPEND_SIGNAL SIGXCPU
  #endif
  #define VGC_MAC_MAXREG VGC_SUSP_MAXREG
  // Async-signal-safe: pthread_self, pthread_mach_thread_np on SELF (no list
  // lock: libpthread's fast path for the calling thread), the TLS slot index,
  // volatile atomics, register copy, sched_yield. No malloc/locks/stdio.
  static void vgc_suspend_handler(int sig, siginfo_t* si, void* uctx) {
      (void)sig; (void)si;
      // the record armed with this thread's own port (a live thread's port is
      // unique), so no pthread_t compare is needed (cx-home/v#43)
      vgc_susp* s = vgc_susp_self(vgc_get_cache_idx(), (uint32_t)pthread_mach_thread_np(pthread_self()));
      if (s == 0) return; // spurious / not a target this cycle
      ucontext_t* uc = (ucontext_t*)uctx;
      int c = 0;
    #if defined(__arm64__) || defined(__aarch64__)
      for (int i = 0; i < 29 && c < VGC_MAC_MAXREG; i++) s->regs[c++] = (uintptr_t)uc->uc_mcontext->__ss.__x[i];
      if (c < VGC_MAC_MAXREG) s->regs[c++] = (uintptr_t)uc->uc_mcontext->__ss.__fp;
      if (c < VGC_MAC_MAXREG) s->regs[c++] = (uintptr_t)uc->uc_mcontext->__ss.__lr;
      s->sp = (uintptr_t)uc->uc_mcontext->__ss.__sp;
      for (int i = 0; i < 32 && c + 1 < VGC_MAC_MAXREG; i++) {
          __uint128_t v = uc->uc_mcontext->__ns.__v[i];
          s->regs[c++] = (uintptr_t)v;
          s->regs[c++] = (uintptr_t)(v >> 64);
      }
    #elif defined(__x86_64__)
      uintptr_t r[15] = { (uintptr_t)uc->uc_mcontext->__ss.__rax, (uintptr_t)uc->uc_mcontext->__ss.__rbx,
                          (uintptr_t)uc->uc_mcontext->__ss.__rcx, (uintptr_t)uc->uc_mcontext->__ss.__rdx,
                          (uintptr_t)uc->uc_mcontext->__ss.__rsi, (uintptr_t)uc->uc_mcontext->__ss.__rdi,
                          (uintptr_t)uc->uc_mcontext->__ss.__rbp, (uintptr_t)uc->uc_mcontext->__ss.__r8,
                          (uintptr_t)uc->uc_mcontext->__ss.__r9, (uintptr_t)uc->uc_mcontext->__ss.__r10,
                          (uintptr_t)uc->uc_mcontext->__ss.__r11, (uintptr_t)uc->uc_mcontext->__ss.__r12,
                          (uintptr_t)uc->uc_mcontext->__ss.__r13, (uintptr_t)uc->uc_mcontext->__ss.__r14,
                          (uintptr_t)uc->uc_mcontext->__ss.__r15 };
      for (int i = 0; i < 15 && c < VGC_MAC_MAXREG; i++) s->regs[c++] = r[i];
      s->sp = (uintptr_t)uc->uc_mcontext->__ss.__rsp;
      // the XMM registers from the signal frame's float state (cx-home/cx-core-code#282; the
      // mach path above records the YMM upper halves too)
      {
          const _STRUCT_X86_FLOAT_STATE64* fs = &uc->uc_mcontext->__fs;
          const struct __darwin_xmm_reg* x = &fs->__fpu_xmm0;
          for (int i = 0; i < 16 && c + 1 < VGC_MAC_MAXREG; i++) {
              uint64_t lo, hi;
              memcpy(&lo, &x[i].__xmm_reg[0], 8);
              memcpy(&hi, &x[i].__xmm_reg[8], 8);
              s->regs[c++] = (uintptr_t)lo;
              s->regs[c++] = (uintptr_t)hi;
          }
      }
    #endif
      s->nregs = c;
      __atomic_store_n(&s->acked, 1, __ATOMIC_RELEASE);
      // Park until released (see the Linux twin for the shape and its history).
  #ifdef VGC_PARK_SPIN
      while (__atomic_load_n(&s->release, __ATOMIC_ACQUIRE) == 0) { sched_yield(); }
  #else
      for (int i = 0; i < 256 && __atomic_load_n(&s->release, __ATOMIC_ACQUIRE) == 0; i++) { }
      while (__atomic_load_n(&s->release, __ATOMIC_ACQUIRE) == 0) {
          semaphore_wait(s->sem); // KERN_ABORTED / stale count -> re-check release
      }
  #endif
      __atomic_store_n(&s->acked, 0, __ATOMIC_RELEASE); // departure: the record may be re-armed
  }

  static pthread_once_t _vgc_sig_once = PTHREAD_ONCE_INIT;
  static void _vgc_sig_install(void) {
      struct sigaction sa;
      memset(&sa, 0, sizeof(sa));
      sa.sa_sigaction = vgc_suspend_handler;
      sa.sa_flags = SA_SIGINFO | SA_RESTART; // SA_RESTART so kevent/blocking syscalls resume after the park
      sigfillset(&sa.sa_mask);               // no nested signals while parking
      sigaction(VGC_SUSPEND_SIGNAL, &sa, 0);
  }
  // Called at every thread registration: install the handler once, unblock the
  // suspend signal in this thread, and return its mach port (the V-layer key).
  static inline uint32_t vgc_thread_self_port(void) {
      pthread_once(&_vgc_sig_once, _vgc_sig_install);
      sigset_t set; sigemptyset(&set); sigaddset(&set, VGC_SUSPEND_SIGNAL);
      pthread_sigmask(SIG_UNBLOCK, &set, 0);
      return (uint32_t)pthread_mach_thread_np(pthread_self());
  }
  // cx-home/v#28: two passes. Request = arm the slot's record and signal the
  // target (no ack waited); settle = wait for its ack. A record is re-armed only
  // once its previous handler instance has LEFT (acked back to 0) — a parker the
  // scheduler has not run since the last resume is still inside the handler
  // reading `release`; re-arming under it would park it on a reset flag and its
  // ack for THIS cycle would never come (cx-home/v#17 shape).
  // cx-home/v#43: delivery and the existence probe go to the kernel by mach
  // port (__pthread_kill, the syscall pthread_kill wraps), never through
  // libpthread's pthread_from_mach_thread_np / pthread_kill: those take the
  // process-wide _pthread_list_lock, which a thread this collector parked may
  // hold (inside pthread_join, or _pthread_terminate unlinking an exiting
  // thread) — the forcer then waits on that lock for ever with the holder
  // parked by the previous cycle's signal (vgc_exit_churn_stw_test's
  // tls-by-key child, 4 h at ~3 cores). The syscall returns ESRCH for a dead
  // port like pthread_kill does.
  extern int __pthread_kill(mach_port_t, int);
  static inline int vgc_port_kill(uint32_t t, int sig) {
      int r = __pthread_kill((mach_port_t)t, sig);
      return r == -1 ? errno : r;
  }
  static inline int vgc_suspend_request(int idx, uint32_t t) {
      if (t == 0) return 0;
      vgc_susp* s = vgc_susp_at(idx);
      if (s == 0) { vgc_say(0xdead3, (uint64_t)t); return 0; }
      for (uint64_t spins = 1; __atomic_load_n(&s->acked, __ATOMIC_ACQUIRE) != 0; spins++) {
          if ((spins & 0xfffff) == 0) vgc_say(0x0acf, (uint64_t)t); // abnormal: last cycle's parker has not left yet
          sched_yield();
      }
      if (s->sem_init == 0) { // one-time park semaphore for this slot (collector context, pre-signal)
          semaphore_t sem_new;
          if (semaphore_create(mach_task_self(), &sem_new, SYNC_POLICY_FIFO, 0) == KERN_SUCCESS) {
              s->sem = sem_new;
              s->sem_init = 1;
          } else {
              vgc_say(0xdead4, (uint64_t)t);
              return 0; // cannot park this target safely without a semaphore: skip (backstop path)
          }
      }
      s->acked = 0; s->release = 0; s->sp = 0; s->nregs = 0;
      __atomic_store_n(&s->port, t, __ATOMIC_RELEASE); // arm before signaling
      int kr = vgc_port_kill(t, VGC_SUSPEND_SIGNAL);
      if (kr == ESRCH) {
          vgc_say(0xdea52, (uint64_t)t); // target genuinely gone (ESRCH)
          __atomic_store_n(&s->port, 0, __ATOMIC_RELEASE);
          return 0;
      }
      for (uint64_t kspin = 1; kr != 0; kspin++) {
          // transient failure for a live thread: re-verify existence, retry.
          if (vgc_port_kill(t, 0) == ESRCH) {
              vgc_say(0xdea52, (uint64_t)t);
              __atomic_store_n(&s->port, 0, __ATOMIC_RELEASE);
              return 0;
          }
          if ((kspin & 0xfffff) == 0) vgc_say(0xdead2, (uint64_t)t); // abnormal retry (visible)
          sched_yield();
          kr = vgc_port_kill(t, VGC_SUSPEND_SIGNAL);
      }
      return 1;
  }
  // Wait for the ack. A live registered thread is waited for indefinitely
  // (re-signaling periodically in case the first signal hit a masked/spurious
  // window), loud if abnormally long (0x0acd); only a gone thread is skipped.
  static inline int vgc_suspend_settle(int idx, uint32_t t) {
      vgc_susp* s = vgc_susp_at(idx);
      if (s == 0 || __atomic_load_n(&s->port, __ATOMIC_ACQUIRE) != t) return 0;
      for (int i = 0; i < 200000; i++) {
          if (__atomic_load_n(&s->acked, __ATOMIC_ACQUIRE) != 0) return 1; // settled
          sched_yield();
      }
  #ifdef VGC_ACK_BOUNDED
      vgc_say(0x0acc, (uint64_t)t); // ACK-TIMEOUT: unstopped mutator during mark (A/B only)
      __atomic_store_n(&s->port, 0, __ATOMIC_RELEASE);
      return 0;
  #else
      for (uint64_t spins = 1;; spins++) {
          if (__atomic_load_n(&s->acked, __ATOMIC_ACQUIRE) != 0) return 1;
          if (vgc_port_kill(t, 0) == ESRCH) { // target genuinely exited: no ack will ever come
              vgc_say(0xdead5, (uint64_t)t);
              __atomic_store_n(&s->port, 0, __ATOMIC_RELEASE);
              return 0;
          }
          if ((spins & 0xffff) == 0) {
              (void)vgc_port_kill(t, VGC_SUSPEND_SIGNAL); // re-signal a lost/consumed delivery
          }
          if ((spins & 0xfffff) == 0) {
              vgc_say(0x0acd, (uint64_t)t); // abnormal: still waiting for ack (visible, not silent)
          }
          sched_yield();
      }
  #endif
  }
  // Release the parker. No departure wait here (the next request for this slot
  // waits for it), so the resume pass is one signal per thread.
  static inline void vgc_resume_slot(int idx, uint32_t t) {
      vgc_susp* s = vgc_susp_at(idx);
      if (s == 0 || __atomic_load_n(&s->port, __ATOMIC_ACQUIRE) != t) return;
      __atomic_store_n(&s->port, 0, __ATOMIC_RELEASE);
      __atomic_store_n(&s->release, 1, __ATOMIC_RELEASE);
  #ifndef VGC_PARK_SPIN
      semaphore_signal(s->sem); // wake the blocked parker (counting: no lost wake)
  #endif
  }

#endif // VGC_SIGNAL_SUSPEND
#elif defined(__linux__) || defined(__FreeBSD__)
  #if defined(__TINYC__) && (defined(__x86_64__) || defined(__i386__)) && !defined(__ATOMIC_ACQUIRE)
    // tcc has no __atomic builtins ("'__ATOMIC_ACQUIRE' undeclared", tcc-linux,
    // cx-private#1889). This branch needs only acquire loads and release stores:
    // on x86 (TSO) those are plain accesses, and tcc does not reorder volatile
    // accesses, so a volatile access of the operand's own type is the builtin.
    #define __ATOMIC_ACQUIRE 2
    #define __ATOMIC_RELEASE 3
    #define __atomic_load_n(p, order) (*(volatile __typeof__(*(p))*)(p))
    #define __atomic_store_n(p, v, order) ((void)(*(volatile __typeof__(*(p))*)(p) = (v)))
  #endif
  // ----------------------------------------------------------------------------
  // Linux OS-level stop-the-world via signal-based suspension.
  //
  // Unlike mach, Linux cannot read another thread's registers from outside it.
  // The model (the same one Boehm/Go-on-Linux use): the collector sends a private
  // real-time signal to each target thread; the target's handler captures its OWN
  // interrupted register file + SP from the signal `ucontext` into a per-thread
  // slot, publishes an ACK, then parks (spins) inside the handler until released.
  //
  // THE ACK IS THE STOP-SETTLE (the Linux analog of the mach thread_suspend async
  // fix): tgkill() returns BEFORE the handler runs, so the collector must spin on
  // `acked` before it trusts the captured SP/regs. Once acked==1 the target is
  // provably stopped at a known point (inside its handler) and its captured frame
  // is frozen for the whole scan window — every non-self mutator is parked at once
  // while the collector scans + marks + sweeps, then resume releases them all.
  //
  // The `mach_port u32` cache field carries the kernel TID (gettid) on Linux; it
  // is the signal target (via tgkill) and the per-thread slot key.
  //
  // FreeBSD takes the same path (cx-home/v#17): the thread id is thr_self's
  // lwpid, the signal goes through thr_kill (which reaches only this process's
  // threads, as tgkill(getpid(), ...) does), and the park blocks on _umtx_op's
  // private wait/wake (FreeBSD's futex). It took the #else below before: every
  // thread's port was 0, so the STW neither waited for nor suspended any peer —
  // the cooperative collector marked and swept while the other mutators ran,
  // and the concurrent collector's STW windows stopped nobody (mt_sound under
  // -d vgc_concurrent read bad=7..818 records on FreeBSD CI).
  // ----------------------------------------------------------------------------
  #include <signal.h>
  #include <pthread.h>
  #include <ucontext.h>
  #include <unistd.h>
  #include <errno.h> // ESRCH: genuinely-gone vs transient tgkill failure
  #if defined(__FreeBSD__)
    #include <sys/types.h>
    #include <sys/thr.h>
    #include <sys/umtx.h>
    // Each answers -1 with errno set on failure (ESRCH: no such thread here),
    // as syscall(SYS_tgkill) does. All are plain syscalls: async-signal-safe.
    static inline uint32_t vgc_lin_gettid(void) {
        long id = 0;
        (void)thr_self(&id);
        return (uint32_t)id;
    }
    static inline int vgc_lin_tkill(uint32_t t, int sig) { return thr_kill((long)t, sig); }
    static inline void vgc_lin_park_wait(volatile uint32_t* w) {
        (void)_umtx_op((void*)w, UMTX_OP_WAIT_UINT_PRIVATE, 0, (void*)0, (void*)0);
    }
    static inline void vgc_lin_park_wake(volatile uint32_t* w) {
        (void)_umtx_op((void*)w, UMTX_OP_WAKE_PRIVATE, 1, (void*)0, (void*)0);
    }
  #else
    #include <sys/syscall.h>
    static inline uint32_t vgc_lin_gettid(void) {
        return (uint32_t)syscall(SYS_gettid); // async-signal-safe
    }
    static inline int vgc_lin_tkill(uint32_t t, int sig) {
        return (int)syscall(SYS_tgkill, getpid(), (int)t, sig);
    }
    static inline void vgc_lin_park_wait(volatile uint32_t* w) {
        syscall(SYS_futex, (uint32_t*)w, 0 /*FUTEX_WAIT*/, 0, (void*)0, (void*)0, 0);
    }
    static inline void vgc_lin_park_wake(volatile uint32_t* w) {
        syscall(SYS_futex, (uint32_t*)w, 1 /*FUTEX_WAKE*/, 1, (void*)0, (void*)0, 0);
    }
  #endif

  // Private suspend signal. SIGRTMIN+6 mirrors Boehm's default GC_SIG_SUSPEND so
  // it does not clobber an application's SIGUSR1/SIGUSR2 handlers. (SIGRTMIN is a
  // runtime value on glibc/musl, so it is only ever used at runtime, never in a
  // constant context.) Override with -DVGC_SUSPEND_SIGNAL=N or
  // -d vgc_suspend_signal=N (plumbed through as VGC_SUSPEND_SIGNAL_D).
  // KNOWN LIMIT (cx #743 class): under a host runtime that owns the process's
  // signal handlers (Go >=1.26 installs over every notify-class signal and
  // never forwards SI_USER signals to pre-existing C handlers), NO signal
  // number makes this path work in a shared library — linux has no mach-style
  // signal-free suspension, so the exposure is structural there.
  #if defined(VGC_SUSPEND_SIGNAL_D) && (VGC_SUSPEND_SIGNAL_D) > 0 && !defined(VGC_SUSPEND_SIGNAL)
    #define VGC_SUSPEND_SIGNAL (VGC_SUSPEND_SIGNAL_D)
  #endif
  #ifndef VGC_SUSPEND_SIGNAL
    #define VGC_SUSPEND_SIGNAL (SIGRTMIN + 6)
  #endif

  // Async-signal-safe: the TLS slot index, syscall(gettid), volatile loads/stores,
  // register copy, and the futex park. No malloc / no locks / no stdio.
  static void vgc_suspend_handler(int sig, siginfo_t* si, void* uctx) {
      (void)sig; (void)si;
      uint32_t me = vgc_lin_gettid();
      vgc_susp* s = vgc_susp_self(vgc_get_cache_idx(), me);
      if (s == 0) return; // spurious / not a target of this cycle
      ucontext_t* uc = (ucontext_t*)uctx;
      int c = 0;
    #if defined(__FreeBSD__) && defined(__aarch64__)
      for (int i = 0; i < 30 && c < 32; i++) s->regs[c++] = (uintptr_t)uc->uc_mcontext.mc_gpregs.gp_x[i];
      if (c < 32) s->regs[c++] = (uintptr_t)uc->uc_mcontext.mc_gpregs.gp_lr;
      s->sp = (uintptr_t)uc->uc_mcontext.mc_gpregs.gp_sp;
    #elif defined(__FreeBSD__) && defined(__x86_64__)
      {
          const mcontext_t* m = &uc->uc_mcontext;
          uintptr_t r[15] = { (uintptr_t)m->mc_rax, (uintptr_t)m->mc_rbx, (uintptr_t)m->mc_rcx,
                              (uintptr_t)m->mc_rdx, (uintptr_t)m->mc_rsi, (uintptr_t)m->mc_rdi,
                              (uintptr_t)m->mc_rbp, (uintptr_t)m->mc_r8, (uintptr_t)m->mc_r9,
                              (uintptr_t)m->mc_r10, (uintptr_t)m->mc_r11, (uintptr_t)m->mc_r12,
                              (uintptr_t)m->mc_r13, (uintptr_t)m->mc_r14, (uintptr_t)m->mc_r15 };
          for (int i = 0; i < 15 && c < 32; i++) s->regs[c++] = r[i];
          s->sp = (uintptr_t)m->mc_rsp;
      }
    #elif defined(__aarch64__)
      for (int i = 0; i < 31 && c < 32; i++) s->regs[c++] = (uintptr_t)uc->uc_mcontext.regs[i];
      s->sp = (uintptr_t)uc->uc_mcontext.sp;
      // cx-home/v#105 R1: the NEON lanes, as the darwin stop reads them. A closure
      // thunk hands its context to the body in d17 (ldr d17, ctx; ldr x16, fn;
      // br x16): between the thunk's first instruction and the body's copy to
      // its frame the context is in that lane alone, and a collector-owned
      // context is no pinned root. The kernel's signal frame keeps the lanes in
      // the fpsimd record of __reserved (head: magic, size; then fpsr, fpcr,
      // vregs[32] at byte 16).
      {
          const unsigned char* r = (const unsigned char*)uc->uc_mcontext.__reserved;
          size_t off = 0;
          while (off + 16 <= sizeof(uc->uc_mcontext.__reserved)) {
              const uint32_t* h = (const uint32_t*)(r + off);
              uint32_t magic = h[0], size = h[1];
              if (magic == 0 || size < 16) break;
              if (magic == 0x46508001u) { // FPSIMD_MAGIC
                  if (off + 16 + 512 <= sizeof(uc->uc_mcontext.__reserved)) {
                      const uint64_t* v = (const uint64_t*)(r + off + 16);
                      for (int i = 0; i < 64 && c < VGC_SUSP_MAXREG; i++) s->regs[c++] = (uintptr_t)v[i];
                  }
                  break;
              }
              off += size;
          }
      }
    #elif defined(__x86_64__)
      for (int i = 0; i < NGREG && c < 32; i++) s->regs[c++] = (uintptr_t)uc->uc_mcontext.gregs[i];
      s->sp = (uintptr_t)uc->uc_mcontext.gregs[REG_RSP];
      // cx-home/v#105 R1: the XMM lanes, as the darwin stop reads them. A closure
      // thunk hands its context to the body in xmm15 (movq xmm15, ctx; jmp fn):
      // until the body copies it to its frame the context is in that lane alone
      // (the general registers above include rip, which names the slot before
      // the thunk's first instruction ran).
      {
          __typeof__(uc->uc_mcontext.fpregs) fp = uc->uc_mcontext.fpregs;
          if (fp != 0) {
              for (int i = 0; i < 16 && c + 1 < VGC_SUSP_MAXREG; i++) {
                  const uint32_t* e = (const uint32_t*)&fp->_xmm[i];
                  s->regs[c++] = ((uintptr_t)e[1] << 32) | (uintptr_t)e[0];
                  s->regs[c++] = ((uintptr_t)e[3] << 32) | (uintptr_t)e[2];
              }
          }
      }
    #else
      s->sp = (uintptr_t)__builtin_frame_address(0); // best-effort fallback
    #endif
      s->nregs = c;
      __atomic_store_n(&s->acked, 1, __ATOMIC_RELEASE); // settle/ack: SP+regs now trustworthy
      // Park until released. BLOCK on a futex instead of yield-spinning: a
      // yield-spun parker stays runnable for the whole STW, burning a core per
      // parked thread and competing with the collector for CPU (#57/#68 — see
      // the darwin twin). Short plain-load spin for sub-microsecond STWs, then
      // FUTEX_WAIT on `release` (raw syscall: async-signal-safe). The kernel
      // re-checks release==0 under the futex lock, so a resume racing the wait
      // cannot be lost. -DVGC_PARK_SPIN restores the legacy yield-spin for A/B.
  #ifdef VGC_PARK_SPIN
      while (__atomic_load_n(&s->release, __ATOMIC_ACQUIRE) == 0) { sched_yield(); }
  #else
      for (int i = 0; i < 256 && __atomic_load_n(&s->release, __ATOMIC_ACQUIRE) == 0; i++) { }
      while (__atomic_load_n(&s->release, __ATOMIC_ACQUIRE) == 0) {
          vgc_lin_park_wait(&s->release);
      }
  #endif
      __atomic_store_n(&s->acked, 0, __ATOMIC_RELEASE); // departure: the record may be re-armed
  }

  static pthread_once_t _vgc_sig_once = PTHREAD_ONCE_INIT;
  static void _vgc_sig_install(void) {
      struct sigaction sa;
      memset(&sa, 0, sizeof(sa));
      sa.sa_sigaction = vgc_suspend_handler;
      sa.sa_flags = SA_SIGINFO | SA_RESTART; // SA_RESTART so V's blocking syscalls resume after the park
      sigfillset(&sa.sa_mask); // no nested signals while parking
      sigaction(VGC_SUSPEND_SIGNAL, &sa, 0);
  }

  // Called at every thread registration. Installs the process-wide handler once,
  // ensures the suspend signal is UNBLOCKED in this thread (new threads inherit
  // the creator's mask), and returns this thread's tid as the "port".
  static inline uint32_t vgc_thread_self_port(void) {
      pthread_once(&_vgc_sig_once, _vgc_sig_install);
      sigset_t set;
      sigemptyset(&set);
      sigaddset(&set, VGC_SUSPEND_SIGNAL);
      pthread_sigmask(SIG_UNBLOCK, &set, 0);
      return vgc_lin_gettid();
  }

  // cx-home/v#28: two passes (see the darwin signal twin). Request arms the
  // slot's record and sends the signal; settle waits for the ack. The former
  // one-call shape waited for each target's ack before signaling the next, so
  // on a contended 4-vCPU VM ~1,000 parked registered threads cost ~1,000
  // scheduling latencies per cycle (FreeBSD CI 38049279220: spawn_roots past
  // its 120 s watchdog, xthread_free 0x0acd ack waits). A record is re-armed
  // only once its previous handler instance has left (acked back to 0; the
  // cx-home/v#17 re-claim hazard), waited for here, loud past ~1M yields.
  static inline int vgc_suspend_request(int idx, uint32_t t) {
      if (t == 0) return 0;
      vgc_susp* s = vgc_susp_at(idx);
      if (s == 0) return 0; // no record (should not happen: ensured at registration)
      for (uint64_t spins = 1; __atomic_load_n(&s->acked, __ATOMIC_ACQUIRE) != 0; spins++) {
          if ((spins & 0xfffff) == 0) vgc_say(0x0acf, (uint64_t)t); // abnormal: last cycle's parker has not left yet
          sched_yield();
      }
      s->acked = 0; s->release = 0; s->sp = 0; s->nregs = 0;
      __atomic_store_n(&s->port, t, __ATOMIC_RELEASE); // arm before signaling
      // Only ESRCH = genuinely gone; retry any transient failure for a live thread
      // (see the darwin twin — dropping a live peer = the #58 sweep-while-live UAF).
      int kr = vgc_lin_tkill(t, VGC_SUSPEND_SIGNAL);
      if (kr != 0 && errno == ESRCH) {
          vgc_say(0xdea52, (uint64_t)t);
          __atomic_store_n(&s->port, 0, __ATOMIC_RELEASE);
          return 0;
      }
      for (uint64_t kspin = 1; kr != 0; kspin++) {
          if (vgc_lin_tkill(t, 0) != 0 && errno == ESRCH) {
              vgc_say(0xdea52, (uint64_t)t);
              __atomic_store_n(&s->port, 0, __ATOMIC_RELEASE);
              return 0;
          }
          if ((kspin & 0xfffff) == 0) vgc_say(0xdead2, (uint64_t)t);
          sched_yield();
          kr = vgc_lin_tkill(t, VGC_SUSPEND_SIGNAL);
      }
      return 1;
  }
  // Wait for the ack. A live registered thread is waited for indefinitely
  // (re-signaling periodically), loud if abnormally long (0x0acd); only a gone
  // thread is skipped. -DVGC_ACK_BOUNDED restores the old bounded wait for A/B
  // (a soundness hole: it proceeded with a running mutator).
  static inline int vgc_suspend_settle(int idx, uint32_t t) {
      vgc_susp* s = vgc_susp_at(idx);
      if (s == 0 || __atomic_load_n(&s->port, __ATOMIC_ACQUIRE) != t) return 0;
      for (int i = 0; i < 200000; i++) {
          if (__atomic_load_n(&s->acked, __ATOMIC_ACQUIRE) != 0) return 1; // settled
          sched_yield();
      }
  #ifdef VGC_ACK_BOUNDED
      vgc_say(0x0acc, (uint64_t)t); // ACK-TIMEOUT: unstopped mutator during mark (A/B only)
      __atomic_store_n(&s->port, 0, __ATOMIC_RELEASE);
      return 0;
  #else
      for (uint64_t spins = 1;; spins++) {
          if (__atomic_load_n(&s->acked, __ATOMIC_ACQUIRE) != 0) return 1;
          if (vgc_lin_tkill(t, 0) != 0) { // target exited
              __atomic_store_n(&s->port, 0, __ATOMIC_RELEASE);
              return 0;
          }
          if ((spins & 0xffff) == 0) {
              (void)vgc_lin_tkill(t, VGC_SUSPEND_SIGNAL); // re-signal
          }
          if ((spins & 0xfffff) == 0) {
              vgc_say(0x0acd, (uint64_t)t); // abnormal: still waiting for ack
          }
          sched_yield();
      }
  #endif
  }
  // Release the parker: one futex wake per thread, no departure wait (the next
  // request for this slot waits for it).
  static inline void vgc_resume_slot(int idx, uint32_t t) {
      vgc_susp* s = vgc_susp_at(idx);
      if (s == 0 || __atomic_load_n(&s->port, __ATOMIC_ACQUIRE) != t) return;
      __atomic_store_n(&s->port, 0, __ATOMIC_RELEASE);
      __atomic_store_n(&s->release, 1, __ATOMIC_RELEASE);
  #ifndef VGC_PARK_SPIN
      vgc_lin_park_wake(&s->release);
  #endif
  }

#elif defined(_WIN32)
  // ---- Windows OS-level STW (cx-home/v#20): SuspendThread + GetThreadContext,
  // the Boehm win32_threads shape — signal-free like the darwin mach path.
  // The "port" is the thread id (GetCurrentThreadId); the collector opens a
  // handle per suspend. SuspendThread is asynchronous: it can return while the
  // target still runs, and GetThreadContext on a suspended thread returns only
  // once the target is actually stopped, so the context it answers is the
  // frozen register file (the kernel-authoritative settle). A thread whose id
  // no longer opens, that has exited, or that refuses suspension is GONE
  // (answer 0): its slot leaves through the FLS exit callback above. Before
  // this branch Windows took the stub below: port 0 for every thread, so the
  // STW waited for and suspended no peer (the FreeBSD row of cx-home/v#17).
  #define VGC_WIN_MAXREG VGC_SUSP_MAXREG
  static inline uint32_t vgc_thread_self_port(void) { return (uint32_t)GetCurrentThreadId(); }
  // cx-home/v#28: two passes. Request opens + SuspendThreads the target (the
  // call is asynchronous: it may return while the target still runs); settle
  // GetThreadContexts it, which returns only once the target is stopped — the
  // kernel-authoritative settle — and captures the frozen register file.
  static inline int vgc_suspend_request(int idx, uint32_t t) {
      if (t == 0) return 0;
      vgc_susp* s = vgc_susp_at(idx);
      if (s == 0) { vgc_say(0xdead3, (uint64_t)t); return 0; }
      HANDLE h = OpenThread(THREAD_SUSPEND_RESUME | THREAD_GET_CONTEXT | THREAD_QUERY_INFORMATION, FALSE, (DWORD)t);
      if (h == NULL) { vgc_say(0xdea52, (uint64_t)t); return 0; } // target gone
      DWORD code = 0;
      if (GetExitCodeThread(h, &code) && code != STILL_ACTIVE) {
          CloseHandle(h);
          vgc_say(0xdea52, (uint64_t)t);
          return 0;
      }
      if (SuspendThread(h) == (DWORD)-1) {
          CloseHandle(h);
          vgc_say(0xdea52, (uint64_t)t);
          return 0;
      }
      s->acked = 0; s->sp = 0; s->nregs = 0; s->h = h;
      vgc_atomic_store_u32(&s->port, t);
      return 1;
  }
  static inline int vgc_suspend_settle(int idx, uint32_t t) {
      vgc_susp* s = vgc_susp_at(idx);
      if (s == 0 || vgc_atomic_load_u32(&s->port) != t) return 0;
      HANDLE h = s->h;
      CONTEXT ctx;
      memset(&ctx, 0, sizeof(ctx));
    #if defined(_M_X64) || defined(__x86_64__) || defined(_M_ARM64) || defined(__aarch64__)
      ctx.ContextFlags = CONTEXT_INTEGER | CONTEXT_CONTROL | CONTEXT_FLOATING_POINT;
    #else
      ctx.ContextFlags = CONTEXT_INTEGER | CONTEXT_CONTROL;
    #endif
      if (!GetThreadContext(h, &ctx)) { // also the settle: returns once the target is stopped
          vgc_say(0xdead6, (uint64_t)t); // capture failed: resume, report uncovered-and-gone
          s->h = NULL;
          vgc_atomic_store_u32(&s->port, 0);
          ResumeThread(h);
          CloseHandle(h);
          return 0;
      }
      int c = 0;
      uintptr_t sp = 0;
    #if defined(_M_X64) || defined(__x86_64__)
      sp = (uintptr_t)ctx.Rsp;
      uintptr_t r[15] = { (uintptr_t)ctx.Rax, (uintptr_t)ctx.Rbx, (uintptr_t)ctx.Rcx,
                          (uintptr_t)ctx.Rdx, (uintptr_t)ctx.Rsi, (uintptr_t)ctx.Rdi,
                          (uintptr_t)ctx.Rbp, (uintptr_t)ctx.R8, (uintptr_t)ctx.R9,
                          (uintptr_t)ctx.R10, (uintptr_t)ctx.R11, (uintptr_t)ctx.R12,
                          (uintptr_t)ctx.R13, (uintptr_t)ctx.R14, (uintptr_t)ctx.R15 };
      for (int i = 0; i < 15 && c < VGC_WIN_MAXREG; i++) s->regs[c++] = r[i];
      #if !defined(__TINYC__)
      // gcc/clang/msvc may keep a pointer only in an XMM register; tcc emits no SSE for pointers
      for (int i = 0; i < 16 && c + 1 < VGC_WIN_MAXREG; i++) {
          s->regs[c++] = (uintptr_t)ctx.FltSave.XmmRegisters[i].Low;
          s->regs[c++] = (uintptr_t)ctx.FltSave.XmmRegisters[i].High;
      }
      #endif
    #elif defined(_M_ARM64) || defined(__aarch64__)
      sp = (uintptr_t)ctx.Sp;
      for (int i = 0; i < 29 && c < VGC_WIN_MAXREG; i++) s->regs[c++] = (uintptr_t)ctx.X[i];
      if (c < VGC_WIN_MAXREG) s->regs[c++] = (uintptr_t)ctx.Fp;
      if (c < VGC_WIN_MAXREG) s->regs[c++] = (uintptr_t)ctx.Lr;
      for (int i = 0; i < 32 && c + 1 < VGC_WIN_MAXREG; i++) {
          s->regs[c++] = (uintptr_t)ctx.V[i].Low;
          s->regs[c++] = (uintptr_t)ctx.V[i].High;
      }
    #elif defined(_M_IX86) || defined(__i386__)
      sp = (uintptr_t)ctx.Esp;
      uintptr_t r[7] = { (uintptr_t)ctx.Eax, (uintptr_t)ctx.Ebx, (uintptr_t)ctx.Ecx,
                         (uintptr_t)ctx.Edx, (uintptr_t)ctx.Esi, (uintptr_t)ctx.Edi,
                         (uintptr_t)ctx.Ebp };
      for (int i = 0; i < 7 && c < VGC_WIN_MAXREG; i++) s->regs[c++] = r[i];
    #else
      vgc_say(0xdead6, (uint64_t)t);
      s->h = NULL;
      vgc_atomic_store_u32(&s->port, 0);
      ResumeThread(h);
      CloseHandle(h);
      return 0;
    #endif
      s->sp = sp;
      s->nregs = c;
      vgc_atomic_store_u32(&s->acked, 1);
      return 1;
  }
  static inline void vgc_resume_slot(int idx, uint32_t t) {
      vgc_susp* s = vgc_susp_at(idx);
      if (s == 0 || vgc_atomic_load_u32(&s->port) != t) return; // never suspended this cycle
      HANDLE h = s->h;
      s->h = NULL;
      vgc_atomic_store_u32(&s->acked, 0);
      vgc_atomic_store_u32(&s->port, 0);
      if (h != NULL) {
          ResumeThread(h);
          CloseHandle(h);
      }
  }
#else
  // Other platforms (the remaining BSDs): signal/mach STW not yet ported. Return 0 so the
  // collector detects "no OS-suspend available" and falls back safely.
  static inline uint32_t vgc_thread_self_port(void) { return 0; }
  static inline int vgc_suspend_request(int idx, uint32_t t) { (void)idx; (void)t; return 0; }
  static inline int vgc_suspend_settle(int idx, uint32_t t) { (void)idx; (void)t; return 0; }
  static inline void vgc_resume_slot(int idx, uint32_t t) { (void)idx; (void)t; }
#endif


// ============================================================
// Minimal stderr write helpers — always available. Used by the loud
// span-registry-overflow abort (vgc_say below); NOT diagnostic scaffolding.
// ============================================================
static void vgc__ws(const char* s) { size_t n = 0; while (s[n]) n++; (void)!write(2, s, n); }
static void vgc__wh(uint64_t v) {
    char b[18]; b[0] = '0'; b[1] = 'x';
    for (int i = 0; i < 16; i++) { int d = (int)((v >> ((15 - i) * 4)) & 0xf); b[2 + i] = d < 10 ? '0' + d : 'a' + d - 10; }
    (void)!write(2, b, 18);
}
static inline void vgc_say(uint64_t tag, uint64_t v) { // loud one-line stderr note
    vgc__ws("[vgc tag="); vgc__wh(tag); vgc__ws(" v="); vgc__wh(v); vgc__ws("]\n");
}

// ── #58 free-provenance ring support (-d vgc_freering diagnostic builds) ──
// Return-address capture for attributing an explicit vgc_free to its emitting
// code site. Macros (not inline fns) so the builtin argument stays a literal
// and the level-0 address is the CALLER of the V fn that invokes the macro.
// Levels >0 walk the frame-pointer chain — fine on macOS arm64 (fp kept) in
// non-optimized diagnostic builds; never compiled into default builds.
#if defined(_MSC_VER) && !defined(__clang__)
  #define vgc_ra0() _ReturnAddress() // msvc reads only the current frame's
  #define vgc_ra1() ((void*)0)
  #define vgc_ra2() ((void*)0)
#else
  #define vgc_ra0() __builtin_return_address(0)
  #define vgc_ra1() __builtin_return_address(1)
  #define vgc_ra2() __builtin_return_address(2)
#endif
// Text-segment anchor for offline symbolication (ASLR slide = runtime anchor
// minus `nm` static address of this symbol).
#define vgc_ra_anchor() ((void*)&vgc_say)

// VGC_GCTRACE=1 per-cycle pacing line (async-signal-safe: write(2) only, no
// stdio). Format: [gc N] marked=X goal=Y arenas=A spans=S threads=T (bytes in
// decimal MB for readability; exact bytes matter less than the trend);
// merged= is the KB the sweep's pool defrag absorbed into runs (cx-home/v#14).
static void vgc__wdec(uint64_t v) {
    char b[24]; int i = 24;
    if (v == 0) { b[--i] = '0'; }
    while (v > 0 && i > 0) { b[--i] = (char)('0' + (v % 10)); v /= 10; }
    (void)!write(2, b + i, 24 - i);
}
// cx-home/v#46 (-d vgc_rootdiag): one heavy root word on stderr. A data word is
// named by its symbol (dladdr, darwin); a word on the collecting thread's own
// stack by the function whose frame holds it: the frame-pointer chain is walked
// from here outward to the first frame whose fp lies above the word, and that
// frame's function is the one the previous frame returns into.
static void vgc_rd_report(uint64_t cycle, uint32_t cat, uintptr_t where, int64_t off,
                          uintptr_t word, uint64_t bytes, uint64_t objs, int own) {
    const char* kind = cat == 1 ? "data" : cat == 2 ? "caches" : cat == 3 ? "suspend" : cat >= 10 ? "stack" : "other";
    fprintf(stderr, "[rootdiag gc %llu] root=%s", (unsigned long long)cycle, kind);
    if (cat >= 10) fprintf(stderr, " thread=%u off=%lld", cat - 10, (long long)off);
    fprintf(stderr, " where=%p word=%p reaches=%llu B objs=%llu", (void*)where, (void*)word,
            (unsigned long long)bytes, (unsigned long long)objs);
#if defined(__APPLE__)
    if (cat == 1) {
        Dl_info di; memset(&di, 0, sizeof di);
        if (dladdr((void*)where, &di) && di.dli_sname)
            fprintf(stderr, " sym=%s+%lld", di.dli_sname, (long long)((char*)where - (char*)di.dli_saddr));
    }
    if (cat >= 10 && own) {
        void** fp = (void**)__builtin_frame_address(0);
        void* prev_lr = 0;
        for (int i = 0; i < 4096 && fp; i++) {
            if ((uintptr_t)fp > where) {
                Dl_info di; memset(&di, 0, sizeof di);
                if (prev_lr && dladdr(prev_lr, &di) && di.dli_sname)
                    fprintf(stderr, " frame=%s fp_off=%lld", di.dli_sname, (long long)((intptr_t)fp - (intptr_t)where));
                else
                    fprintf(stderr, " frame=%p fp_off=%lld", prev_lr, (long long)((intptr_t)fp - (intptr_t)where));
                break;
            }
            prev_lr = fp[1];
            void** next = (void**)fp[0];
            if (next <= fp) break;
            fp = next;
        }
    }
#elif defined(__GNUC__) || defined(__clang__) || defined(__TINYC__)
    // cx-home/v#51 (diag): off darwin the frame that holds a stack word is named
    // by its return address (raw; the reader resolves it with the load base and
    // `nm`), walking the frame-pointer chain as above
    if (cat >= 10 && own) {
        void** fp = (void**)__builtin_frame_address(0);
        void* prev_lr = 0;
        for (int i = 0; i < 4096 && fp; i++) {
            if ((uintptr_t)fp > where) {
                fprintf(stderr, " frame=%p fp_off=%lld", prev_lr, (long long)((intptr_t)fp - (intptr_t)where));
                break;
            }
            prev_lr = fp[1];
            void** next = (void**)fp[0];
            if (next <= fp) break;
            fp = next;
        }
    }
#else
    (void)own;
#endif
    fprintf(stderr, "\n");
}

// cx-home/v#74 option (c) (-d vgc_unaligned_audit): the audit's lines. Each
// line goes to VGC_UA_LOG (appended, O_APPEND: every process a run starts writes
// to the one file the environment names) or to stderr without it. A line is
// `[ua-audit] pid=P exe=E gc=N kind=only|real thread=T off=O where=W word=V
// obj=B bytes=X frame=F` (real_round: a real word whose value has its low 24 bits
// 0 or 1 — two small integers read across a word boundary naming a long-lived
// object at an arena or 16 MB start, cx-home/v#74 piece 4; counted apart); at exit, when any cycle was audited, one summary line
// `[ua-audit] pid=P exe=E summary only=N real=M cycles=C overflow=O`.
#include <fcntl.h>
#if defined(__APPLE__)
#include <crt_externs.h>
#endif
static int vgc_ua_fd = -2;
static uint64_t vgc_ua_cnt[8]; // 0 only, 1 real, 2 audited cycles, 3 overflow, 4 real_round, 5 real_pair, 6 poisoned objects, 7 uses of a poisoned object (wit_write + wit_free lines: the exact verdict)
static const char* vgc_ua_exe(void) {
#if defined(__APPLE__)
    const char* n = getprogname();
    return n ? n : "?";
#else
    return "?";
#endif
}
static void vgc_ua_write(const char* b, int n) {
    if (vgc_ua_fd == -2) {
        const char* p = getenv("VGC_UA_LOG");
        vgc_ua_fd = (p && *p) ? open(p, O_WRONLY | O_APPEND | O_CREAT, 0644) : 2;
        if (vgc_ua_fd < 0) vgc_ua_fd = 2;
    }
    if (n > 0) (void)!write(vgc_ua_fd, b, (size_t)n);
}
// A line's fields, kept while the world is stopped (cx-home/v#74 piece 4,
// pbm1-ss74d's hang): naming a frame is dladdr, which takes dyld's loaders
// lock, and a thread the stop suspended inside dlopen holds that lock for the
// whole stop — the collector waited on it for 33 minutes. So a line written
// under the stop waits here, and vgc_ua_flush names and writes it once the
// world runs again. vgc_ua_dladdr_stopped counts dladdr calls made between
// vgc_ua_stop(1) and vgc_ua_stop(0): 0 is the invariant.
typedef struct { int kind; uint32_t thread; uint64_t cycle; int64_t off; uintptr_t where, word, obj; uint64_t bytes; uintptr_t lr; } vgc_ua_rec;
#define VGC_UA_PEND_CAP 16384
static vgc_ua_rec* vgc_ua_pend;
static int vgc_ua_npend;
static volatile int vgc_ua_pend_busy;
static int vgc_ua_stopped;
static uint64_t vgc_ua_dladdr_stopped;
static void vgc_ua_stop(int on) { vgc_ua_stopped = on; }
static uint64_t vgc_ua_dladdr_in_stop(void) { return vgc_ua_dladdr_stopped; }
static const char* vgc_ua_kind(int k) {
    switch (k) {
    case 0: return "only"; case 1: return "real"; case 2: return "real_round"; case 3: return "wit_old";
    case 4: return "wit_new"; case 5: return "wit_heap"; case 6: return "real_pair"; case 7: return "wit_write";
    case 8: return "wit_free"; case 9: return "poison"; case 10: return "words";
    }
    return "?";
}
static void vgc_ua_emit(const vgc_ua_rec* r, int name) {
    char b[512];
    const char* fn = 0;
#if defined(__APPLE__)
    if (name && r->lr) {
        if (vgc_ua_stopped) vgc_ua_dladdr_stopped++;
        Dl_info di; memset(&di, 0, sizeof di);
        if (dladdr((void*)r->lr, &di) && di.dli_sname) fn = di.dli_sname;
    }
#endif
    int n = snprintf(b, sizeof b, "[ua-audit] pid=%d exe=%s gc=%llu kind=%s thread=%u off=%lld where=%p word=%p obj=%p bytes=%llu",
                     (int)getpid(), vgc_ua_exe(), (unsigned long long)r->cycle, vgc_ua_kind(r->kind), r->thread,
                     (long long)r->off, (void*)r->where, (void*)r->word, (void*)r->obj, (unsigned long long)r->bytes);
    if (n > 0 && n < (int)sizeof b) {
        int m = fn ? snprintf(b + n, sizeof b - n, " frame=%s\n", fn) : snprintf(b + n, sizeof b - n, " frame=%p\n", (void*)r->lr);
        if (m > 0) n += m;
    }
    vgc_ua_write(b, n < (int)sizeof b ? n : (int)sizeof b - 1);
}
// writes the lines the last stop left, each frame named (the world runs)
static void vgc_ua_flush(void) {
    if (!vgc_ua_pend) return;
    while (__sync_lock_test_and_set(&vgc_ua_pend_busy, 1)) { }
    int n = vgc_ua_npend;
    for (int i = 0; i < n; i++) vgc_ua_emit(&vgc_ua_pend[i], 1);
    vgc_ua_npend = 0;
    __sync_lock_release(&vgc_ua_pend_busy);
}
static void vgc_ua_exit(void) {
    if (vgc_ua_cnt[2] == 0) return;
    vgc_ua_flush();
    char b[320];
    int n = snprintf(b, sizeof b, "[ua-audit] pid=%d exe=%s summary only=%llu real=%llu cycles=%llu overflow=%llu real_round=%llu real_pair=%llu poison=%llu\n",
                     (int)getpid(), vgc_ua_exe(), (unsigned long long)vgc_ua_cnt[0], (unsigned long long)vgc_ua_cnt[1],
                     (unsigned long long)vgc_ua_cnt[2], (unsigned long long)vgc_ua_cnt[3], (unsigned long long)vgc_ua_cnt[4], (unsigned long long)vgc_ua_cnt[5],
                     (unsigned long long)vgc_ua_cnt[6]);
    vgc_ua_write(b, n < (int)sizeof b ? n : (int)sizeof b - 1);
    // cx-home/v#129 (RULING NO-ASKS-1 23:37 ET 12-13, condition 3): under the
    // poison the exact verdict is the pass condition. A write to or a free of
    // a poisoned unaligned-only object (a wit_write / wit_free line) means the
    // program held it: the process exits 86, so a real hit fails the test or
    // suite that ran it. VGC_UA_STRICT=0 keeps the old exit code (a read that
    // only counts).
    if (vgc_ua_cnt[7] > 0) {
        const char* st = getenv("VGC_UA_STRICT");
        if (!(st && st[0] == '0')) {
            n = snprintf(b, sizeof b, "[ua-audit] pid=%d exe=%s verdict real: %llu use(s) of a poisoned unaligned-only object; exit 86\n",
                         (int)getpid(), vgc_ua_exe(), (unsigned long long)vgc_ua_cnt[7]);
            vgc_ua_write(b, n < (int)sizeof b ? n : (int)sizeof b - 1);
            if (vgc_ua_fd != 2) { ssize_t w = write(2, b, (size_t)(n < (int)sizeof b ? n : (int)sizeof b - 1)); (void)w; }
            _exit(86);
        }
    }
}
static void vgc_ua_add(int k, uint64_t n) {
    if (k == 2 && vgc_ua_cnt[2] == 0) atexit(vgc_ua_exit);
    vgc_ua_cnt[k] += n;
}
static uint64_t vgc_ua_get(int k) { return vgc_ua_cnt[k]; }
// the return address into the function whose frame holds `where` on the calling
// thread's own stack (the frame-pointer walk vgc_rd_report makes), 0 off it
static uintptr_t vgc_ua_frame_lr(uintptr_t where) {
#if defined(__GNUC__) || defined(__clang__)
    void** fp = (void**)__builtin_frame_address(0);
    void* prev_lr = 0;
    for (int i = 0; i < 4096 && fp; i++) {
        if ((uintptr_t)fp > where) return (uintptr_t)prev_lr;
        prev_lr = fp[1];
        void** next = (void**)fp[0];
        if (next <= fp) break;
        fp = next;
    }
#else
    (void)where;
#endif
    return 0;
}
// the return address into the function whose frame holds `where` on ANOTHER
// thread's stopped stack [lo, hi) (cx-home/v#74 piece 4): no walk from a live
// frame pointer is possible there, so the frame record just below `where` is
// searched for — an aligned slot s whose word is a saved frame pointer above
// `where` (inside the stack, 16-aligned) and whose next word is a return
// address inside the program's own text (the main image's __TEXT, read from
// its header: no dyld call, the world is stopped). Within 64 KB; 0 when none
// is found.
static uintptr_t vgc_ua_frame_lr_any(uintptr_t where, uintptr_t lo, uintptr_t hi) {
#if defined(__APPLE__)
    static uintptr_t tlo, thi;
    if (!thi) {
        const struct mach_header_64* mh = (const struct mach_header_64*)_NSGetMachExecuteHeader();
        unsigned long tsz = 0;
        uint8_t* t = mh ? getsegmentdata(mh, "__TEXT", &tsz) : 0;
        if (t && tsz) { tlo = (uintptr_t)t; thi = tlo + tsz; } else { tlo = 1; thi = 1; }
    }
    uintptr_t s = (where & ~(uintptr_t)7);
    uintptr_t stop = where > lo + 65536 ? where - 65536 : lo;
    if (stop < lo) stop = lo;
    while (s >= stop + 8 && s >= 8) {
        s -= 8;
        if (s + 16 > hi) continue;
        uintptr_t fp = *(uintptr_t*)s;
        if (fp > where && fp < hi && (fp & 15) == 0 && fp - s < (1u << 20)) {
            uintptr_t lr = *(uintptr_t*)(s + 8);
            if (lr >= tlo && lr < thi) return lr;
        }
    }
#else
    (void)where; (void)lo; (void)hi;
#endif
    return 0;
}
static void vgc_ua_line(int real, uint64_t cycle, uint32_t thread, int64_t off, uintptr_t where,
                        uintptr_t word, uintptr_t obj, uint64_t bytes, uintptr_t lr) {
    vgc_ua_rec r = { real, thread, cycle, off, where, word, obj, bytes, lr };
    if (real == 7 || real == 8) vgc_ua_cnt[7]++;
    if (!vgc_ua_stopped) { // a mutator's line (a free of a poisoned object): the world runs
        vgc_ua_emit(&r, 1);
        return;
    }
    if (!vgc_ua_pend) {
        void* m = mmap(0, sizeof(vgc_ua_rec) * VGC_UA_PEND_CAP, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
        if (m != MAP_FAILED) vgc_ua_pend = (vgc_ua_rec*)m;
    }
    if (vgc_ua_pend && !__sync_lock_test_and_set(&vgc_ua_pend_busy, 1)) {
        int full = vgc_ua_npend >= VGC_UA_PEND_CAP;
        if (!full) vgc_ua_pend[vgc_ua_npend++] = r;
        __sync_lock_release(&vgc_ua_pend_busy);
        if (!full) return;
    }
    vgc_ua_emit(&r, 0); // no room, or the last flush is still writing: the raw address
}
// the audit's poison (VGC_UA_POISON=1): fills [p, p+n) with the pattern, or
// answers the offset of the first byte that is no longer the pattern (-1: whole)
static void vgc_ua_poison_fill(uintptr_t p, uint64_t n) { memset((void*)p, 0xF5, (size_t)n); }
static int64_t vgc_ua_poison_check(uintptr_t p, uint64_t n) {
    const uint8_t* b = (const uint8_t*)p;
    uint64_t i = 0;
    for (; i + 8 <= n; i += 8) {
        uint64_t w; memcpy(&w, b + i, 8);
        if (w != 0xF5F5F5F5F5F5F5F5ULL) break;
    }
    for (; i < n; i++) if (b[i] != 0xF5) return (int64_t)i;
    return -1;
}

static void vgc_gctrace_line(uint64_t cycle, uint64_t marked, uint64_t goal,
                             uint64_t narenas, uint64_t nspans, uint64_t lthreads,
                             uint64_t headroom_kb, uint64_t pause_us,
                             uint64_t pool_kb, uint64_t trimmed_kb, uint64_t merged_kb) {
    vgc__ws("[gc "); vgc__wdec(cycle);
    vgc__ws("] marked="); vgc__wdec(marked / (1024 * 1024));
    vgc__ws("MB goal="); vgc__wdec(goal / (1024 * 1024));
    vgc__ws("MB headroom="); vgc__wdec(headroom_kb);
    vgc__ws("KB pause="); vgc__wdec(pause_us);
    vgc__ws("us arenas="); vgc__wdec(narenas);
    vgc__ws(" spans="); vgc__wdec(nspans);
    vgc__ws(" pool="); vgc__wdec(pool_kb);
    vgc__ws("KB trimmed="); vgc__wdec(trimmed_kb);
    vgc__ws("KB merged="); vgc__wdec(merged_kb);
    vgc__ws("KB threads="); vgc__wdec(lthreads);
    vgc__ws("\n");
}
// VGC_GCTRACE=2 pace line (cx-home/v#62): the cycle's pacing answer and its inputs. Written
// while the world is stopped, so through vgc__ws / vgc__wdec (write(2), no lock): fprintf's
// formatter takes libc's locale lock, which a stopped mutator may hold (inet_ntop4's snprintf
// in an HTTP handler), and the stop then waits on it for good.
static void vgc_gctrace_pace(uint64_t cycle, uint64_t nt, uint64_t acct, uint64_t prev,
                             uint64_t live, uint64_t one) {
    vgc__ws("[gc "); vgc__wdec(cycle);
    vgc__ws("] pace nt="); vgc__wdec(nt);
    vgc__ws(" acct="); vgc__wdec(acct);
    vgc__ws(" prev="); vgc__wdec(prev);
    vgc__ws(" live="); vgc__wdec(live);
    vgc__ws(" one="); vgc__wdec(one);
    vgc__ws("\n");
}
// VGC_GCTRACE=2 unseen line (cx-examples#249): the bytes the threads had allocated and not yet
// flushed to heap_live when this collection's stop folded them (the allocation the trigger did
// not see), the largest one thread held, and the flush threshold the next interval runs with.
// Stop-safe like the pace line.
static void vgc_gctrace_unseen(uint64_t cycle, uint64_t kb, uint64_t max_kb, uint64_t flush_kb) {
    vgc__ws("[gc "); vgc__wdec(cycle);
    vgc__ws("] unseen KB="); vgc__wdec(kb);
    vgc__ws(" max="); vgc__wdec(max_kb);
    vgc__ws("KB flush="); vgc__wdec(flush_kb);
    vgc__ws("KB\n");
}
// VGC_GCTRACE=2 lfree line (cx-examples#249): the large objects freed explicitly since the last
// collection (count, KB of their spans) and how many of those spans the free pooled itself
// (vgc_large_free_pool; the rest wait for the sweep). Stop-safe like the pace line.
static void vgc_gctrace_lfree(uint64_t cycle, uint64_t n, uint64_t kb, uint64_t pooled) {
    vgc__ws("[gc "); vgc__wdec(cycle);
    vgc__ws("] lfree n="); vgc__wdec(n);
    vgc__ws(" KB="); vgc__wdec(kb);
    vgc__ws(" pooled="); vgc__wdec(pooled);
    vgc__ws("\n");
}
// VGC_GCTRACE=3 carve line (cx-home/v#58): a request the pool did not serve.
static void vgc_gctrace_carve(uint64_t cycle, uint64_t npages, uint64_t new_arena, uint64_t arena_idx,
                              uint64_t pool_kb, uint64_t trimmed_kb, uint64_t hot_max, uint64_t cold_max,
                              uint64_t over_max, uint64_t phot, uint64_t pcold, uint64_t ptail,
                              uint64_t fhot, uint64_t fcold, uint64_t ftail) {
    vgc__ws("[carve "); vgc__wdec(cycle);
    vgc__ws("] npages="); vgc__wdec(npages);
    vgc__ws(" new="); vgc__wdec(new_arena);
    vgc__ws(" arena="); vgc__wdec(arena_idx);
    vgc__ws(" pool="); vgc__wdec(pool_kb);
    vgc__ws("KB trimmed="); vgc__wdec(trimmed_kb);
    vgc__ws("KB hotmax="); vgc__wdec(hot_max);
    vgc__ws(" coldmax="); vgc__wdec(cold_max);
    vgc__ws(" overmax="); vgc__wdec(over_max);
    vgc__ws(" phot="); vgc__wdec(phot);
    vgc__ws(" pcold="); vgc__wdec(pcold);
    vgc__ws(" ptail="); vgc__wdec(ptail);
    vgc__ws(" fhot="); vgc__wdec(fhot);
    vgc__ws(" fcold="); vgc__wdec(fcold);
    vgc__ws(" ftail="); vgc__wdec(ftail);
    vgc__ws("\n");
}
static void vgc_gctrace_split(uint64_t cycle, uint64_t npages, uint64_t from_pages, uint64_t cap, uint64_t kind) {
    vgc__ws("[split "); vgc__wdec(cycle);
    vgc__ws("] npages="); vgc__wdec(npages);
    vgc__ws(" from="); vgc__wdec(from_pages);
    vgc__ws(" cap="); vgc__wdec(cap);
    vgc__ws(" kind="); vgc__wdec(kind);
    vgc__ws("\n");
}
// VGC_GCTRACE=1 grow-gate line (cx-private#1916): a collection the grow gate
// fired before the goal — `probe=1` when the set read as growing (the
// cx-home/v#7 last-carve probe) — with the heap at the trigger, so a trace
// tells gate cycles from goal cycles.
static void vgc_gctrace_gate(uint64_t cycle, uint64_t probe, uint64_t marked,
                             uint64_t live, uint64_t goal) {
    vgc__ws("[gate "); vgc__wdec(cycle);
    vgc__ws("] probe="); vgc__wdec(probe);
    vgc__ws(" marked="); vgc__wdec(marked / (1024 * 1024));
    vgc__ws("MB live="); vgc__wdec(live / (1024 * 1024));
    vgc__ws("MB goal="); vgc__wdec(goal / (1024 * 1024));
    vgc__ws("MB\n");
}
// VGC_GCTRACE=2 phase line (cx-home/v#15): microseconds per phase of the cycle
// just paced — stop the world, clear mark bits, suspended-thread roots, data
// segments, stacks, mark drain, count, sweep, trigger/trace tail — plus the
// data-segment KB the root scan walked and the in-use spans the walks visited.
// mshare= (cx-home/v#56 lever 13): the busiest marker's share of the objects the
// parallel mark scanned, percent (0 = one marker).
static void vgc_gctrace_phases(uint64_t cycle, uint64_t stw_us, uint64_t clear_us,
                               uint64_t susp_us, uint64_t data_us, uint64_t stacks_us,
                               uint64_t mark_us, uint64_t count_us, uint64_t sweep_us,
                               uint64_t tail_us, uint64_t seg_kb, uint64_t spans_in_use,
                               uint64_t markers, uint64_t walkers, uint64_t swalk_us,
                               uint64_t sapply_us, uint64_t mshare) {
    vgc__ws("[gc "); vgc__wdec(cycle);
    vgc__ws("] phases stw="); vgc__wdec(stw_us);
    vgc__ws(" clear="); vgc__wdec(clear_us);
    vgc__ws(" susp="); vgc__wdec(susp_us);
    vgc__ws(" data="); vgc__wdec(data_us);
    vgc__ws(" stacks="); vgc__wdec(stacks_us);
    vgc__ws(" mark="); vgc__wdec(mark_us);
    vgc__ws(" count="); vgc__wdec(count_us);
    vgc__ws(" sweep="); vgc__wdec(sweep_us);
    vgc__ws(" tail="); vgc__wdec(tail_us);
    vgc__ws("us seg="); vgc__wdec(seg_kb);
    vgc__ws("KB spans_in_use="); vgc__wdec(spans_in_use);
    vgc__ws(" markers="); vgc__wdec(markers);
    vgc__ws(" walkers="); vgc__wdec(walkers);
    vgc__ws(" swalk="); vgc__wdec(swalk_us);
    vgc__ws(" sapply="); vgc__wdec(sapply_us);
    vgc__ws(" mshare="); vgc__wdec(mshare);
    vgc__ws("\n");
}

// VGC_GCTRACE=2 concurrent-cycle line (cx-private#1910): the two stops, the
// middle the mutators ran beside, the termination re-scan and the verifier's
// running miss count (-d vgc_cm_verify; 0 otherwise).
static void vgc_gctrace_cm(uint64_t cycle, uint64_t stop1_us, uint64_t middle_us,
                           uint64_t stop2_us, uint64_t rescan_us, uint64_t rescan_spans,
                           uint64_t rescan_objs, uint64_t missed, uint64_t born_kb,
                           uint64_t cut, uint64_t stop1_spans, uint64_t stop1_objs) {
    vgc__ws("[gc "); vgc__wdec(cycle);
    vgc__ws("] cm stop1="); vgc__wdec(stop1_us);
    vgc__ws(" middle="); vgc__wdec(middle_us);
    vgc__ws(" stop2="); vgc__wdec(stop2_us);
    vgc__ws(" rescan="); vgc__wdec(rescan_us);
    vgc__ws("us rescan_spans="); vgc__wdec(rescan_spans);
    vgc__ws(" rescan_objs="); vgc__wdec(rescan_objs);
    vgc__ws(" missed="); vgc__wdec(missed);
    /* cx-private#1910 cut 1: the middle's births (netted out of the pacing
       input) and whether they cut the middle short */
    vgc__ws(" born="); vgc__wdec(born_kb);
    vgc__ws("KB cut="); vgc__wdec(cut);
    /* https://github.com/cx-home/v/issues/107 S1t: the NON-permanent spans and
       objects the first stop's re-scan scanned (the termination re-scan's
       counts above overwrite it) */
    vgc__ws(" stop1_spans="); vgc__wdec(stop1_spans);
    vgc__ws(" stop1_objs="); vgc__wdec(stop1_objs);
    vgc__ws("\n");
}

// VGC_GCTRACE=2 permanent-generation line (cx-home/v#15 lever 2): the
// generation's spans and bytes, the permanent spans this cycle re-scanned
// (dirtied since the last stop) with their objects and time, the verifier's
// running miss count (-d vgc_cm_verify; 0 otherwise) and whether this was the
// promotion cycle.
static void vgc_gctrace_perm(uint64_t cycle, uint64_t spans, uint64_t kb, uint64_t dirty_spans,
                             uint64_t dirty_objs, uint64_t young_objs, uint64_t rescan_us,
                             uint64_t missed, uint64_t promoted) {
    vgc__ws("[gc "); vgc__wdec(cycle);
    vgc__ws("] perm spans="); vgc__wdec(spans);
    vgc__ws(" KB="); vgc__wdec(kb);
    vgc__ws(" dirty_spans="); vgc__wdec(dirty_spans);
    vgc__ws(" dirty_objs="); vgc__wdec(dirty_objs);
    vgc__ws(" young_objs="); vgc__wdec(young_objs);
    vgc__ws(" rescan="); vgc__wdec(rescan_us);
    vgc__ws("us missed="); vgc__wdec(missed);
    vgc__ws(" promoted="); vgc__wdec(promoted);
    vgc__ws("\n");
}

// VGC_GCTRACE=2 young-regime line (cx-home/v#56 step 1): the cards the full
// cycle found set at its end (every pointer store into the heap since the
// last stop, by page), read and cleared there.
static void vgc_gctrace_young(uint64_t cycle, uint64_t cards) {
    vgc__ws("[gc "); vgc__wdec(cycle);
    vgc__ws("] young cards="); vgc__wdec(cards);
    vgc__ws("\n");
}

// VGC_GCTRACE=2 minor-cycle line (cx-home/v#56 step 2): the minor cycles since
// the last full one (this one included), the spans a card was set in and the
// old objects scanned through them, and -d vgc_cm_verify's missed count in all
// (0 under other builds).
static void vgc_gctrace_minor(uint64_t cycle, uint64_t n, uint64_t spans, uint64_t objs, uint64_t missed) {
    vgc__ws("[gc "); vgc__wdec(cycle);
    vgc__ws("] minor n="); vgc__wdec(n);
    vgc__ws(" card_spans="); vgc__wdec(spans);
    vgc__ws(" old_objs="); vgc__wdec(objs);
    vgc__ws(" missed="); vgc__wdec(missed);
    vgc__ws("\n");
}

// Mark-closure verifier report (DEBUG, -d vgc_verify only): a MARKED (live)
// object holds a pointer to an ALLOCATED-but-UNMARKED object that sweep is about
// to reclaim — i.e. the mark did not reach closure. `kind`: 0 = referrer is a
// SCAN span (a definite mark-fixpoint / work-queue-drop bug), 1 = referrer is a
// NOSCAN span (candidate noscan misclassification; possible conservative false
// positive since noscan bytes are not real pointers — confirm by size). Sizes
// name the CX type. Async-signal-safe / non-allocating (no GC re-entry).
static inline void vgc_verify_report(uint64_t kind, uint64_t referrer_addr, uint64_t referrer_size,
                                     uint64_t off, uint64_t referent_addr, uint64_t referent_size) {
    vgc__ws("[vgc-verify ");
    vgc__ws(kind ? "NOSCAN" : "SCAN  ");
    vgc__ws(" referrer="); vgc__wh(referrer_addr);
    vgc__ws(" rsz="); vgc__wh(referrer_size);
    vgc__ws(" off="); vgc__wh(off);
    vgc__ws(" -> referent="); vgc__wh(referent_addr);
    vgc__ws(" tsz="); vgc__wh(referent_size);
    // Dump the referrer's words (the world is stopped — safe to read) so the
    // struct layout can be matched to a V/CX type by eye. Capped at 8 words.
    vgc__ws(" words=[");
    uint64_t nw = referrer_size / 8; if (nw > 8) nw = 8;
    for (uint64_t i = 0; i < nw; i++) {
        if (i) vgc__ws(",");
        vgc__wh(((uint64_t*)(uintptr_t)referrer_addr)[i]);
    }
    vgc__ws("]]\n");
}

// Root-finder report: a root (pointer to an allocated-but-unmarked object) was
// found outside the GC heap. `in_stack`: the holding address falls inside a
// registered thread's [stack_lo,stack_hi] (the mark's stack scan should have
// covered it — a stack-range/scan bug) vs EXTERNAL (libc heap / anon mmap /
// TLS / a data segment vgc_data_segments misses — memory the GC never scans).
static inline void vgc_rootfind_report(uint64_t referrer, int in_stack, uint64_t target, uint64_t tsz, uint64_t kind) {
    vgc__ws("[vgc-rootfind ");
    vgc__ws(in_stack ? "STACKMISS" : "EXTERNAL ");
    const char* kn = kind == 1 ? "[stack]" : kind == 2 ? "[heap] " : kind == 3 ? "file   " : "anon   ";
    vgc__ws(" region="); vgc__ws(kn);
    vgc__ws(" root@="); vgc__wh(referrer);
    vgc__ws(" -> target="); vgc__wh(target);
    vgc__ws(" tsz="); vgc__wh(tsz);
    vgc__ws(" twords=[");
    uint64_t nw = tsz / 8; if (nw > 6) nw = 6;
    for (uint64_t i = 0; i < nw; i++) { if (i) vgc__ws(","); vgc__wh(((uint64_t*)(uintptr_t)target)[i]); }
    vgc__ws("]]\n");
}

// ============================================================
// Root-finder (DEBUG, -d vgc_verify, Linux) — locate the MISSED root.
// ============================================================
// When the mark-closure verifier is clean yet a live object is still being
// swept, the object is reachable only from a root the collector's root scan
// misses. This enumerates every writable region in /proc/self/maps and (via the
// V callback vgc_rootfind_region) scans it for pointers to allocated-but-
// UNMARKED GC objects, telling us WHERE the missed root physically lives — a
// thread stack the mark's range didn't cover, the libc heap, or an anon mmap the
// GC never scans. Single read() into a static buffer: no malloc (STW-suspended
// threads may hold the libc malloc lock). Runs in-STW, so it cannot shift the
// mutator/collector timing the residual depends on.
#if defined(__linux__)
  #include <fcntl.h>
  extern void vgc_rootfind_region(uintptr_t lo, uintptr_t hi, int kind); // V callback; kind 0=anon 1=[stack] 2=[heap] 3=file
  static inline uintptr_t vgc__hex(const char* p, const char** end) {
      uintptr_t v = 0;
      while (1) {
          char c = *p; int d;
          if (c >= '0' && c <= '9') d = c - '0';
          else if (c >= 'a' && c <= 'f') d = c - 'a' + 10;
          else if (c >= 'A' && c <= 'F') d = c - 'A' + 10;
          else break;
          v = (v << 4) | (uintptr_t)d; p++;
      }
      *end = p; return v;
  }
  static inline void vgc_rootfind_enumerate(uintptr_t arena_lo, uintptr_t arena_hi) {
      int fd = open("/proc/self/maps", O_RDONLY);
      if (fd < 0) return;
      static char buf[1 << 20];
      ssize_t n = 0, total = 0;
      while (total < (ssize_t)sizeof(buf) - 1 && (n = read(fd, buf + total, sizeof(buf) - 1 - total)) > 0) total += n;
      close(fd);
      buf[total > 0 ? total : 0] = 0;
      const char* p = buf;
      while (*p) {
          const char* e;
          uintptr_t lo = vgc__hex(p, &e);
          if (*e != '-') { while (*p && *p != '\n') p++; if (*p) p++; continue; }
          e++;
          uintptr_t hi = vgc__hex(e, &e);
          // perms: " rwxp"
          const char* perms = e + 1; // skip space
          int readable = perms[0] == 'r', writable = perms[1] == 'w';
          // classify the line's pathname (last field) before advancing
          const char* ln = p;                       // start of this line
          const char* nl = ln; while (*nl && *nl != '\n') nl++; // end of line
          int kind = 0;                              // anon
          // find pathname: last token; [stack]/[heap] markers, or a '/'-path = file
          for (const char* q = ln; q < nl; q++) {
              if (q[0] == '[' && q[1] == 's' && q[2] == 't') { kind = 1; break; } // [stack]
              if (q[0] == '[' && q[1] == 'h' && q[2] == 'e') { kind = 2; break; } // [heap]
              if (*q == '/') { kind = 3; break; }    // file-backed
          }
          // advance to next line
          p = (*nl) ? nl + 1 : nl;
          if (!readable || !writable || hi <= lo) continue;
          // skip the GC arena (its objects are the transitive case, already checked)
          if (lo >= arena_lo && hi <= arena_hi) continue;
          // Cost control: a root to a live structure lives in a SMALL holder — the
          // exe's .data (file-backed) / .bss (small anon) / libc [heap], or TLS.
          // Skip [stack] (kind 1; STACKMISS already proven empty by the live-range
          // classifier) and skip any anon region > 2 MiB (thread stacks ~8 MiB,
          // arena chunks huge) so the scan stays cheap enough to run every cycle
          // under churn without starving the mutators. .bss is a small anon region,
          // so it survives this cap.
          if (kind == 1) continue;
          if (kind == 0 && (hi - lo) > (uintptr_t)2 * 1024 * 1024) continue;
          vgc_rootfind_region(lo, hi, kind);
      }
  }
#elif defined(__APPLE__)
  // macOS rootfinder (DEBUG, -d vgc_verify). Same intent as the Linux version but
  // walks the task's VM map via mach_vm_region instead of /proc/self/maps — and,
  // unlike Linux, does NOT skip thread-stack / large-anon regions: spawned-thread
  // stacks are multi-MiB anon mappings, so skipping them would hide exactly the
  // STACKMISS we are hunting. Runs in-STW under -d vgc_verify only, so the cost is
  // acceptable for diagnosis. No malloc (suspended threads may hold the libc lock).
  #include <mach/mach.h>
  #include <mach/mach_vm.h>
  extern void vgc_rootfind_region(uintptr_t lo, uintptr_t hi, int kind); // V callback
  static inline void vgc_rootfind_enumerate(uintptr_t arena_lo, uintptr_t arena_hi) {
      mach_vm_address_t address = 0;
      while (1) {
          mach_vm_size_t size = 0;
          vm_region_basic_info_data_64_t info;
          mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
          mach_port_t object_name = MACH_PORT_NULL;
          kern_return_t kr = mach_vm_region(mach_task_self(), &address, &size,
              VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info, &count, &object_name);
          if (kr != KERN_SUCCESS) break;
          uintptr_t lo = (uintptr_t)address;
          uintptr_t hi = (uintptr_t)(address + size);
          int readable = (info.protection & VM_PROT_READ) != 0;
          int writable = (info.protection & VM_PROT_WRITE) != 0;
          address = address + size; // advance regardless
          if (!readable || !writable || hi <= lo) continue;
          // Skip regions fully inside the GC arena (heap->heap is the transitive
          // case the mark-closure verifier covers). The callback also does a
          // per-word arena exclusion for regions that straddle the bound.
          if (lo >= arena_lo && hi <= arena_hi) continue;
          // Skip absurdly large regions (the arena's 64 MiB chunks, shared caches):
          // a root to a live object lives in a small holder, a data segment, or a
          // thread stack (<=64 MiB). This keeps the in-STW scan bounded while still
          // covering every thread stack — the Linux version's blind spot.
          if ((hi - lo) > (uintptr_t)64 * 1024 * 1024) continue;
          vgc_rootfind_region(lo, hi, 0);
      }
  }
#else
  static inline void vgc_rootfind_enumerate(uintptr_t arena_lo, uintptr_t arena_hi) { (void)arena_lo; (void)arena_hi; }
#endif

#ifdef VGC_DIAG
// ============================================================
// OPTIONAL diagnostic trace ring + async-signal-safe crash dump (correlates GC
// cycles with thread lifecycle). OFF by default; enable with `-cflags -DVGC_DIAG`.
// ============================================================
#include <signal.h>
typedef struct { uint32_t seq; int ev; int slot; uint64_t a; uint64_t b; uint32_t port; } vgc_tev;
#define VGC_TRACE_N 16384
static vgc_tev vgc_trace_ring[VGC_TRACE_N];
static volatile uint32_t vgc_trace_seq = 0;
static inline void vgc_trace(int ev, int slot, uint64_t a, uint64_t b) {
    uint32_t i = (uint32_t)__sync_fetch_and_add(&vgc_trace_seq, 1);
    vgc_tev* e = &vgc_trace_ring[i & (VGC_TRACE_N - 1)];
    e->seq = i; e->ev = ev; e->slot = slot; e->a = a; e->b = b;
    e->port = vgc_thread_self_port();
}
static const char* vgc_ev_name(int ev) {
    switch (ev) {
        case 1: return "REG    "; case 2: return "BAR_IN "; case 3: return "BAR_OUT";
        case 4: return "EXIT   "; case 5: return "GC_BEG "; case 6: return "SUSP?  ";
        case 7: return "SUSP!  "; case 8: return "SCAN   "; case 9: return "SWEEP0 ";
        case 10: return "SWEEP1 "; case 11: return "RESUME "; case 12: return "GC_END "; case 20: return "PACE   "; case 21: return "MAYBEGC";
        case 99: return "INITDONE"; default: return "?      ";
    }
}
static void vgc_trace_dump(void) {
    vgc__ws("\n=== VGC TRACE (oldest->newest) ===\n");
    uint32_t end = vgc_trace_seq;
    uint32_t start = end > VGC_TRACE_N ? end - VGC_TRACE_N : 0;
    for (uint32_t i = start; i < end; i++) {
        vgc_tev* e = &vgc_trace_ring[i & (VGC_TRACE_N - 1)];
        vgc__ws("#"); vgc__wh(e->seq); vgc__ws(" port="); vgc__wh(e->port);
        vgc__ws(" "); vgc__ws(vgc_ev_name(e->ev));
        vgc__ws(" slot="); vgc__wh((uint64_t)(uint32_t)e->slot);
        vgc__ws(" a="); vgc__wh(e->a); vgc__ws(" b="); vgc__wh(e->b); vgc__ws("\n");
    }
    vgc__ws("=== END VGC TRACE ===\n");
}
static volatile uint32_t vgc_dumping = 0;
static void vgc_crash_handler(int sig) {
    if (__sync_val_compare_and_swap(&vgc_dumping, 0, 1) != 0) { for (;;) {} } // only first faulter dumps; others park
    vgc__ws("\n!!! VGC CRASH sig="); vgc__wh((uint64_t)sig);
    vgc__ws(" faulting_port="); vgc__wh(vgc_thread_self_port()); vgc__ws("\n");
    vgc_trace_dump();
    signal(sig, SIG_DFL);
    raise(sig);
}
static inline void vgc_trace_init(void) {
    signal(SIGSEGV, vgc_crash_handler);
    signal(SIGBUS, vgc_crash_handler);
}
#else
// Diagnostics compiled out: zero-overhead no-ops the optimizer elides.
static inline void vgc_trace(int ev, int slot, uint64_t a, uint64_t b) { (void)ev; (void)slot; (void)a; (void)b; }
static inline void vgc_trace_init(void) {}
#endif // VGC_DIAG

// cx-home/v#15: the collector's own static tables, which the data-segment root
// scan leaves out (vgc_scan_data_range). None holds an object reference:
// vgc_addr_map's uint16 arena indices are not pointers (four packed into one
// word can still read as a heap address, which rooted a dead object), and the
// suspend-record and slot-chunk tables hold the addresses of vgc_os_alloc'd
// chunks outside the arenas, which vgc_mark_roots walks explicitly to the
// high-water mark. Scanning them was ~190 KB of conservative words per cycle
// (before cx-home/v#27 the fixed suspend tables made it ~1 MB on darwin:
// pi-digits' data phase 120 -> 57 us of a ~430 us cycle). cx-home/v#15 lever
// 5: vgc_addr_map2 (lever 3's second arena index per chunk, 128 KB) is the same
// kind of table as vgc_addr_map and was scanned — 8 more pages for mincore to
// ask about every cycle, and its packed indices the same aliasing hazard — and
// the touched-page cache below holds page bits, not references.
// VGC_STATIC_TABLES is the count; vgc_scan_data_range sizes its exclusions by it.
#define VGC_STATIC_TABLES 7
typedef struct { uintptr_t base; uint64_t bits[16]; } vgc_tc_window; // 1,024 pages from base
static vgc_tc_window vgc_tc_windows[8];
static int vgc_tc_nwindows;
// cx-home/v#56: a stop-the-world cycle's markers each scan a slice of the data
// segments (vgc_roots_data_slice), so vgc_touched_ranges runs on several threads
// at once; the window table is read and grown under this lock (two markers
// taking one new window wrote two bases into it, and a slice then read another
// window's page bits as its own: untouched .bss pages faulted in).
static volatile uint32_t vgc_tc_lock;
static inline int vgc_static_tables(uintptr_t* los, uintptr_t* his) {
    // cx-home/v#69: the address maps and the chunk card tables are mapped
    // (vgc_addr_tables_init), outside the data segments; their pointers are left out
    los[0] = (uintptr_t)&vgc_addr_map;
    his[0] = (uintptr_t)&vgc_addr_map + sizeof(vgc_addr_map);
    los[1] = (uintptr_t)&vgc_susp_chunks[0];
    his[1] = (uintptr_t)&vgc_susp_chunks[0] + sizeof(vgc_susp_chunks);
    los[2] = (uintptr_t)&vgc_cache_chunk_tab[0];
    his[2] = (uintptr_t)&vgc_cache_chunk_tab[0] + sizeof(vgc_cache_chunk_tab);
    los[3] = (uintptr_t)&vgc_addr_map2;
    his[3] = (uintptr_t)&vgc_addr_map2 + sizeof(vgc_addr_map2);
    los[4] = (uintptr_t)&vgc_tc_windows[0];
    his[4] = (uintptr_t)&vgc_tc_windows[0] + sizeof(vgc_tc_windows);
    // cx-home/v#56 lever 10: the card tables by chunk (pointers to mmap'd
    // tables outside the arenas) and the registered chunks' indices
    los[5] = (uintptr_t)&vgc_chunk_cards;
    his[5] = (uintptr_t)&vgc_chunk_cards + sizeof(vgc_chunk_cards);
    los[6] = (uintptr_t)&vgc_chunk_list[0];
    his[6] = (uintptr_t)&vgc_chunk_list[0] + sizeof(vgc_chunk_list);
    return VGC_STATIC_TABLES;
}

// cx-home/v#15: the data-segment root scan reads only the pages a process has
// touched. A zero-fill __DATA/__bss/__common page the program never wrote is
// all zeros, so it can hold no object reference — but READING it faults a real
// zeroed page in on darwin (no shared zero page for anonymous memory: an 8 MB
// static array read once took the process from 1.5 to 9.7 MB resident). The
// conservative scan read every page of the 1.5 MB data segment on every cycle,
// so every cx program carried its whole data segment resident (~0.8 MB of it
// never written) and paid ~half of the ~100 us data phase on zero pages.
// vgc_touched_ranges splits [lo, hi) into the runs of pages that must be
// scanned: mincore(2) reports a page in core (resident: scanned) or paged out
// (MINCORE_PAGED_OUT: in the compressor or the pager — it holds whatever was
// written, so it is scanned, which faults it back in, as before); a page that
// is neither was never touched since exec. A file-backed __DATA page that was
// never written holds only its link-time contents, which cannot address the
// collector's heap (mmapped at run time). Linux is left out: its mincore has
// no paged-out bit (a swapped page reads as not resident), and its zero-fill
// read maps the shared zero page anyway (no RSS cost). Any failure — mincore
// refusing the range — falls back to the whole range, the scan before this
// change (cx-home/v#85: more pages than one vector, or more runs than `max`,
// no longer does).
// cx-home/v#15 lever 5: darwin's mincore costs ~0.46 us a page (one
// vm_map_page_range_info walk per page: 94 pages took 41-44 us on dev2, 1 page
// 0.6 us), so asking about every page of the data segment each cycle was most
// of the data phase — pi-digits 3000: ~29 us of its 48. A page once seen
// touched is remembered (vgc_tc_windows) and scanned on every later cycle
// without asking: scanning a page is always sound (the scan is conservative;
// a page that left core is only read back in), so only the pages not yet seen
// touched are asked about, one mincore call per run of them.
// cx-home/v#85: the range is asked about in BLOCKS of 1,024 pages, each block
// aligned to 1,024 pages of address, and a window is one such block. The first
// shape asked only when the whole range fit one 1,024-entry vector and scanned
// it whole otherwise — "more pages than the vector" was a fallback, and with
// 4 KB pages (x86-64) an 8 MB .bss table is 2,048 pages, so every collection
// read the whole table and faulted all of it in (vgc_data_touched_test: 2,047
// untouched pages in core; with 16 KB pages the same table is 512 pages and
// fit, and a 16 MB one would not have). A window is taken only once its block
// shows a touched page, so a large untouched table uses none. More runs than
// `max` no longer falls back to the whole range either: the last run is grown
// over the gap (scanning more is always sound), which costs the gap's pages
// and not the range's.
static inline vgc_tc_window* vgc_tc_window_find(uintptr_t wbase) {
    for (int i = 0; i < vgc_tc_nwindows; i++) {
        if (vgc_tc_windows[i].base == wbase) return &vgc_tc_windows[i];
    }
    return 0;
}
static inline vgc_tc_window* vgc_tc_window_take(uintptr_t wbase) {
    if (vgc_tc_nwindows < (int)(sizeof(vgc_tc_windows) / sizeof(vgc_tc_windows[0]))) {
        vgc_tc_window* w = &vgc_tc_windows[vgc_tc_nwindows++];
        w->base = wbase; // bits are zero: a static, and never reused
        return w;
    }
    return 0; // no room: every page of the block is asked about each cycle
}
#if defined(__APPLE__) && defined(MINCORE_PAGED_OUT)
#include <mach/mach.h>
#include <mach/mach_vm.h>
// https://github.com/cx-home/v/issues/125 V1: the pages never seen touched were asked about on
// every cycle — the data segment's untouched tail costs mincore ~0.3-1 us a page on every root
// scan. On the store journal-append row (768,000 records, 715 collections) that was 38 pages of
// cx's per-thread spare tables (g_nbuf_pool, g_ftab_pool, g_rec_spares, ...: 600 KB, a few of
// their pages written) in 3 calls on every cycle — most of the data phase (41 us of it, the scan
// of the 125 KB touched being 18). The gate: a page of an anonymous private map entry that is
// touched stays counted in the entry's pages_resident + pages_swapped_out (the compressor's pages
// are counted as swapped out; a data segment's pages are never purged), so the sum never falls,
// and a page newly touched raises it. One mach_vm_region_recurse a root scan and an entry
// (~1.6 us for a 2.6 MB entry on pbm1) reads the sum; when it equals the sum read at the start of
// a scan that asked about every not-yet-seen page of the entry and recorded every touched one in
// vgc_tc_windows, no page of the entry has been touched since, and its unseen pages are answered
// untouched without asking. Any other outcome — a new or moved entry, a sum that moved, a submap,
// a refused query, a mincore failure or a touched page with no window to record it in — asks as
// before and re-arms the gate only at the next scan that asks about all of them. The scan runs
// under the stop, so nothing writes the segment between the sum's read and the asks.
typedef struct { uintptr_t lo; uintptr_t hi; uint64_t stamp; uint64_t epoch; int armed; int skip; } vgc_tc_entry;
static vgc_tc_entry vgc_tc_entries[8];
static int vgc_tc_nentries;
VGC_COUNTER static uint64_t vgc_tc_epoch = 1; // a root scan's number (vgc_tc_cycle)
VGC_COUNTER static uint64_t vgc_tc_asked_total; // the pages asked about since exec (vgc_data_touched_test)
static inline uint64_t vgc_tc_asked_pages(void) { return vgc_tc_asked_total; }
static inline void vgc_tc_cycle(void) { vgc_tc_epoch++; }
static int vgc_tc_gate_on = 1; // VGC_TC_GATE=0: every unseen page is asked about on every scan, as before
// https://github.com/cx-home/v/issues/121 S7: vgc_noscan_clip — the zero-filled no-scan section
// (__DATA,__vnoscanz: the pointer-free zero tables and, with cgen's vgc_own_storage, the collector's
// own tables) gets a kernel map entry of its own. The gate above reads the resident sum of the map
// entry an asked page lies in, and that entry was the whole zero-fill part of __DATA: __bss, __common
// and this section. The collector writes new pages of its own tables as the heap grows (vgc_heap, the
// pool's per-kind lists and tallies, the meters), each one moved the sum, and the next root scan asked
// about every never-touched page of the program's data again — and found none: cx's string-of-page
// loop asked about 70 and 69 pages in its second and third collections (0.29 us a page), 41 us of the
// 622 us its first 50 calls spend collecting; the sum read 19, 29, 33, 33 and every page touched in
// between was the collector's or a no-scan table's. madvise(MADV_RANDOM) changes nothing for zero-fill
// memory but the entry's `behavior`, and the kernel does not merge entries whose behavior differs, so
// the section's whole pages leave the program data's entry (a C test: one entry of 200 pages whose sum
// moved 2 -> 12 on 10 tail pages; after the call the head's sum stays 1 on the same touches). The gate
// is unchanged: were the entry not clipped, the scan asks as before — nothing sound hangs on the clip.
// VGC_NOSCAN_CLIP=0: no call (the red arm).
VGC_COUNTER static int vgc_noscan_clip_n; // the sections clipped (vgc_data_touched_test)
static inline int vgc_noscan_clipped(void) { return vgc_noscan_clip_n; }
static inline void vgc_noscan_clip(void) {
    const char* e = getenv("VGC_NOSCAN_CLIP");
    if (e != 0 && e[0] == '0') return;
    const uintptr_t ps = (uintptr_t)getpagesize();
    const struct mach_header_64* imgs[2];
    imgs[0] = (const struct mach_header_64*)_dyld_get_image_header(0);
    imgs[1] = 0;
    Dl_info info;
    if (dladdr((const void*)&vgc__image_marker, &info) != 0 && info.dli_fbase != 0
        && info.dli_fbase != (const void*)imgs[0]) {
        imgs[1] = (const struct mach_header_64*)info.dli_fbase;
    }
    for (int k = 0; k < 2; k++) {
        if (imgs[k] == 0) continue;
        unsigned long sz = 0;
        uint8_t* p = getsectiondata(imgs[k], "__DATA", "__vnoscanz", &sz);
        if (p == 0 || sz == 0) continue;
        const uintptr_t lo = ((uintptr_t)p + ps - 1) & ~(ps - 1);
        const uintptr_t hi = ((uintptr_t)p + (uintptr_t)sz) & ~(ps - 1);
        if (hi > lo && madvise((void*)lo, (size_t)(hi - lo), MADV_RANDOM) == 0) vgc_noscan_clip_n++;
    }
}
static inline void vgc_tc_init(void) {
    const char* e = getenv("VGC_TC_GATE");
    if (e != 0 && e[0] == '0') vgc_tc_gate_on = 0;
    vgc_noscan_clip();
}
// the gate's entry for page address a, its skip decided once a scan (under vgc_tc_lock); 0 = ask
static inline vgc_tc_entry* vgc_tc_entry_for(uintptr_t a) {
    vgc_tc_entry* e = 0;
    for (int i = 0; i < vgc_tc_nentries; i++) {
        if (a >= vgc_tc_entries[i].lo && a < vgc_tc_entries[i].hi) { e = &vgc_tc_entries[i]; break; }
    }
    if (!vgc_tc_gate_on) return 0;
    if (e && e->epoch == vgc_tc_epoch) return e;
    mach_vm_address_t ra = (mach_vm_address_t)a;
    mach_vm_size_t rs = 0;
    natural_t depth = 0;
    vm_region_submap_info_data_64_t info;
    mach_msg_type_number_t cnt = VM_REGION_SUBMAP_INFO_COUNT_64;
    vgc_dsc[15] += 1;
    kern_return_t kr = mach_vm_region_recurse(mach_task_self(), &ra, &rs, &depth,
                                              (vm_region_recurse_info_t)&info, &cnt);
    if (kr != KERN_SUCCESS || info.is_submap || (uintptr_t)ra > a || a >= (uintptr_t)(ra + rs)) {
        if (e) { e->armed = 0; e->skip = 0; e->epoch = vgc_tc_epoch; }
        return 0;
    }
    if (!e || e->lo != (uintptr_t)ra || e->hi != (uintptr_t)(ra + rs)) {
        if (!e) {
            if (vgc_tc_nentries >= (int)(sizeof(vgc_tc_entries) / sizeof(vgc_tc_entries[0]))) return 0;
            e = &vgc_tc_entries[vgc_tc_nentries++];
        }
        e->lo = (uintptr_t)ra;
        e->hi = (uintptr_t)(ra + rs);
        e->armed = 0;
    }
    const uint64_t c = (uint64_t)info.pages_resident + (uint64_t)info.pages_swapped_out;
    e->epoch = vgc_tc_epoch;
    e->skip = e->armed && e->stamp == c;
    if (!e->skip) {
        e->stamp = c; // this scan asks about every unseen page of the entry
        e->armed = 1;
    } else {
        vgc_dsc[14] += 1;
    }
    return e;
}
#else
static inline void vgc_tc_cycle(void) {}
static inline void vgc_tc_init(void) {}
static inline uint64_t vgc_tc_asked_pages(void) { return 0; }
static inline int vgc_noscan_clipped(void) { return 0; }
#endif
#if defined(__APPLE__) && defined(MINCORE_PAGED_OUT)
static inline int vgc_touched_ranges(uintptr_t lo, uintptr_t hi, uintptr_t* los, uintptr_t* his, int max) {
    if (hi <= lo || max < 1) {
        return 0;
    }
    const uintptr_t ps = (uintptr_t)getpagesize();
    const uintptr_t blk = 1024 * ps;
    const uintptr_t end = (hi + ps - 1) & ~(ps - 1);
    unsigned char vec[1024];
    int n = 0;
    int asked = 1;
    // the collector or the markers, under the stop (vgc_mark_roots,
    // vgc_roots_data_slice): the window table under vgc_tc_lock
    vgc_mutex_lock(&vgc_tc_lock);
    uintptr_t base = lo & ~(ps - 1);
    while (base < end && asked) {
        const uintptr_t wbase = base & ~(blk - 1);
        const uintptr_t top = (end - wbase > blk) ? wbase + blk : end;
        const uintptr_t npages = (top - base) / ps; // 1..1024
        const uintptr_t off = (base - wbase) / ps;
        vgc_tc_window* w = vgc_tc_window_find(wbase);
        uintptr_t i = 0;
        while (i < npages) {
            if (w && ((w->bits[(off + i) >> 6] >> ((off + i) & 63)) & 1)) {
                vec[i++] = MINCORE_INCORE; // seen touched before
                continue;
            }
            uintptr_t j = i + 1;
            while (j < npages && !(w && ((w->bits[(off + j) >> 6] >> ((off + j) & 63)) & 1))) {
                j++;
            }
            vgc_tc_entry* e = vgc_tc_entry_for(base + i * ps);
            if (e) {
                const uintptr_t ej = (e->hi - base + ps - 1) / ps; // the run stays inside the entry
                if (ej < j) j = ej;
                if (e->skip) {
                    for (uintptr_t k = i; k < j; k++) vec[k] = 0; // unseen, and the entry's sum has not moved
                    i = j;
                    continue;
                }
            }
            vgc_dsc[1] += (uint64_t)(j - i);
            vgc_dsc[2] += 1;
            vgc_tc_asked_total += (uint64_t)(j - i);
            if (mincore((caddr_t)(base + i * ps), (size_t)((j - i) * ps), (char*)&vec[i]) != 0) {
                if (e) e->armed = 0;
                asked = 0;
                break;
            }
            for (uintptr_t k = i; k < j; k++) {
                if (vec[k] & (MINCORE_INCORE | MINCORE_PAGED_OUT)) {
                    if (!w) w = vgc_tc_window_take(wbase);
                    if (!w) {
                        if (e) e->armed = 0; // a touched page not recorded: the gate cannot answer for it
                        break;
                    }
                    w->bits[(off + k) >> 6] |= (uint64_t)1 << ((off + k) & 63);
                }
            }
            i = j;
        }
        if (!asked) {
            break;
        }
        for (i = 0; i < npages; i++) {
            if ((vec[i] & (MINCORE_INCORE | MINCORE_PAGED_OUT)) == 0) {
                continue; // never touched since exec: all zeros
            }
            uintptr_t plo = base + i * ps;
            uintptr_t phi = plo + ps;
            if (plo < lo) plo = lo;
            if (phi > hi) phi = hi;
            if (n > 0 && his[n - 1] == plo) {
                his[n - 1] = phi;
            } else if (n < max) {
                los[n] = plo;
                his[n] = phi;
                n++;
            } else {
                his[n - 1] = phi; // out of runs: the last one grows over the gap
            }
        }
        base = top;
    }
    vgc_mutex_unlock(&vgc_tc_lock);
    if (asked) {
        return n;
    }
    los[0] = lo; // mincore refused the range: scanned whole, as before
    his[0] = hi;
    return 1;
}
#else
static inline int vgc_touched_ranges(uintptr_t lo, uintptr_t hi, uintptr_t* los, uintptr_t* his, int max) {
    if (hi <= lo || max < 1) {
        return 0;
    }
    los[0] = lo;
    his[0] = hi;
    return 1;
}
#endif

// cx-home/v#56 lever 16: vgc_stack_candidates — the thread-stack scan's byte loop (vgc_scan_stack_range
// reads every byte offset a with a + sizeof(word) <= hi, cx-home/v#60). It answers up to cap offsets in
// [a, hi) whose word lies in [alo, ahi), in address order, writes them to out, and sets *next to the
// first offset it has not read (hi once the range is done); the caller shades each. Why a C function of
// its own: the PGO profile recorded vgc_scan_stack_range with zero counts (pre-inlined into
// vgc_mark_roots and vgc_roots_stacks_slice), and the shipped PGO build's stack phase read slower than
// the -O2 build's on the same tree — fasta 1,000,000, 3,085 cycles: 50.0 vs 43.3 us a cycle at the head,
// 53.5 vs 43.8 with lever 15, which changed nothing in the loop (measure/collector-epic-105). Kept out of
// the profile (noinline, no_profile_instrument_function), both builds compile it alike. It reads eight
// offsets a pass, one unsigned compare each ((v - alo) < (ahi - alo)), and branches once per pass.
#if defined(_MSC_VER) && !defined(__clang__)
  #define VGC_STACK_SCAN_FN __declspec(noinline) static
#elif (defined(__clang__) || (defined(__GNUC__) && __GNUC__ >= 7)) && !defined(__TINYC__)
  #define VGC_STACK_SCAN_FN __attribute__((noinline, no_profile_instrument_function)) static
#else
  #define VGC_STACK_SCAN_FN __attribute__((noinline)) static
#endif
// cx-home/v#92: an ASan build reads the words with the builtin, which the
// compiler turns into plain loads; a call to memcpy would reach ASan's
// interceptor, which checks the range.
#if defined(VGC_ASAN)
  #define VGC_WORD_MEMCPY __builtin_memcpy
#else
  #define VGC_WORD_MEMCPY memcpy
#endif
// https://github.com/cx-home/v/issues/125 V1: vgc_word_candidates — vgc_stack_candidates2's test at
// aligned words only (a data range's words are typed: the compiler aligns them): up to cap addresses
// in [a, hi) whose word lies in [alo, ahi) or [blo, bhi), in address order; *next is the first word
// not read (hi once the range is done). vgc_scan_data_words shades each.
VGC_NO_ASAN VGC_STACK_SCAN_FN int vgc_word_candidates(uintptr_t a, uintptr_t hi, uintptr_t alo, uintptr_t ahi,
                                           uintptr_t blo, uintptr_t bhi, uintptr_t* out, int cap, uintptr_t* next) {
    const uintptr_t W = sizeof(uintptr_t);
    const uintptr_t span = ahi > alo ? ahi - alo : 0;
    const uintptr_t bspan = bhi > blo ? bhi - blo : 0;
    if (cap < 1) {
        *next = a;
        return 0;
    }
    if (hi < a || hi - a < W || (span == 0 && bspan == 0)) {
        *next = hi;
        return 0;
    }
    int n = 0;
    while (hi - a >= 8 * W) {
        const uintptr_t* p = (const uintptr_t*)a;
        uintptr_t v0 = p[0], v1 = p[1], v2 = p[2], v3 = p[3], v4 = p[4], v5 = p[5], v6 = p[6], v7 = p[7];
        unsigned m = (unsigned)((v0 - alo < span) | (v0 - blo < bspan)) | (unsigned)((v1 - alo < span) | (v1 - blo < bspan)) << 1
            | (unsigned)((v2 - alo < span) | (v2 - blo < bspan)) << 2 | (unsigned)((v3 - alo < span) | (v3 - blo < bspan)) << 3
            | (unsigned)((v4 - alo < span) | (v4 - blo < bspan)) << 4 | (unsigned)((v5 - alo < span) | (v5 - blo < bspan)) << 5
            | (unsigned)((v6 - alo < span) | (v6 - blo < bspan)) << 6 | (unsigned)((v7 - alo < span) | (v7 - blo < bspan)) << 7;
        if (m != 0) {
            for (unsigned k = 0; k < 8; k++) {
                if ((m >> k) & 1u) {
                    out[n++] = a + k * W;
                    if (n == cap) {
                        *next = a + (k + 1) * W;
                        return n;
                    }
                }
            }
        }
        a += 8 * W;
    }
    for (; hi - a >= W; a += W) {
        const uintptr_t v = *(const uintptr_t*)a;
        if ((v - alo < span) | (v - blo < bspan)) {
            out[n++] = a;
            if (n == cap) {
                *next = a + W;
                return n;
            }
        }
    }
    *next = hi;
    return n;
}
// https://github.com/cx-home/v/issues/121 S6a: vgc_word_candidates_vec — vgc_word_candidates with the
// eight-word pass tested in vector registers first (arm64: two words a vector, both ranges exactly as
// the scalar test: v - alo < span, v - blo < bspan; the four results are or-ed, reduced once, and the
// pass branches once). A pass with any hit is read again by the scalar code of vgc_word_candidates'
// pass, so the addresses written, their order and the cap's *next are the same. On cx's
// string-of-page loop a collection's data scan reads 20,588 words and 5.9 % are candidates: the scalar
// pass is 71 instructions for 8 words whether or not one hits. Other targets: the scalar function.
#if defined(__aarch64__) && defined(__ARM_NEON) && (defined(__clang__) || defined(__GNUC__)) && !defined(__TINYC__)
  #include <arm_neon.h>
  #define VGC_WORD_VEC 1
#else
  #define VGC_WORD_VEC 0
#endif
static inline int vgc_word_candidates_has_vec(void) {
    return VGC_WORD_VEC;
}
#if VGC_WORD_VEC
VGC_NO_ASAN VGC_STACK_SCAN_FN int vgc_word_candidates_vec(uintptr_t a, uintptr_t hi, uintptr_t alo, uintptr_t ahi,
                                           uintptr_t blo, uintptr_t bhi, uintptr_t* out, int cap, uintptr_t* next) {
    const uintptr_t W = sizeof(uintptr_t);
    const uintptr_t span = ahi > alo ? ahi - alo : 0;
    const uintptr_t bspan = bhi > blo ? bhi - blo : 0;
    if (cap < 1) {
        *next = a;
        return 0;
    }
    if (hi < a || hi - a < W || (span == 0 && bspan == 0)) {
        *next = hi;
        return 0;
    }
    const uint64x2_t valo = vdupq_n_u64((uint64_t)alo), vspan = vdupq_n_u64((uint64_t)span);
    const uint64x2_t vblo = vdupq_n_u64((uint64_t)blo), vbspan = vdupq_n_u64((uint64_t)bspan);
    int n = 0;
    while (hi - a >= 8 * W) {
        const uint64_t* q = (const uint64_t*)a;
        const uint64x2_t x0 = vld1q_u64(q), x1 = vld1q_u64(q + 2), x2 = vld1q_u64(q + 4), x3 = vld1q_u64(q + 6);
        const uint64x2_t h0 = vorrq_u64(vcltq_u64(vsubq_u64(x0, valo), vspan), vcltq_u64(vsubq_u64(x0, vblo), vbspan));
        const uint64x2_t h1 = vorrq_u64(vcltq_u64(vsubq_u64(x1, valo), vspan), vcltq_u64(vsubq_u64(x1, vblo), vbspan));
        const uint64x2_t h2 = vorrq_u64(vcltq_u64(vsubq_u64(x2, valo), vspan), vcltq_u64(vsubq_u64(x2, vblo), vbspan));
        const uint64x2_t h3 = vorrq_u64(vcltq_u64(vsubq_u64(x3, valo), vspan), vcltq_u64(vsubq_u64(x3, vblo), vbspan));
        const uint64x2_t any = vorrq_u64(vorrq_u64(h0, h1), vorrq_u64(h2, h3));
        if (vmaxvq_u32(vreinterpretq_u32_u64(any)) != 0) {
            // a hit in these eight words: the scalar pass of vgc_word_candidates, word for word
            const uintptr_t* p = (const uintptr_t*)a;
            for (unsigned k = 0; k < 8; k++) {
                const uintptr_t v = p[k];
                if ((v - alo < span) | (v - blo < bspan)) {
                    out[n++] = a + k * W;
                    if (n == cap) {
                        *next = a + (k + 1) * W;
                        return n;
                    }
                }
            }
        }
        a += 8 * W;
    }
    for (; hi - a >= W; a += W) {
        const uintptr_t v = *(const uintptr_t*)a;
        if ((v - alo < span) | (v - blo < bspan)) {
            out[n++] = a;
            if (n == cap) {
                *next = a + W;
                return n;
            }
        }
    }
    *next = hi;
    return n;
}
#else
static inline int vgc_word_candidates_vec(uintptr_t a, uintptr_t hi, uintptr_t alo, uintptr_t ahi,
                                          uintptr_t blo, uintptr_t bhi, uintptr_t* out, int cap, uintptr_t* next) {
    return vgc_word_candidates(a, hi, alo, ahi, blo, bhi, out, cap, next);
}
#endif
// vgc_word_candidates_selftest: 0, or the number of the first case where vgc_word_candidates_vec and
// vgc_word_candidates did not write the same out[] and *next (vgc_word_candidates_test.v). Cases: the
// ranges' edges (lo - 1, lo, hi - 1, hi of both) among zeros at every place of a pass; 10,003 random
// words (one in eight inside a range) at caps 1, 7 and 64, with and without the second range, from
// every start of the first pass.
static int vgc_word_candidates_same(const uintptr_t* buf, size_t words, uintptr_t alo, uintptr_t ahi,
                                    uintptr_t blo, uintptr_t bhi, int cap) {
    uintptr_t o1[64], o2[64];
    uintptr_t a1 = (uintptr_t)buf, a2 = a1;
    const uintptr_t hi = a1 + words * sizeof(uintptr_t);
    size_t total = 0;
    for (;;) {
        uintptr_t n1 = hi, n2 = hi;
        const int c1 = vgc_word_candidates(a1, hi, alo, ahi, blo, bhi, o1, cap, &n1);
        const int c2 = vgc_word_candidates_vec(a2, hi, alo, ahi, blo, bhi, o2, cap, &n2);
        if (c1 != c2 || n1 != n2) {
            return 0;
        }
        for (int k = 0; k < c1; k++) {
            if (o1[k] != o2[k]) {
                return 0;
            }
        }
        total += (size_t)c1;
        if (n1 >= hi || n1 <= a1) {
            break;
        }
        a1 = n1;
        a2 = n2;
    }
    // the scalar function against the definition, so two wrong passes cannot agree
    size_t want = 0;
    const uintptr_t span = ahi > alo ? ahi - alo : 0, bspan = bhi > blo ? bhi - blo : 0;
    for (size_t k = 0; k < words; k++) {
        want += (buf[k] - alo < span) || (buf[k] - blo < bspan);
    }
    return total == want;
}
static int vgc_word_candidates_selftest_on(uintptr_t* buf, int words);
static int vgc_word_candidates_selftest(void) {
    enum { VGC_WCS_N = 10003 };
    // not a static array: the data segments are the scan's own input
    uintptr_t* buf = (uintptr_t*)malloc(VGC_WCS_N * sizeof(uintptr_t));
    if (buf == NULL) {
        return 9;
    }
    const int r = vgc_word_candidates_selftest_on(buf, VGC_WCS_N);
    free(buf);
    return r;
}
static int vgc_word_candidates_selftest_on(uintptr_t* buf, int words) {
    const uintptr_t alo = (uintptr_t)0x100000000ULL, ahi = alo + (uintptr_t)0x4000000ULL;
    const uintptr_t blo = (uintptr_t)0x700000000000ULL, bhi = blo + (uintptr_t)0x10000ULL;
    const uintptr_t edges[8] = {alo - 1, alo, ahi - 1, ahi, blo - 1, blo, bhi - 1, bhi};
    // the edges, one at a time at each place of two passes and a tail
    for (int e = 0; e < 8; e++) {
        for (int at = 0; at < 19; at++) {
            for (int k = 0; k < 19; k++) {
                buf[k] = 0;
            }
            buf[at] = edges[e];
            if (!vgc_word_candidates_same(buf, 19, alo, ahi, blo, bhi, 64)) {
                return 1;
            }
            // the second range empty: its edges are no candidates
            if (!vgc_word_candidates_same(buf, 19, alo, ahi, 0, 0, 64)) {
                return 2;
            }
        }
    }
    // all eight edges in one pass, at caps that end inside it
    for (int k = 0; k < 19; k++) {
        buf[k] = k < 8 ? edges[k] : (k < 16 ? edges[15 - k] : 0);
    }
    for (int cap = 1; cap <= 9; cap++) {
        if (!vgc_word_candidates_same(buf, 19, alo, ahi, blo, bhi, cap)) {
            return 3;
        }
    }
    // random words
    uint64_t x = 0x9E3779B97F4A7C15ULL;
    for (int k = 0; k < words; k++) {
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        const uint64_t r = x >> 8;
        switch (x & 15) {
        case 0: buf[k] = alo + (uintptr_t)(r % (ahi - alo)); break;
        case 1: buf[k] = blo + (uintptr_t)(r % (bhi - blo)); break;
        case 2: buf[k] = 0; break;
        case 3: buf[k] = (uintptr_t)(r & 0xffff); break;
        case 4: buf[k] = alo - 1 - (uintptr_t)(r & 0xff); break;
        case 5: buf[k] = ahi + (uintptr_t)(r & 0xff); break;
        default: buf[k] = (uintptr_t)x; break;
        }
    }
    const int caps[3] = {1, 7, 64};
    for (int c = 0; c < 3; c++) {
        for (int start = 0; start < 9; start++) {
            if (!vgc_word_candidates_same(buf + start, words - start, alo, ahi, blo, bhi, caps[c])) {
                return 4;
            }
            if (!vgc_word_candidates_same(buf + start, words - start, alo, ahi, 0, 0, caps[c])) {
                return 5;
            }
            if (!vgc_word_candidates_same(buf + start, words - start, 0, 0, blo, bhi, caps[c])) {
                return 6;
            }
        }
    }
    return 0;
}
// cx-home/v#105 R5: vgc_stack_candidates2 reads the words once for two ranges, [alo, ahi) (the arenas'
// bounds) and [blo, bhi) (the closure range; empty when no closure exists), instead of a second byte
// pass over every stack for the closure range: one more unsigned compare a word.
VGC_NO_ASAN VGC_STACK_SCAN_FN int vgc_stack_candidates2(uintptr_t a, uintptr_t hi, uintptr_t alo, uintptr_t ahi,
                                           uintptr_t blo, uintptr_t bhi, uintptr_t* out, int cap, uintptr_t* next) {
    const uintptr_t W = sizeof(uintptr_t);
    if (cap < 1) {
        *next = a;
        return 0;
    }
    const uintptr_t span = ahi > alo ? ahi - alo : 0;
    const uintptr_t bspan = bhi > blo ? bhi - blo : 0;
    if (hi < a || hi - a < W || (span == 0 && bspan == 0)) {
        *next = hi;
        return 0;
    }
    const uintptr_t last = hi - W; // the last offset whose word lies below hi
    int n = 0;
    while (a <= last && last - a >= 7) {
        uintptr_t v0, v1, v2, v3, v4, v5, v6, v7;
        VGC_WORD_MEMCPY(&v0, (const void*)(a + 0), W);
        VGC_WORD_MEMCPY(&v1, (const void*)(a + 1), W);
        VGC_WORD_MEMCPY(&v2, (const void*)(a + 2), W);
        VGC_WORD_MEMCPY(&v3, (const void*)(a + 3), W);
        VGC_WORD_MEMCPY(&v4, (const void*)(a + 4), W);
        VGC_WORD_MEMCPY(&v5, (const void*)(a + 5), W);
        VGC_WORD_MEMCPY(&v6, (const void*)(a + 6), W);
        VGC_WORD_MEMCPY(&v7, (const void*)(a + 7), W);
        unsigned m = (unsigned)((v0 - alo < span) | (v0 - blo < bspan)) | (unsigned)((v1 - alo < span) | (v1 - blo < bspan)) << 1
            | (unsigned)((v2 - alo < span) | (v2 - blo < bspan)) << 2 | (unsigned)((v3 - alo < span) | (v3 - blo < bspan)) << 3
            | (unsigned)((v4 - alo < span) | (v4 - blo < bspan)) << 4 | (unsigned)((v5 - alo < span) | (v5 - blo < bspan)) << 5
            | (unsigned)((v6 - alo < span) | (v6 - blo < bspan)) << 6 | (unsigned)((v7 - alo < span) | (v7 - blo < bspan)) << 7;
        if (m != 0) {
            for (unsigned k = 0; k < 8; k++) {
                if ((m >> k) & 1u) {
                    out[n++] = a + k;
                    if (n == cap) {
                        *next = a + k + 1;
                        return n;
                    }
                }
            }
        }
        a += 8;
    }
    for (; a <= last; a++) {
        uintptr_t v;
        VGC_WORD_MEMCPY(&v, (const void*)a, W);
        if ((v - alo < span) | (v - blo < bspan)) {
            out[n++] = a;
            if (n == cap) {
                *next = a + 1;
                return n;
            }
        }
    }
    *next = hi;
    return n;
}

VGC_NO_ASAN VGC_STACK_SCAN_FN int vgc_stack_candidates(uintptr_t a, uintptr_t hi, uintptr_t alo, uintptr_t ahi,
                                           uintptr_t* out, int cap, uintptr_t* next) {
    if (ahi <= alo) {
        if (cap >= 1) {
            *next = hi;
        } else {
            *next = a;
        }
        return 0;
    }
    return vgc_stack_candidates2(a, hi, alo, ahi, 0, 0, out, cap, next);
}

#endif // VGC_PLATFORM_H
