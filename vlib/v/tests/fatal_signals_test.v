// vtest build: !windows && !freestanding
module main

import os
import time

// fatal_signals_test.v: each signal that ends a program (SEGV, BUS, ABRT, ILL,
// FPE, TRAP) writes one line and the stack, from the frame at fault, and the
// program ends by that signal (https://github.com/cx-home/cx-private/issues/2324).
// The system's own report names the thread at fault
// (https://github.com/cx-home/cx-private/issues/2323). The faults are taken on a
// spawned thread, beside threads that wait.

const child_h = os.join_path(@DIR, 'fatal_signals', 'child.h')

const child_src = '
module main

import os
import time

#insert "${child_h}"

fn C.fatal_start(how &char)

fn idle() {
	for {
		time.sleep(20 * time.millisecond)
	}
}

fn worker(how string) {
	time.sleep(100 * time.millisecond)
	C.fatal_start(how.str)
}

fn main() {
	for _ in 0 .. 3 {
		spawn idle()
	}
	for _ in 0 .. os.args[2].int() {
		spawn worker(os.args[1])
	}
	time.sleep(8 * time.second)
	println("WENT ON")
}
'

struct Run {
	died     bool
	signaled bool
	code     int
	out      string
	err      string
}

fn tmp_dir() string {
	return os.join_path(os.vtmp_dir(), 'fatal_signals_${os.getpid()}')
}

fn child_exe() string {
	exe := os.join_path(tmp_dir(), 'fatalchild${os.getpid()}')
	if os.exists(exe) {
		return exe
	}
	os.mkdir_all(tmp_dir()) or { panic(err) }
	src := os.join_path(tmp_dir(), 'child.v')
	os.write_file(src, child_src) or { panic(err) }
	b := os.execute('${os.quoted_path(@VEXE)} -cc cc -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert b.exit_code == 0, b.output
	return exe
}

fn testsuite_end() {
	os.rmdir_all(tmp_dir()) or {}
}

fn run_child(how string, workers int) Run {
	mut p := os.new_process(child_exe())
	p.set_args([how, workers.str()])
	p.set_redirect_stdio()
	t0 := time.now()
	p.run()
	for p.is_alive() && time.since(t0) < 7 * time.second {
		time.sleep(20 * time.millisecond)
	}
	died := !p.is_alive()
	signaled := died && p.status == .aborted
	code := p.code
	if !died {
		p.signal_kill()
		p.wait()
	}
	r := Run{died, signaled, code, p.stdout_slurp(), p.stderr_slurp()}
	p.close()
	return r
}

// addresses reads each 0x… of `s`
fn addresses(s string) []u64 {
	mut a := []u64{}
	for part in s.split('0x')[1..] {
		mut n := 0
		for n < part.len && part[n].is_hex_digit() {
			n++
		}
		a << ('0x' + part[..n]).u64()
	}
	return a
}

fn near(a []u64, f u64) bool {
	return a.any(it >= f && it < f + 1024)
}

fn check(how string, workers int, signal int, name string) {
	r := run_child(how, workers)
	assert r.died, '${how}: alive after 7 s; ${r.err}'
	assert r.signaled && r.code == 128 + signal, '${how}: ended with ${r.code} (signaled=${r.signaled}); ${r.err}'
	line := 'signal ${signal}: ${name}\n'
	assert r.err.count(line) == 1, '${how}: the line is not there once; ${r.err}'
	fns := addresses(r.err.all_after('innermost ').all_before('\n'))
	trace := r.err.all_after(line)
	assert trace.starts_with('at pc 0x'), '${how}: ${r.err}'
	frames := addresses(trace.all_after('\n'))
	assert near(frames, fns[0]), '${how}: the function at fault is not in the trace; ${r.err}'
	assert near(frames, fns[1]), '${how}: its caller is not in the trace; ${r.err}'
}

fn test_segv() {
	check('segv', 1, 11, 'segmentation fault')
}

fn test_bus() {
	check('bus', 1, int(C.SIGBUS), 'bus error')
}

fn test_abrt() {
	check('abrt', 1, 6, 'aborted')
}

fn test_ill() {
	check('ill', 1, 4, 'illegal instruction')
}

fn test_fpe() {
	check('fpe', 1, 8, 'arithmetic fault')
}

fn test_trap() {
	check('trap', 1, 5, 'trap')
}

// the second fault must not end the process while the first is written
fn test_two_threads_at_fault() {
	for _ in 0 .. 10 {
		check('segv', 2, 11, 'segmentation fault')
	}
}

fn test_the_report_of_macos_names_the_thread_at_fault() {
	$if macos {
		run_child('segv', 1)
		dir := os.join_path(os.home_dir(), 'Library', 'Logs', 'DiagnosticReports')
		name := os.file_name(child_exe())
		t0 := time.now()
		for time.since(t0) < 60 * time.second {
			for f in os.ls(dir) or { [] } {
				if !f.starts_with(name) || !f.ends_with('.ips') {
					continue
				}
				text := os.read_file(os.join_path(dir, f)) or { continue }
				if !text.contains('"triggered"') {
					continue
				}
				at := text.all_after('"triggered"').all_after('"frames"').all_before(']')
				assert at.contains('fatal_innermost'), at
				return
			}
			time.sleep(500 * time.millisecond)
		}
		eprintln('SKIP: the system wrote no report in 60 s')
	}
}
