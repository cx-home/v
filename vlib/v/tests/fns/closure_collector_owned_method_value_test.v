// cx-home/v#105 slice H: method values (`obj.method`, value and pointer
// receiver) are capturing closures too. Under a churn of 1,000 live in a ring
// and 8,000,000 made, the owned build (the default switch) must answer right
// and use no more memory than a -d vgc_closure_pinned build of the same
// program: RSS owned <= RSS pinned. The owned closure range is printed with
// R3's 8,192 KB line; a range over it is a follow-up with these numbers
// (design issuecomment-7364848697 section 5), not this test's bar.
import os

const child_src = '
fn C.getrusage(who int, usage voidptr) int

@[heap]
struct Obj {
	x int
	a u64
	b u64
	c u64
}

fn (o Obj) val(j int) int {
	return o.x + j + int(o.c)
}

fn (o &Obj) ptr(j int) int {
	return o.x + 2 * j + int(o.a)
}

type IntFn = fn (int) int

fn main() {
	live := 1000
	total := 8_000_000
	mut ring := []IntFn{len: live}
	mut want := []int{len: live}
	o0 := &Obj{}
	for k in 0 .. live {
		ring[k] = o0.ptr
		want[k] = 2
	}
	mut bad := 0
	for i in 0 .. total {
		k := i % live
		o := &Obj{
			x: i
			a: u64(i & 7)
			c: u64(i & 3)
		}
		if i & 1 == 0 {
			ring[k] = o.val
			want[k] = i + 1 + (i & 3)
		} else {
			ring[k] = o.ptr
			want[k] = i + 2 + (i & 7)
		}
		if i & 1023 == 0 {
			k2 := int((i64(i % live) * 7919) % live)
			if ring[k2](1) != want[k2] {
				bad++
			}
		}
	}
	for k in 0 .. live {
		if ring[k](1) != want[k] {
			bad++
		}
	}
	gc_collect()
	mut ru := [18]i64{}
	C.getrusage(0, &ru[0])
	// ru_maxrss: bytes on macOS, KB on Linux
	mut rss_kb := ru[4]
	$if macos {
		rss_kb = rss_kb / 1024
	}
	println("RESULT range_kb \${vgc_closure_region_bytes() >> 10} rss_kb \${rss_kb} bad \${bad}")
}
'

struct Read {
	range_kb i64
	rss_kb   i64
	bad      int
}

fn run_child(dir string, name string, flags string) Read {
	src := os.join_path(dir, 'h.v')
	exe := os.join_path(dir, name)
	os.write_file(src, child_src) or { panic(err) }
	c := os.execute('${os.quoted_path(@VEXE)} -gc vgc ${flags} -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert c.exit_code == 0, c.output
	r := os.execute(os.quoted_path(exe))
	assert r.exit_code == 0, r.output
	line := r.output.split_into_lines().filter(it.starts_with('RESULT'))
	assert line.len == 1, r.output
	f := line[0].split(' ')
	return Read{
		range_kb: f[2].i64()
		rss_kb:   f[4].i64()
		bad:      f[6].int()
	}
}

fn test_method_value_churn_owned_vs_pinned() {
	$if windows {
		return
	}
	dir := os.join_path(os.vtmp_dir(), 'v105_h_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	owned := run_child(dir, 'owned', '-d vgc_closure_owned')
	pinned := run_child(dir, 'pinned', '-d vgc_closure_pinned')
	println('method values 1,000 live / 8,000,000 made: owned range ${owned.range_kb} KB (R3 line 8,192 KB), RSS ${owned.rss_kb} KB, bad ${owned.bad}; pinned RSS ${pinned.rss_kb} KB, bad ${pinned.bad}')
	assert owned.bad == 0
	assert pinned.bad == 0
	assert owned.rss_kb <= pinned.rss_kb, 'owned RSS ${owned.rss_kb} KB over the pinned build ${pinned.rss_kb} KB'
}
