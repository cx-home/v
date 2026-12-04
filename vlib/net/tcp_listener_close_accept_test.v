// cx-home/v#111: a thread waits in TcpListener.accept(); another thread closes
// that listener and at once listens again, which returns the same fd number.
// The waiting accept must return an error and never take a connection from
// the listener opened later. On Linux the close wakes the wait (shutdown), and
// accept() on the stored fd number took the new listener's connection in
// 3-8 of 20 rounds (row L1c, cx-home/cx-platform-store#138).
import net
import sync
import time

const rounds = 20

@[heap]
struct Waiter {
mut:
	l     &net.TcpListener
	mu    &sync.Mutex = sync.new_mutex()
	taken int
	ended bool
}

fn accept_loop(mut w Waiter) {
	for {
		mut c := w.l.accept() or {
			w.mu.lock()
			w.ended = true
			w.mu.unlock()
			return
		}
		w.mu.lock()
		w.taken++
		w.mu.unlock()
		c.close() or {}
	}
}

fn test_accept_woken_by_close_takes_no_connection_from_a_later_listener() {
	mut stale := 0
	mut not_ended := 0
	mut samefd := 0
	for _ in 0 .. rounds {
		mut la := net.listen_tcp(.ip, '127.0.0.1:0')!
		fd := la.sock.handle
		mut w := &Waiter{
			l: la
		}
		spawn accept_loop(mut w)
		time.sleep(5 * time.millisecond)
		la.close() or {}
		// no gap: the new listen reuses the fd number while the waiter wakes
		mut lb := net.listen_tcp(.ip, '127.0.0.1:0')!
		if lb.sock.handle == fd {
			samefd++
		}
		pb := lb.addr()!.port()!
		mut c := net.dial_tcp('127.0.0.1:${pb}')!
		time.sleep(20 * time.millisecond)
		mut ended := false
		for _ in 0 .. 50 {
			w.mu.lock()
			ended = w.ended
			w.mu.unlock()
			if ended {
				break
			}
			time.sleep(10 * time.millisecond)
		}
		w.mu.lock()
		if w.taken > 0 {
			stale++
		}
		w.mu.unlock()
		if !ended {
			not_ended++
		}
		c.close() or {}
		lb.close() or {}
	}
	eprintln('v#111 L1c rounds=${rounds} samefd=${samefd} stale=${stale} not_ended=${not_ended}')
	assert stale == 0, 'a closed listener\'s accept took ${stale} of ${rounds} connections from the next listener'
	assert not_ended == 0, '${not_ended} of ${rounds} accepts did not return after close()'
}
