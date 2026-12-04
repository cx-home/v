// vtest build: !windows
module main

import net
import time

// tcp_accept_after_close_test.v —
// https://github.com/cx-home/v/issues/111: a thread waits in
// TcpListener.accept(); another thread closes that listener and at once listens
// again. On Linux the new listener gets the same fd number, the waiter wakes on
// the close and, before the fix, called accept() on its stored number — the new
// listener's — and took the new listener's connection ('stale'). The waiting
// accept() must return an error and never take a connection from a listener
// opened after the close (row L1c of cx-platform-store#138: new listen right
// after the close, x20). Red on Linux before the fix; macOS never showed it.

const rounds = 20

fn test_accept_woken_by_close_never_takes_the_next_listeners_connection() {
	spawn fn () {
		time.sleep(120 * time.second)
		eprintln('tcp_accept_after_close test: timeout reached, exiting.')
		exit(1)
	}()
	mut stale := 0
	mut ended := 0
	for round in 0 .. rounds {
		mut l1 := net.listen_tcp(.ip, '127.0.0.1:0') or {
			eprintln('SKIP: cannot bind a loopback listener: ${err}')
			return
		}
		ch := chan bool{cap: 1}
		waiter := spawn fn (mut l net.TcpListener, ch chan bool) {
			mut c := l.accept() or {
				ch <- false
				return
			}
			c.close() or {}
			ch <- true
		}(mut l1, ch)
		time.sleep(20 * time.millisecond) // the waiter is inside accept()
		fd1 := l1.sock.handle
		l1.close() or {}
		mut l2 := net.listen_tcp(.ip, '127.0.0.1:0') or { panic(err) }
		port2 := l2.addr()!.port()!
		mut client := net.dial_tcp('127.0.0.1:${port2}') or { panic(err) }
		l2.set_accept_timeout(2 * time.second)
		took := <-ch
		waiter.wait()
		if took {
			stale++
		} else {
			ended++
		}
		if c2 := l2.accept() {
			mut c := c2
			c.close() or {}
		}
		client.close() or {}
		l2.close() or {}
		if round == 0 {
			println('round 0: old fd ${fd1}, new fd ${l2.sock.handle}')
		}
	}
	println('L1c rounds=${rounds} stale=${stale} ended=${ended}')
	assert stale == 0, 'a waiting accept() woken by close() took ${stale} of ${rounds} connections from the listener opened right after (same fd number)'
	assert ended == rounds
}
