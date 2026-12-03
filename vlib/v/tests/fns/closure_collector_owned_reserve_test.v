// cx-home/v#105 slice C: the closure range of -d vgc_closure_owned reserves
// 16 GB of address space (PROT_NONE) on a 64-bit target. Under an address-space
// limit (ulimit -v, RLIMIT_AS) that reserve fails, and a program that runs today
// with pinned contexts must not panic for it: the reserve halves on failure,
// down to 64 MB, before it gives up. 'the closure range is full' stays for real
// exhaustion of the range that was reserved.
//
// A child making owned closures runs under `ulimit -v` 8 GB and 4 GB. Where the
// limit is not enforced (macOS ignores RLIMIT_AS) the child says so and the
// test reads nothing.
import os

const child_src = '
#include <sys/mman.h>
fn C.mmap(voidptr, usize, int, int, int, i64) voidptr
fn C.munmap(voidptr, usize) int

type IntF = fn () int

fn make(n int) IntF {
	a := []int{len: 64, init: n}
	return fn [a] () int {
		return a[0] + a.len
	}
}

fn main() {
	// is the limit enforced: a 32 GB PROT_NONE reserve must fail under it
	big := usize(u64(1) << 35)
	p := C.mmap(unsafe { nil }, big, C.PROT_NONE, C.MAP_ANONYMOUS | C.MAP_PRIVATE, -1, 0)
	if p != C.MAP_FAILED {
		C.munmap(p, big)
		println("NOT ENFORCED")
		return
	}
	mut fs := []IntF{}
	mut sum := 0
	for i in 0 .. 20000 {
		f := make(i)
		if i % 20 == 0 {
			fs << f
		}
		sum += f()
	}
	gc_collect()
	for i, f in fs {
		if f() != i * 20 + 64 {
			println("WRONG \${i}")
			return
		}
	}
	println("OK \${fs.len} \${sum}")
}
'

fn test_owned_closures_run_under_an_address_space_limit() {
	$if !linux && !macos {
		return
	}
	$if windows {
		return
	}
	if sizeof(usize) != 8 {
		return
	}
	dir := os.join_path(os.vtmp_dir(), 'v105_reserve_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	src := os.join_path(dir, 'child.v')
	exe := os.join_path(dir, 'child')
	os.write_file(src, child_src) or { panic(err) }
	vexe := @VEXE
	c :=
		os.execute('${os.quoted_path(vexe)} -gc vgc -d vgc_closure_owned -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert c.exit_code == 0, c.output
	for gb in [8, 4] {
		kb := gb * 1024 * 1024
		r := os.execute('sh -c "ulimit -v ${kb} && exec ${os.quoted_path(exe)}"')
		println('ulimit -v ${gb} GB: rc ${r.exit_code} ${r.output.trim_space()}')
		if r.output.contains('NOT ENFORCED') || r.output.contains('cannot modify limit') {
			println('SKIP: the address-space limit is not enforced here')
			return
		}
		assert r.exit_code == 0, r.output
		assert !r.output.contains('cannot reserve the closure range'), r.output
		assert r.output.starts_with('OK 1000 '), r.output
	}
}
