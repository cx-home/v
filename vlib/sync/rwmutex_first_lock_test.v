// Test that a *value typed*, zero valued sync.RwMutex can be first-locked by
// several threads at the same instant (https://github.com/cx-home/v/issues/127).
//
// Background: RwMutex makes its pthread lock on the first lock()/rlock()
// (lazy_init). The flag that said "made" was stored BEFORE pthread_rwlock_init
// ran, so a second thread arriving in between skipped the init and locked a
// zeroed pthread_rwlock_t: EINVAL and a panic on macOS; on Linux/glibc a zeroed
// lock is a valid one, and the first thread's init then overwrote a held lock.
//
// The checks run in a child program, since a panic ends the process:
//   locks  - N threads first-lock R fresh zero value locks, each adds one to a
//            plain int under the lock; no panic and no lost add
//   try    - try_wlock()/try_rlock() make a zero value lock too
//   once   - N threads call do_with_param on R fresh value typed sync.Once;
//            the function runs once each
import os

const vexe = os.getenv('VEXE')

const first_lock_program = '
import os
import sync
import sync.stdatomic

struct Lk {
mut:
	mu sync.RwMutex
	n  int
}

struct On {
mut:
	once sync.Once
	n    u64
}

struct Sh {
mut:
	round u64
	done  u64
	locks []&Lk
	onces []&On
}

fn once_add(p voidptr) {
	mut o := unsafe { &On(p) }
	stdatomic.add_u64(&o.n, 1)
}

fn worker(mut sh Sh, rounds int, mode string) {
	for r in 0 .. rounds {
		for stdatomic.load_u64(&sh.round) != u64(r + 1) {
		}
		if mode == "once" {
			mut o := sh.onces[r]
			o.once.do_with_param(once_add, o)
		} else {
			mut l := sh.locks[r]
			l.mu.lock()
			l.n++
			l.mu.unlock()
		}
		stdatomic.add_u64(&sh.done, 1)
	}
}

fn main() {
	mode := os.args[1]
	threads := os.args[2].int()
	rounds := os.args[3].int()
	if mode == "try" {
		mut a := &Lk{}
		w := a.mu.try_wlock()
		if w {
			a.mu.unlock()
		}
		mut b := &Lk{}
		r := b.mu.try_rlock()
		if r {
			b.mu.runlock()
		}
		println("try_wlock=\${w} try_rlock=\${r}")
		return
	}
	mut sh := &Sh{}
	for _ in 0 .. rounds {
		sh.locks << &Lk{}
		sh.onces << &On{}
	}
	mut ths := []thread{}
	for _ in 0 .. threads {
		ths << spawn worker(mut sh, rounds, mode)
	}
	for r in 0 .. rounds {
		stdatomic.store_u64(&sh.round, u64(r + 1))
		for stdatomic.load_u64(&sh.done) != u64(threads) * u64(r + 1) {
		}
	}
	ths.wait()
	mut bad := 0
	for i in 0 .. rounds {
		if mode == "once" {
			if sh.onces[i].n != 1 {
				bad++
			}
		} else if sh.locks[i].n != threads {
			bad++
		}
	}
	println("mode=\${mode} threads=\${threads} rounds=\${rounds} bad=\${bad}")
}
'

fn build_program() !string {
	assert vexe != '', 'VEXE should be set'
	tdir := os.join_path(os.vtmp_dir(), 'rwmutex_first_lock_${os.getpid()}')
	os.mkdir_all(tdir)!
	program := os.join_path(tdir, 'first_lock_program.v')
	exe := os.join_path(tdir, 'first_lock_program.exe')
	if !os.exists(exe) {
		os.write_file(program, first_lock_program)!
		res :=
			os.execute('${os.quoted_path(vexe)} -o ${os.quoted_path(exe)} ${os.quoted_path(program)}')
		assert res.exit_code == 0, 'the child program should compile, output:\n${res.output}'
	}
	return exe
}

fn run_mode(mode string, threads int, rounds int) os.Result {
	exe := build_program() or { panic(err) }
	return os.execute('${os.quoted_path(exe)} ${mode} ${threads} ${rounds}')
}

fn test_two_threads_first_lock_a_zero_value_rwmutex() {
	res := run_mode('locks', 2, 2000)
	assert res.exit_code == 0, 'two threads first-locking a zero value sync.RwMutex must both get a made lock, output:\n${res.output}'
	assert res.output.contains('mode=locks threads=2 rounds=2000 bad=0'), 'no add under the lock may be lost, output:\n${res.output}'
}

fn test_eight_threads_first_lock_a_zero_value_rwmutex() {
	res := run_mode('locks', 8, 2000)
	assert res.exit_code == 0, 'eight threads first-locking a zero value sync.RwMutex must all get a made lock, output:\n${res.output}'
	assert res.output.contains('mode=locks threads=8 rounds=2000 bad=0'), 'no add under the lock may be lost, output:\n${res.output}'
}

fn test_try_lock_makes_a_zero_value_rwmutex() {
	res := run_mode('try', 1, 1)
	assert res.exit_code == 0, 'try_wlock()/try_rlock() on a zero value sync.RwMutex must make the lock, output:\n${res.output}'
	assert res.output.contains('try_wlock=true try_rlock=true'), 'a free zero value lock is taken by a try, output:\n${res.output}'
}

fn test_eight_threads_first_use_a_zero_value_once() {
	res := run_mode('once', 8, 2000)
	assert res.exit_code == 0, 'eight threads calling do_with_param on a value typed sync.Once must not panic, output:\n${res.output}'
	assert res.output.contains('mode=once threads=8 rounds=2000 bad=0'), 'the function runs once for each Once, output:\n${res.output}'
}

fn test_cleanup() {
	os.rmdir_all(os.join_path(os.vtmp_dir(), 'rwmutex_first_lock_${os.getpid()}')) or {}
}
