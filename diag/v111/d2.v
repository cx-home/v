// D2 (cx-home/v#111): D1, plus WHERE a waiter that has not returned 1 s after close() is:
// every thread's /proc state, syscall line and wchan, and a gdb backtrace of all threads
// (gdb if installed; PR_SET_PTRACER_ANY lets the child attach).
// D1 (cx-home/v#111): why does a waiter not return within 0.5 s after close()?
// Per round: when the waiter thread started (ms after spawn), when its accept
// returned (ms after close), up to 5 s; stale = it took a connection.
// D1_GATE=1: close only after the waiter has started (+5 ms), as the test intends.
import net
import os
import sync
import time

fn C.prctl(int, u64, u64, u64, u64) int
fn C.getpid() int

fn dump_threads(r int) {
	pid := C.getpid()
	for t in os.ls('/proc/${pid}/task') or { []string{} } {
		b := '/proc/${pid}/task/${t}'
		comm := (os.read_file('${b}/comm') or { '' }).trim_space()
		st := (os.read_file('${b}/stat') or { '' }).all_after(') ').before(' ')
		sc := (os.read_file('${b}/syscall') or { '?' }).trim_space()
		wc := (os.read_file('${b}/wchan') or { '?' }).trim_space()
		println('D2 round=${r} tid=${t} comm=${comm} state=${st} wchan=${wc} syscall=${sc}')
	}
	if os.exists_in_system_path('gdb') {
		res := os.execute('gdb -p ${pid} -batch -ex "thread apply all bt 25" 2>&1')
		for l in res.output.split_into_lines() {
			if l.starts_with('#') || l.starts_with('Thread') {
				println('D2 round=${r} gdb ${l}')
			}
		}
	}
}

@[heap]
struct Waiter {
mut:
	l        &net.TcpListener
	mu       &sync.Mutex = sync.new_mutex()
	taken    int
	ended    bool
	started  bool
	start_sw time.StopWatch
	start_ms i64 = -1
	end_err  string
	ended_at time.Time
}

fn accept_loop(mut w Waiter) {
	w.mu.lock()
	w.started = true
	w.start_ms = w.start_sw.elapsed().milliseconds()
	w.mu.unlock()
	for {
		mut c := w.l.accept() or {
			w.mu.lock()
			w.ended = true
			w.end_err = err.msg()
			w.ended_at = time.now()
			w.mu.unlock()
			return
		}
		w.mu.lock()
		w.taken++
		w.mu.unlock()
		c.close() or {}
	}
}

fn main() {
	$if linux {
		C.prctl(0x59616d61, u64(-1), 0, 0, 0)
	}
	gate := os.getenv('D1_GATE') == '1'
	n := 20
	mut stale := 0
	mut late := 0
	mut never := 0
	for r in 0 .. n {
		mut la := net.listen_tcp(.ip, '127.0.0.1:0') or { panic(err) }
		mut w := &Waiter{
			l:        la
			start_sw: time.new_stopwatch()
		}
		spawn accept_loop(mut w)
		if gate {
			for _ in 0 .. 500 {
				w.mu.lock()
				s := w.started
				w.mu.unlock()
				if s {
					break
				}
				time.sleep(time.millisecond)
			}
		}
		time.sleep(5 * time.millisecond)
		w.mu.lock()
		started_before_close := w.started
		w.mu.unlock()
		closed_at := time.now()
		la.close() or {}
		mut lb := net.listen_tcp(.ip, '127.0.0.1:0') or { panic(err) }
		pb := lb.addr()!.port()!
		mut c := net.dial_tcp('127.0.0.1:${pb}') or { panic(err) }
		mut ended := false
		mut dumped := false
		for k in 0 .. 500 {
			if k == 100 && !dumped {
				w.mu.lock()
				e := w.ended
				w.mu.unlock()
				if !e {
					dump_threads(r)
					dumped = true
				}
			}
			w.mu.lock()
			ended = w.ended
			w.mu.unlock()
			if ended {
				break
			}
			time.sleep(10 * time.millisecond)
		}
		w.mu.lock()
		end_ms := if ended { (w.ended_at - closed_at).milliseconds() } else { i64(-1) }
		line := 'D1 round=${r} gate=${gate} started_before_close=${started_before_close} start_ms=${w.start_ms} ended=${ended} end_ms_after_close=${end_ms} taken=${w.taken} err="${w.end_err}"'
		if w.taken > 0 {
			stale++
		}
		w.mu.unlock()
		if !ended {
			never++
		} else if end_ms > 500 {
			late++
		}
		if !ended || end_ms > 500 || !started_before_close {
			println(line)
		}
		c.close() or {}
		lb.close() or {}
	}
	println('D2 SUMMARY gate=${gate} n=${n} stale=${stale} ended_after_500ms=${late} not_ended_in_5s=${never}')
}
