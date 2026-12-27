// Copyright (c) 2019-2024 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by an MIT license
// that can be found in the LICENSE file.
module seed

// time_seed_32 returns a 32-bit seed generated from system time.
@[manualfree]
pub fn time_seed_32() u32 {
	sa := time_seed_array(1)
	res := sa[0]
	unsafe { sa.free() }
	return res
}

// time_seed_64 returns a 64-bit seed generated from system time.
@[manualfree]
pub fn time_seed_64() u64 {
	seed_data := time_seed_array(2)
	lower := u64(seed_data[0])
	upper := u64(seed_data[1])
	unsafe { seed_data.free() }
	res := lower | (upper << 32)
	return res
}
