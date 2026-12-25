module os

#include <sys/resource.h>

#insert "@VEXEROOT/vlib/os/process_usage.h"

fn C.v_os_wait4_usage(pid i32, status &int, options i32, out &i64) i32

fn C.setpgid(pid i32, pgid i32) i32

// struct rlimit is { rlim_t rlim_cur; rlim_t rlim_max; }, rlim_t a 64-bit unsigned on
// every nix target V builds for; a [2]u64 has its layout (no C.rlimit struct here, so
// a module that declares its own C.rlimit is not shadowed).
fn C.setrlimit(resource i32, rlp voidptr) i32

fn env_value_from_entries(env []string, name string) ?string {
	prefix := '${name}='
	for entry in env {
		if entry.starts_with(prefix) {
			return entry[prefix.len..]
		}
	}
	return none
}

fn (p &Process) unix_resolve_filename() !string {
	if is_abs_path(p.filename) {
		return p.filename
	}
	if p.filename.contains(path_separator) {
		if p.work_folder != '' {
			return abs_path(p.filename)
		}
		return p.filename
	}
	path := env_value_from_entries(p.env, 'PATH') or { return error_failed_to_find_executable() }
	return find_abs_path_of_executable_in_path_env(p.filename, path)
}

// unix_exec_filename is unix_resolve_filename with its error as a text, '' for none.
fn (p &Process) unix_exec_filename() (string, string) {
	name := p.unix_resolve_filename() or { return '', err.msg() }
	return name, ''
}

fn (mut p Process) unix_spawn_process() int {
	// A pipe is created only for the streams that were selected for redirection
	// with p.set_redirect_pipe/p.set_redirect_stdio. The pairs stay at their
	// fixed slots, so an unselected stream keeps -1 in both of its ends, and is
	// simply left alone below - the child then inherits the parent's descriptor
	// for it.
	mut pipeset := [-1, -1, -1, -1, -1, -1]!
	if p.stdio_ctl[0] {
		dont_care := C.pipe(&pipeset[0]) // pipe read end 0 <- 1 pipe write end
		_ = dont_care // using `_` directly on the above `pipe` fails to avoid C compiler generate an `-Wunused-result` warning
	}
	if p.stdio_ctl[1] {
		dont_care := C.pipe(&pipeset[2]) // pipe read end 2 <- 3 pipe write end
		_ = dont_care
	}
	if p.stdio_ctl[2] {
		dont_care := C.pipe(&pipeset[4]) // pipe read end 4 <- 5 pipe write end
		_ = dont_care
	}
	// Everything the child hands to execve is made here, before the fork. The child
	// has one thread of a process that had many: an allocation there can start a
	// collection over the heap as the other threads left it, and the lists it was
	// building came out empty (the program then ran with no environment at all). So
	// between fork and execve the child allocates nothing.
	filename, resolve_error := p.unix_exec_filename()
	mut cargv := []&char{cap: p.args.len + 2}
	cargv << &char(filename.str)
	for arg in p.args {
		cargv << &char(arg.str)
	}
	cargv << &char(unsafe { nil })
	mut cenvs := []&char{cap: p.env.len + 1}
	for entry in p.env {
		cenvs << &char(entry.str)
	}
	cenvs << &char(unsafe { nil })
	pid := fork()
	if pid != 0 {
		// This is the parent process after the fork.
		// Note: pid contains the process ID of the child process
		if p.stdio_ctl[0] {
			p.stdio_fd[0] = pipeset[1] // store the write end of child's in
			fd_close(pipeset[0]) // close the child's end, the parent does not need it
		}
		if p.stdio_ctl[1] {
			p.stdio_fd[1] = pipeset[2] // store the read end of child's out
			fd_close(pipeset[3])
		}
		if p.stdio_ctl[2] {
			p.stdio_fd[2] = pipeset[4] // store the read end of child's err
			fd_close(pipeset[5])
		}
		return pid
	}
	//
	// Here, we are in the child process.
	// It still shares file descriptors with the parent process,
	// but it is otherwise independent and can do stuff *without*
	// affecting the parent process.
	//
	if p.use_pgroup {
		C.setpgid(0, 0)
	}
	// Redirect the selected child standard in/out/err to the pipes that were
	// created in the parent; for each of them, close the parent's end that the
	// child does not need, dup2 the child's end onto the standard descriptor,
	// then close the now duplicated fd. A stream with no pipe is not touched at
	// all, so the child keeps the descriptor it inherited from the parent.
	if p.stdio_ctl[0] {
		fd_close(pipeset[1])
		C.dup2(pipeset[0], 0)
		fd_close(pipeset[0])
	}
	if p.stdio_ctl[1] {
		fd_close(pipeset[2])
		C.dup2(pipeset[3], 1)
		fd_close(pipeset[3])
	}
	if p.stdio_ctl[2] {
		fd_close(pipeset[4])
		C.dup2(pipeset[5], 2)
		fd_close(pipeset[5])
	}
	// the child's own resource limits (set_rlimit), applied here so the parent's never change
	for rl in p.rlimits {
		lim := [rl.soft, rl.hard]!
		if C.setrlimit(i32(rl.resource), voidptr(&lim[0])) != 0 {
			eprintln('setrlimit(${rl.resource}, ${rl.soft}, ${rl.hard}): ${posix_get_error_msg(C.errno)}')
			exit(127)
		}
	}
	if resolve_error != '' {
		eprintln(resolve_error)
		exit(1)
	}
	if p.work_folder != '' {
		C.chdir(&char(p.work_folder.str))
	}
	C.execve(&char(filename.str), cargv.data, cenvs.data)
	// execve answers only when it failed
	eprintln(error_posix())
	exit(1)
	return 0
}

fn (mut p Process) unix_stop_process() {
	C.kill(p.pid, C.SIGSTOP)
}

fn (mut p Process) unix_resume_process() {
	C.kill(p.pid, C.SIGCONT)
}

fn (mut p Process) unix_term_process() {
	C.kill(p.pid, C.SIGTERM)
}

fn (mut p Process) unix_kill_process() {
	C.kill(p.pid, C.SIGKILL)
}

fn (mut p Process) unix_kill_pgroup() {
	C.kill(-p.pid, C.SIGKILL)
}

fn (mut p Process) unix_wait() {
	p.impl_check_pid_status(false, 0)
}

fn (mut p Process) unix_is_alive() bool {
	return p.impl_check_pid_status(true, C.WNOHANG)
}

fn (mut p Process) impl_check_pid_status(exit_early_on_ret0 bool, waitpid_options int) bool {
	mut cstatus := 0
	mut ret := -1
	mut usage := [3]i64{}
	$if !emscripten ? {
		// wait4, not waitpid: the reap hands over the child's usage (v#48)
		ret = C.v_os_wait4_usage(p.pid, &cstatus, waitpid_options, &usage[0])
	}
	if ret > 0 {
		p.user_ns = usage[0]
		p.sys_ns = usage[1]
		p.peak_rss = usage[2]
	}
	p.code = ret
	if ret == -1 {
		p.err = posix_get_error_msg(C.errno)
		return false
	}
	if exit_early_on_ret0 && ret == 0 {
		return true
	}
	mut pret, is_signaled := posix_wait4_to_exit_status(cstatus)
	if is_signaled {
		p.status = .aborted
		p.err = 'Terminated by signal ${pret:2d} (${sigint_to_signal_name(pret)})'
		pret += 128
	} else {
		p.status = .exited
	}
	p.code = pret
	return false
}

// these are here to make v_win.c/v.c generation work in all cases:
fn (mut p Process) win_spawn_process() int {
	return 0
}

fn (mut p Process) win_stop_process() {
}

fn (mut p Process) win_resume_process() {
}

fn (mut p Process) win_term_process() {
}

fn (mut p Process) win_kill_process() {
}

fn (mut p Process) win_kill_pgroup() {
}

fn (mut p Process) win_wait() {
}

fn (mut p Process) win_is_alive() bool {
	return false
}

fn (mut p Process) win_write_string(_idx int, _s string) {
}

fn (mut p Process) win_read_string(_idx int, _maxbytes int) (string, int) {
	return '', 0
}

fn (mut p Process) win_is_pending(_idx int) bool {
	return false
}

fn (mut p Process) win_slurp(_idx int) string {
	return ''
}
