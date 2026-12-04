// C1 (cx-home/v#111): accept throughput — N loopback connects accepted by one
// accept loop; prints connections per second. Same file on both trees.
import net
import os
import time

fn serve(mut l net.TcpListener, n int, done chan bool) {
	for _ in 0 .. n {
		mut c := l.accept() or { break }
		c.close() or {}
	}
	done <- true
}

fn main() {
	n := (os.getenv_opt('C1_N') or { '20000' }).int()
	mut l := net.listen_tcp(.ip, '127.0.0.1:0')!
	port := l.addr()!.port()!
	done := chan bool{cap: 1}
	sw := time.new_stopwatch()
	spawn serve(mut l, n, done)
	for _ in 0 .. n {
		mut c := net.dial_tcp('127.0.0.1:${port}')!
		c.close() or {}
	}
	_ := <-done
	el := sw.elapsed()
	println('C1 n=${n} ms=${el.milliseconds()} per_s=${i64(f64(n) / el.seconds())}')
	l.close() or {}
}
