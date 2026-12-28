// vtest build: !windows && !freestanding
module main

import os
import time

// fatal_signals_test.v: each signal that ends a program (SEGV, BUS, ABRT, ILL,
// FPE, TRAP) writes one line and the stack, from the frame at fault, and the
// program ends by that signal (https://github.com/cx-home/cx-private/issues/2324).
// The system's own report names the thread at fault
// (https://github.com/cx-home/cx-private/issues/2323). The faults are taken on a
// spawned thread, beside threads that wait. With fatal_report_set the same text,
// after a header, goes to one new file in a folder
// (https://github.com/cx-home/cx-private/issues/2136).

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
	if os.args[1] == "warm" {
		return
	}
	dir := os.getenv("FATAL_REPORT_DIR")
	if dir != "" {
		fatal_report_set(dir, "fatalchild", "test header 2136\\n")
	}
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

fn C.kill(pid int, sig int) int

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
	// the first start of a new program can take seconds (Rosetta translates an
	// x86-64 program then): it is not one of the timed runs
	w := os.execute('${os.quoted_path(exe)} warm 0')
	assert w.exit_code == 0, w.output
	return exe
}

fn testsuite_end() {
	os.rmdir_all(tmp_dir()) or {}
}

fn run_child(how string, workers int) Run {
	return run_child_in(how, workers, '')
}

// run_child_in runs the child with its report folder `dir` ('' = no report)
fn run_child_in(how string, workers int, dir string) Run {
	return run_child_send(how, workers, dir, 0)
}

// run_child_send: the test itself sends the child `send` 200 ms after its first line (0 = none)
fn run_child_send(how string, workers int, dir string, send int) Run {
	mut p := os.new_process(child_exe())
	p.set_args([how, workers.str()])
	mut env := os.environ()
	env.delete('FATAL_REPORT_DIR')
	if dir != '' {
		env['FATAL_REPORT_DIR'] = dir
	}
	p.set_environment(env)
	p.set_redirect_stdio()
	t0 := time.now()
	p.run()
	if send > 0 {
		// the child's first line says its worker runs: on a loaded box a fixed wait
		// sent the signal before the handler was there (ended by 11, no line)
		for !p.is_pending(.stderr) && p.is_alive() && time.since(t0) < 5 * time.second {
			time.sleep(10 * time.millisecond)
		}
		time.sleep(200 * time.millisecond)
		C.kill(p.pid, send)
	}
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
	assert !r.err.contains('crash report:'), '${how}: a report with no folder set; ${r.err}'
	assert r.died, '${how}: alive after 7 s; ${r.err}'
	assert r.signaled && r.code == 128 + signal, '${how}: ended with ${r.code} (signaled=${r.signaled}); ${r.err}'
	assert !r.err.contains('backtrace timed out'), '${how}: ended by the watchdog, not by its signal; ${r.err}'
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

// a SEGV or BUS sent to the thread (pthread_kill, raise, kill) ends the process
// by that signal too; on macOS it carries the si_code of a fault, and the handler
// returned to an instruction that does not fault: the program ran on until the
// 3 s watchdog (https://github.com/cx-home/cx-private/issues/2394)
fn test_sent_segv() {
	check('sentsegv', 1, 11, 'segmentation fault')
}

fn test_sent_bus() {
	check('sentbus', 1, int(C.SIGBUS), 'bus error')
}

// macOS x86-64 gives a sent ILL and FPE the si_code of a fault as well
// (https://github.com/cx-home/cx-private/issues/2394 slice S3; test_fpe sends its FPE)
// Linux x86-64 under Rosetta (an amd64 container in a Linux VM on an Apple
// silicon Mac) does the same to a sent SEGV, ILL, FPE and TRAP: si_code 1 in 12
// of 12 sends, where a Linux kernel gives SI_TKILL. It also loses a SEGV or TRAP
// sent from inside its own handler (8 of 8). The handler there proves a fault by
// its trap number and ends inside the handler. No function is skipped on that
// leg (https://github.com/cx-home/cx-private/issues/2412).
fn test_sent_ill() {
	check('sentill', 1, 4, 'illegal instruction')
}

// made by an instruction: the line names the address, and the program ends by
// its signal (https://github.com/cx-home/cx-private/issues/2394: a fault is
// "made" only when the re-fault is proven)
fn check_made(how string, signal int, name string) {
	r := run_child(how, 1)
	assert r.died && r.signaled && r.code == 128 + signal, '${how}: ended with ${r.code} (signaled=${r.signaled}); ${r.err}'
	line := 'signal ${signal}: ${name}\n'
	assert r.err.count(line) == 1, '${how}: ${r.err}'
	assert r.err.all_after(line).all_before('\n').contains(' address 0x'), '${how}: no address: taken for sent; ${r.err}'
	assert !r.err.contains('backtrace timed out'), '${how}: ${r.err}'
}

fn test_segv_at_0() {
	check_made('segv0', 11, 'segmentation fault')
}

fn test_jump_to_0() {
	check_made('jump0', 11, 'segmentation fault')
}

fn test_write_to_a_read_only_page() {
	$if macos {
		check_made('robus', int(C.SIGBUS), 'bus error')
	} $else {
		check_made('robus', 11, 'segmentation fault') // linux: SEGV_ACCERR
	}
}

// x86-64: an undefined instruction and a divide by 0 are made by an instruction
fn test_made_ill_and_divide_name_the_address() {
	check_made('ill', 4, 'illegal instruction')
	$if amd64 {
		check_made('div0', 8, 'arithmetic fault')
	}
}

fn test_made_segv_and_bus_name_the_address() {
	check_made('segv', 11, 'segmentation fault')
	check_made('bus', int(C.SIGBUS), 'bus error')
}

// sent_runs: `runs` children, each sent its signal while a thread runs user code
// and faults in fresh pages; every one ends by that signal at once, none by the
// 3 s watchdog (https://github.com/cx-home/cx-private/issues/2394)
fn sent_runs(how string, send int, signal int, name string, runs int) {
	mut bad := []string{}
	for i in 0 .. runs {
		r := run_child_send(how, 1, '', send)
		ok := r.died && r.signaled && r.code == 128 + signal
			&& r.err.count('signal ${signal}: ${name}\n') == 1 && !r.err.contains('backtrace timed out')
		if !ok {
			bad << 'run ${i + 1}: code ${r.code}${if r.err.contains('backtrace timed out') { ' by the watchdog' } else { '' }}'
		}
	}
	assert bad.len == 0, '${how}: ${bad.len} of ${runs} runs did not end by signal ${signal} at once: ${bad}'
}

fn test_sent_by_another_thread_segv() {
	sent_runs('xsentsegv', 0, 11, 'segmentation fault', 40)
}

fn test_sent_by_another_thread_bus() {
	sent_runs('xsentbus', 0, int(C.SIGBUS), 'bus error', 40)
}

fn test_sent_by_kill_segv() {
	sent_runs('ksentsegv', int(C.SIGSEGV), 11, 'segmentation fault', 40)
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
		r := run_child('segv', 1)
		// this run's report: the one that holds the thread its line names (the
		// reports of the other cases' children have the same name)
		tid := r.err.all_after(' thread ').all_before(' ')
		assert tid.len > 0 && tid.u64() > 0, r.err
		dir := os.join_path(os.home_dir(), 'Library', 'Logs', 'DiagnosticReports')
		name := os.file_name(child_exe())
		t0 := time.now()
		for time.since(t0) < 60 * time.second {
			for f in os.ls(dir) or { [] } {
				if !f.starts_with(name) || !f.ends_with('.ips') {
					continue
				}
				text := os.read_file(os.join_path(dir, f)) or { continue }
				if !text.contains('"triggered"') || !text.contains('"id":${tid}') {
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

// reports reads the files the child left in `dir`
fn reports(dir string) []string {
	return (os.ls(dir) or { [] }).filter(it.starts_with('fatalchild-') && it.ends_with('.crash'))
}

fn check_report(how string, signal int, name string) {
	dir := os.join_path(tmp_dir(), 'reports-${how}', 'a', 'b')
	os.rmdir_all(os.join_path(tmp_dir(), 'reports-${how}')) or {}
	r := run_child_in(how, 1, dir)
	assert r.signaled && r.code == 128 + signal, '${how}: ended with ${r.code}; ${r.err}'
	files := reports(dir)
	assert files.len == 1, '${how}: ${files.len} report files in ${dir}; ${r.err}'
	path := os.join_path(dir, files[0])
	assert r.err.contains('crash report: ${path}\n'), '${how}: stderr does not name the file; ${r.err}'
	st := os.stat(path) or { panic(err) }
	assert st.mode & 0o777 == 0o600, '${how}: mode ${st.mode & 0o777}'
	text := os.read_file(path) or { panic(err) }
	assert text.starts_with('test header 2136\nended '), '${how}: ${text}'
	line := 'signal ${signal}: ${name}\n'
	assert text.count(line) == 1, '${how}: the line is not in the file once; ${text}'
	fns := addresses(r.err.all_after('innermost ').all_before('\n'))
	trace := text.all_after(line)
	assert trace.starts_with('at pc 0x'), '${how}: ${text}'
	frames := addresses(trace.all_after('\n'))
	assert near(frames, fns[0]), '${how}: the function at fault is not in the file; ${text}'
	assert near(frames, fns[1]), '${how}: its caller is not in the file; ${text}'
	assert !text.contains('crash report:'), '${how}: ${text}'
}

fn test_report_file_segv() {
	check_report('segv', 11, 'segmentation fault')
}

fn test_report_file_abrt() {
	check_report('abrt', 6, 'aborted')
}

fn test_report_file_bus() {
	check_report('bus', int(C.SIGBUS), 'bus error')
}

// each crash its own file: a second one never writes over the first
fn test_report_files_never_overwritten() {
	dir := os.join_path(tmp_dir(), 'reports-many')
	os.rmdir_all(dir) or {}
	for _ in 0 .. 3 {
		run_child_in('segv', 1, dir)
	}
	assert reports(dir).len == 3, '${reports(dir)}'
}

// a folder that cannot be made: stderr says so, and the process still ends by the signal
fn test_report_not_written() {
	r := run_child_in('segv', 1, '/dev/null/no')
	assert r.signaled && r.code == 128 + 11, '${r.code}; ${r.err}'
	assert r.err.contains('crash report: not written ('), r.err
	assert r.err.count('signal 11: segmentation fault\n') == 1, r.err
}
