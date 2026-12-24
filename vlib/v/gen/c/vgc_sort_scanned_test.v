// vgc_sort_scanned_test.v — https://github.com/cx-home/v/issues/145: v_stable_sort merges
// through a block of the C library, which vgc does not scan. Under vgc a `.sort()` of elements
// that hold pointers calls v_stable_sort_vgc (a scanned block, the concurrent mark's barrier);
// numbers keep v_stable_sort, and so does every element under another collector.
import os

const src = "fn main() {
	mut s := ['b', 'a']
	s.sort(a < b)
	mut n := [2, 1]
	n.sort(a < b)
	println('\${s} \${n}')
}
"

fn main_body(gc string) string {
	base := os.join_path(os.vtmp_dir(), 'vgc_sort_scanned_${os.getpid()}')
	os.write_file(base + '.v', src) or { panic(err) }
	defer {
		os.rm(base + '.v') or {}
		os.rm(base + '.c') or {}
	}
	r := os.execute('${os.quoted_path(@VEXE)} -gc ${gc} -o ${os.quoted_path(base + '.c')} ${os.quoted_path(
		base + '.v')}')
	assert r.exit_code == 0, r.output
	c := os.read_file(base + '.c') or { panic(err) }
	return c.all_after_last('void main__main(void) {').all_before('\n}')
}

fn test_a_sort_of_pointers_runs_over_a_scanned_block() {
	e := main_body('e')
	assert e.count('v_stable_sort_vgc(') == 1, e
	assert e.count('v_stable_sort(') == 1, e
	none_ := main_body('none')
	assert none_.count('v_stable_sort_vgc(') == 0, none_
	assert none_.count('v_stable_sort(') == 2, none_
}
