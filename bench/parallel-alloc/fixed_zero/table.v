// The program of vgc_fixed_zero_test.v (https://github.com/cx-home/v/issues/133):
// a 4 MB zero table of bytes and a small one of u64, both pointer-free, so
// both outside the root scan — and neither may cost its size in the file.
module main

__global fz_table = [4194304]u8{}
__global fz_tally = [4]u64{}

fn main() {
	fz_table[4194303] = 1
	fz_tally[3] = u64(fz_table[4194303])
	ok := vgc_noscan_word(usize(voidptr(&fz_table[0])))
		&& vgc_noscan_word(usize(voidptr(&fz_table[4194303])))
		&& vgc_noscan_word(usize(voidptr(&fz_tally[0])))
		&& vgc_noscan_word(usize(voidptr(&fz_tally[3])))
	println('noscan=${ok} tally=${fz_tally[3]}')
	if !ok {
		exit(3)
	}
}
