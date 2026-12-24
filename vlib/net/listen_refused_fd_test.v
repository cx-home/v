// https://github.com/cx-home/cx-platform-net/issues/46: a bind that is refused closes the
// socket that was made for it.
import net
import os

fn open_fds() int {
	$if windows {
		return 0
	} $else {
		return os.ls('/dev/fd') or { return 0 }.len
	}
}

fn test_a_refused_tcp_bind_loses_no_descriptor() {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0')!
	defer { l.close() or {} }
	port := l.addr()!.port()!
	before := open_fds()
	for _ in 0 .. 50 {
		mut second := net.listen_tcp(.ip, '127.0.0.1:${port}') or {
			assert err.msg().contains('binding to 127.0.0.1:${port} failed'), err.msg()
			continue
		}
		second.close() or {}
		assert false, 'a held port was bound again'
	}
	assert open_fds() == before
}

fn test_a_tcp_address_that_does_not_resolve_loses_no_descriptor() {
	before := open_fds()
	for _ in 0 .. 20 {
		net.listen_tcp(.ip, '[::1]:0') or { continue }
		assert false, 'an ip6 address was bound as ip4'
	}
	assert open_fds() == before
}

fn test_a_refused_udp_bind_loses_no_descriptor() {
	before := open_fds()
	for _ in 0 .. 20 {
		// 192.0.2.1 (TEST-NET-1) is no address of this box, so the bind is refused
		net.listen_udp('192.0.2.1:0') or { continue }
		assert false, 'an address of no interface was bound'
	}
	assert open_fds() == before
}
