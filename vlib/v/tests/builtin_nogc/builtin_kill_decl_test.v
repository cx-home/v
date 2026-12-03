// vtest build: !windows
// builtin's SIGSEGV handler ends the process with kill(getpid(), sig)
// (cx-private#2036). kill() is declared in <signal.h>, which only a vgc build
// pulled in (through its own headers); a -gc none build of any program (and a
// -gc boehm one) failed in C with "call to undeclared function 'kill'".
import os

const vexe = @VEXE

const tdir = os.join_path(os.vtmp_dir(), 'builtin_kill_decl_${os.getpid()}')

fn testsuite_begin() {
	os.mkdir_all(tdir) or {}
	os.write_file(os.join_path(tdir, 'prog.v'), "println('hello')\n") or { panic(err) }
}

fn testsuite_end() {
	os.rmdir_all(tdir) or {}
}

fn build_and_run(gc string) {
	src := os.join_path(tdir, 'prog.v')
	exe := os.join_path(tdir, 'prog_${gc}')
	res :=
		os.execute('${os.quoted_path(vexe)} -gc ${gc} -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert res.exit_code == 0, res.output
	run := os.execute(os.quoted_path(exe))
	assert run.exit_code == 0
	assert run.output.trim_space() == 'hello'
}

fn test_a_gc_none_build_of_a_program_compiles() {
	build_and_run('none')
}
