module sha256

// The x86 SHA extensions (SHA-NI), chosen at run time by CPUID (sha256block_x86.h);
// block() falls back to block_generic where the CPU or the compiler lacks them.
#include "@VEXEROOT/vlib/crypto/sha256/sha256block_x86.h"

fn C.v_sha256_block_x86(state &u32, data &u8, nblocks usize) int
fn C.v_sha256_x86_available() int
