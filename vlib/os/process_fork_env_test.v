// vtest build: !windows
import os
import time

// A child gets the arguments and the environment its parent set, also when many
// threads of the parent allocate and start children at once. The lists that execve
// takes were once built after the fork, in the child; a collection there emptied
// them, and the program ran with no environment and said nothing about it, or the
// child never left the collection and the program never started.

const starters = 48
const children_each = 40
const padding = 1500
const limit = 120 * time.second

// Watched holds the running child of each thread, for the watch below.
struct Watched {
mut:
	pids [starters]int
	done bool
}

// watch ends the children that are still there at the limit, so a child that never
// starts its program is a failure here and not a process left behind.
fn watch(mut w Watched) {
	end := time.now().add(limit)
	for time.now() < end {
		if w.done {
			return
		}
		time.sleep(100 * time.millisecond)
	}
	for !w.done {
		for pid in w.pids {
			if pid > 0 {
				C.kill(pid, C.SIGKILL)
			}
		}
		time.sleep(100 * time.millisecond)
	}
}

fn start_children(id int, mut w Watched) []string {
	mut lost := []string{}
	mut keep := []string{}
	for k in 0 .. children_each {
		for j in 0 .. 2000 {
			keep << 'g${id}_${k}_${j}'
		}
		if keep.len > 20000 {
			keep = []string{}
		}
		want := 'v_${id}_${k}'
		mut env := map[string]string{}
		for j in 0 .. padding {
			env['PAD_${j}'] = 'p'
		}
		env['FORK_ENV_WANT'] = want
		mut p := os.new_process('/bin/sh')
		p.set_args(['-c', 'echo "\$1 \$FORK_ENV_WANT"', 'sh', want])
		p.set_environment(env)
		p.set_redirect_stdio()
		p.run()
		w.pids[id] = p.pid
		out := p.stdout_slurp()
		errs := p.stderr_slurp()
		w.pids[id] = 0
		p.wait()
		code := p.code
		p.close()
		if code != 0 || out.trim_space() != '${want} ${want}' {
			lost << 'thread ${id} child ${k}: exit ${code}, stdout "${out.trim_space()}", stderr "${errs.trim_space()}"'
		}
	}
	return lost
}

fn test_every_child_gets_its_arguments_and_environment() {
	mut w := &Watched{}
	watcher := spawn watch(mut w)
	mut threads := []thread []string{}
	for id in 0 .. starters {
		threads << spawn start_children(id, mut w)
	}
	mut lost := []string{}
	for l in threads.wait() {
		lost << l
	}
	w.done = true
	watcher.wait()
	for line in lost#[..5] {
		eprintln(line)
	}
	assert lost.len == 0, '${lost.len} of ${starters * children_each} children lost what their parent set'
}
