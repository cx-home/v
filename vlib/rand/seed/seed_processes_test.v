import os
import rand
import sync

// Processes that start at the same moment must not seed the default generator
// with one value: every start of a program that prints `rand.ulid()` prints
// its own name, and its own random part (the last 16 characters).
// https://github.com/cx-home/v/issues/161
const starts = (os.getenv_opt('VTEST_SEED_STARTS') or { '40000' }).int()
const at_a_time = 8

const vexe = @VEXE
const tfolder = os.join_path(os.vtmp_dir(), 'seed_processes_test_${os.getpid()}')

fn testsuite_begin() {
	os.rmdir_all(tfolder) or {}
	os.mkdir_all(tfolder)!
}

fn testsuite_end() {
	os.rmdir_all(tfolder) or {}
}

struct Names {
mut:
	mu    sync.Mutex
	names []string
	fails []string
}

fn start_many(exe string, n int, mut res Names) {
	mut mine := []string{cap: n}
	mut fails := []string{}
	for _ in 0 .. n {
		mut p := os.new_process(exe)
		p.set_redirect_stdio()
		p.run()
		out := p.stdout_slurp().trim_space()
		p.wait()
		if p.code != 0 || out.len != 26 {
			fails << 'code ${p.code}, output `${out}`'
		} else {
			mine << out
		}
		p.close()
	}
	res.mu.lock()
	res.names << mine
	res.fails << fails
	res.mu.unlock()
}

fn test_processes_that_start_together_print_different_ulids() {
	src := os.join_path(tfolder, 'u.v')
	mut exe := os.join_path(tfolder, 'u')
	$if windows {
		exe += '.exe'
	}
	os.write_file(src, 'import rand\n\nfn main() {\n\tprintln(rand.ulid())\n}\n')!
	build := os.execute('${os.quoted_path(vexe)} -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert build.exit_code == 0, build.output

	mut res := &Names{}
	res.mu.init()
	each := starts / at_a_time
	mut threads := []thread{}
	for _ in 0 .. at_a_time {
		threads << spawn start_many(exe, each, mut res)
	}
	threads.wait()
	assert res.fails.len == 0, res.fails#[..3].str()
	total := each * at_a_time
	assert res.names.len == total

	mut seen_names := map[string]int{}
	mut seen_parts := map[string]int{}
	for name in res.names {
		seen_names[name]++
		seen_parts[name[10..]]++
	}
	mut shared_names := 0
	for _, n in seen_names {
		if n > 1 {
			shared_names += n
		}
	}
	println('starts ${total}, ${at_a_time} at a time: different names ${seen_names.len}, starts that share a name ${shared_names}, different random parts ${seen_parts.len}')
	assert shared_names == 0
	assert seen_parts.len == total
	// the same holds inside one process
	assert rand.ulid() != rand.ulid()
}
