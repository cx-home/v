// cx-home/v#106 slice T (from #105 slice H): method values (`obj.method`,
// value and pointer receiver) are capturing closures too. Under a churn of
// 1,000 live in a ring and 8,000,000 made, the owned build (the vgc default)
// must answer right and give its dead slots back: the closure range stays
// <= 8,192 KB and the RSS stays <= 65,536 KB over a churn-free baseline (the
// same program, 0 made). The -d vgc_closure_pinned build of the same program
// is printed beside it (owned <= pinned is a printed line, not the bar), and so
// is the closure runtime's live map entry count at the end of the churn.
// A range that is exactly a rung of the reclaim walk's 1.5x ladder (10,080 KB
// = 315 page pairs, 15,136 KB = 473, 22,720 KB = 710) is slice P's red (the
// walk policy), not a
// missed method-value site; a range in the 100,000s KB is a missed site.
import os

const child_h = '#define V106_LIVE_LEN(c) ((int)(((builtin__closure__Closure*)(c))->live.len))
'

const child_src = '
#include "@DIR/v106_live.h"

fn C.getrusage(who int, usage voidptr) int
fn C.V106_LIVE_LEN(c voidptr) int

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
	mut total := 8_000_000
	if arguments().len > 1 {
		total = arguments()[1].int()
	}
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
	live_n := C.V106_LIVE_LEN(&g_closure)
	println("RESULT range_kb \${vgc_closure_region_bytes() >> 10} rss_kb \${rss_kb} bad \${bad} live \${live_n}")
}
'

struct Read {
	range_kb i64
	rss_kb   i64
	bad      int
	live     int
}

fn build_child(dir string, name string, flags string) string {
	src := os.join_path(dir, 'h.v')
	exe := os.join_path(dir, name)
	os.write_file(os.join_path(dir, 'v106_live.h'), child_h) or { panic(err) }
	os.write_file(src, child_src) or { panic(err) }
	c :=
		os.execute('${os.quoted_path(@VEXE)} -gc vgc ${flags} -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert c.exit_code == 0, c.output
	return exe
}

fn run_child(exe string, total int) Read {
	r := os.execute('${os.quoted_path(exe)} ${total}')
	assert r.exit_code == 0, r.output
	line := r.output.split_into_lines().filter(it.starts_with('RESULT'))
	assert line.len == 1, r.output
	f := line[0].split(' ')
	return Read{
		range_kb: f[2].i64()
		rss_kb:   f[4].i64()
		bad:      f[6].int()
		live:     f[8].int()
	}
}

fn test_method_value_churn_owned_bar() {
	$if windows {
		return
	}
	dir := os.join_path(os.vtmp_dir(), 'v106_t_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	// the children are built as this test is: -prod with -prod
	child_prod := $if prod { '-prod' } $else { '' }
	owned_exe := build_child(dir, 'owned', child_prod)
	pinned_exe := build_child(dir, 'pinned', '${child_prod} -d vgc_closure_pinned')
	base := run_child(owned_exe, 0)
	owned := run_child(owned_exe, 8_000_000)
	pinned := run_child(pinned_exe, 8_000_000)
	over := owned.rss_kb - base.rss_kb
	println('method values 1,000 live / 8,000,000 made: owned range ${owned.range_kb} KB (bar 8,192), RSS ${owned.rss_kb} KB - baseline ${base.rss_kb} KB = ${over} KB (bar 65,536), bad ${owned.bad}, live map ${owned.live} entries (baseline ${base.live}); pinned RSS ${pinned.rss_kb} KB, bad ${pinned.bad}; owned <= pinned: ${owned.rss_kb <= pinned.rss_kb}')
	if owned.range_kb in [i64(10_080), 15_136, 22_720] {
		println('owned range ${owned.range_kb} KB is a rung of the reclaim walk ladder: slice P (cx-home/v#106 v106-policy)')
	}
	assert base.bad == 0
	assert owned.bad == 0
	assert pinned.bad == 0
	assert owned.range_kb <= 8_192, 'owned closure range ${owned.range_kb} KB over 8,192 KB'
	assert over <= 65_536, 'owned RSS ${owned.rss_kb} KB is ${over} KB over the churn-free baseline ${base.rss_kb} KB (bar 65,536)'
}
