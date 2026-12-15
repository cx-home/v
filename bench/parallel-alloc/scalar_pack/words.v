// The program of vgc_scalar_pack_test.v (https://github.com/cx-home/v/issues/133):
// pointer-free scalars declared between pointer-free tables. All of it is
// outside the root scan; the scalars must still lie together, in a few pages,
// not one in every table's shadow. A table of a few words (sp_s, a tally) is
// as hot as a scalar and lies with them.
module main

__global sp_a u64
__global sp_t1 = [65536]u8{}
__global sp_b = u64(7)
__global sp_t2 = [8192]u64{}
__global sp_c int
__global sp_t3 = [65536]u8{}
__global sp_d = i64(-3)
__global sp_t4 = [8192]u64{}
__global sp_e u64
__global sp_t5 = [65536]u8{}
__global sp_f f64
__global sp_t6 = [8192]u64{}
__global sp_s = [4]u64{}
__global sp_t7 = [65536]u8{}

const sp_k = [u64(3), 5, 7, 11]!

fn main() {
	sp_t1[65535] = 1
	sp_t5[0] = 1
	sp_t6[1] = 1
	sp_t7[1] = 1
	sp_s[3] = 1
	sp_t3[1] = 1
	sp_t4[1] = 1
	sp_t2[1] = 1
	sp_a += u64(sp_t1[65535]) + sp_k[3]
	addrs := [usize(voidptr(&sp_a)), usize(voidptr(&sp_b)), usize(voidptr(&sp_c)),
		usize(voidptr(&sp_d)), usize(voidptr(&sp_e)), usize(voidptr(&sp_f)), usize(voidptr(&sp_s[0]))]
	mut lo := addrs[0]
	mut hi := addrs[0]
	mut ok := true
	for a in addrs {
		if a < lo {
			lo = a
		}
		if a > hi {
			hi = a
		}
		ok = ok && vgc_noscan_word(a)
	}
	ok = ok && vgc_noscan_word(usize(voidptr(&sp_t1[0])))
		&& vgc_noscan_word(usize(voidptr(&sp_t2[8191])))
		&& vgc_noscan_word(usize(voidptr(&sp_t5[65535])))
		&& vgc_noscan_word(usize(voidptr(&sp_k[0])))
	println('span=${hi - lo} noscan=${ok} a=${sp_a}')
	if !ok {
		exit(3)
	}
}
