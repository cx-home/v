module seed

import time

// process_id returns the id of the running process.
fn process_id() u64 {
	$if windows {
		return u64(C.GetCurrentProcessId())
	} $else {
		return u64(C.getpid())
	}
}

// mix64 is the splitmix64 finalizer: a one to one mapping of the 64-bit values.
@[ignore_overflow; inline]
fn mix64(x u64) u64 {
	mut z := x
	z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9
	z = (z ^ (z >> 27)) * 0x94d049bb133111eb
	return z ^ (z >> 31)
}

// time_seed_array returns the required number of u32s generated from system time
// and from the id of the process.
// The state has 64 bits. It is made from the wall clock, the monotonic clock and the
// process id, so two processes that start in the same clock tick get different seeds:
// on macOS and Windows `time.sys_mono_now()` counts from the start of the process, and
// alone it gives only a few different values at startup.
// Each mixing step is one to one, so two processes that read the same clocks still get
// different states, and the first two u32s differ for different states.
@[ignore_overflow]
pub fn time_seed_array(count int) []u32 {
	mut state := mix64(u64(time.utc().unix_nano()))
	state = mix64(state ^ time.sys_mono_now())
	state = mix64(state ^ process_id())
	mut seed_data := []u32{cap: count}
	mut i := 0
	for i < count {
		state += 0x9e3779b97f4a7c15
		z := mix64(state)
		seed_data << u32(z)
		i++
		if i < count {
			seed_data << u32(z >> 32)
			i++
		}
	}
	return seed_data
}
