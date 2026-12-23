// vtest build: !(windows && tinyc)
module mbedtls

import time

#insert "@VMODROOT/vlib/net/mbedtls/mbedtls_renegotiation_test.h"

fn C.cx_reneg_server_run(ssl &C.mbedtls_ssl_context, conf &C.mbedtls_ssl_config) int

fn C.cx_reneg_client_legacy(ssl &C.mbedtls_ssl_context)

fn C.cx_reneg_client_in_ticket(ssl &C.mbedtls_ssl_context, on int)

fn C.mbedtls_ssl_get_peer_cert(ssl &C.mbedtls_ssl_context) voidptr

fn C.mbedtls_ssl_get_verify_result(ssl &C.mbedtls_ssl_context) u32

// mbedtls_renegotiation_test.v — https://github.com/cx-home/cx-private/issues/2241.
// A TLS 1.2 server may ask for a new handshake after it has read the request:
// a web server that takes client certificates for one application does it to ask
// for the certificate. SSLConnectConfig.renegotiation completes it; without it
// (the default) the client refuses and says so. The certificates are
// mbedtls_optional_client_cert_test.v's.
const rng_ca = '-----BEGIN CERTIFICATE-----\nMIIBiTCCAS+gAwIBAgIUBSci9Ez7xqXOJXwKaXAb1f+aop8wCgYIKoZIzj0EAwIw\nGTEXMBUGA1UEAwwOY3ggdGVzdCB2NzggY2EwIBcNMjYxMTIwMDgxMjQ3WhgPMjEy\nNjEwMjcwODEyNDdaMBkxFzAVBgNVBAMMDmN4IHRlc3Qgdjc4IGNhMFkwEwYHKoZI\nzj0CAQYIKoZIzj0DAQcDQgAEGS1Lhj10sMW7AulIElEyd/zQr0FCD8qymaNgEPpY\nEuLgwijkv1n+cCLc3AThdWYCQFIZWXGec56wqX9yJAQMZ6NTMFEwHQYDVR0OBBYE\nFDGtMpBS6bs6R7dNQbYLXB2vN+DSMB8GA1UdIwQYMBaAFDGtMpBS6bs6R7dNQbYL\nXB2vN+DSMA8GA1UdEwEB/wQFMAMBAf8wCgYIKoZIzj0EAwIDSAAwRQIhAKFhnyGB\nojZA/s5pyM8UenXatTmP3/DH0UAUltcW1yWnAiAywJk8uns7J8KZcRzcazoo4Gzu\n0uYu5GaSIdji6JYCow==\n-----END CERTIFICATE-----\n'
const rng_srv_cert = '-----BEGIN CERTIFICATE-----\nMIIBvzCCAWSgAwIBAgIUYvYm0VaATGcQ5GR0uSseLDICww0wCgYIKoZIzj0EAwIw\nGTEXMBUGA1UEAwwOY3ggdGVzdCB2NzggY2EwIBcNMjYxMTIwMDgxMjQ3WhgPMjEy\nNjEwMjcwODEyNDdaMBQxEjAQBgNVBAMMCWxvY2FsaG9zdDBZMBMGByqGSM49AgEG\nCCqGSM49AwEHA0IABEUWOIri0i6ug+OFcQmc86WNN6FYsPrRXGBEPxcIWHXYUnHn\nOI8JaxBw08WiJzAOwq2S2rhysGgn7cjxenYKTFCjgYwwgYkwGgYDVR0RBBMwEYIJ\nbG9jYWxob3N0hwR/AAABMAkGA1UdEwQCMAAwCwYDVR0PBAQDAgeAMBMGA1UdJQQM\nMAoGCCsGAQUFBwMBMB0GA1UdDgQWBBRyLfkqna0iFH60ZNF2i2cP6sMPhzAfBgNV\nHSMEGDAWgBQxrTKQUum7Oke3TUG2C1wdrzfg0jAKBggqhkjOPQQDAgNJADBGAiEA\n7fbL1sfGNaGZeb3CvSrSaeGXwD55ZhV5DchMLClbMJcCIQCECU3JNDW99W8lPnBz\ndlLxehyXae9Vs03k5ooKp7E9wA==\n-----END CERTIFICATE-----\n'
const rng_srv_key = '-----BEGIN EC PRIVATE KEY-----\nMHcCAQEEICpSDuJNBxj2/0ZIv4LXjt3QCpal3kGVx4RGocA9uWR5oAoGCCqGSM49\nAwEHoUQDQgAERRY4iuLSLq6D44VxCZzzpY03oViw+tFcYEQ/FwhYddhScec4jwlr\nEHDTxaInMA7CrZLauHKwaCftyPF6dgpMUA==\n-----END EC PRIVATE KEY-----\n'
const rng_cli_cert = '-----BEGIN CERTIFICATE-----\nMIIBqDCCAU+gAwIBAgIUYvYm0VaATGcQ5GR0uSseLDICww4wCgYIKoZIzj0EAwIw\nGTEXMBUGA1UEAwwOY3ggdGVzdCB2NzggY2EwIBcNMjYxMTIwMDgxMjQ4WhgPMjEy\nNjEwMjcwODEyNDhaMB0xGzAZBgNVBAMMEmN4IHRlc3Qgdjc4IGNsaWVudDBZMBMG\nByqGSM49AgEGCCqGSM49AwEHA0IABKZ+Ae48JKT7WsYzzkwXnBFXvQh+HXFT8OZr\n+iBtbYQFto8vDZd4bj1AtyBLL6680nB3H+QcAUJYP3VnBxHvcnWjbzBtMAkGA1Ud\nEwQCMAAwCwYDVR0PBAQDAgeAMBMGA1UdJQQMMAoGCCsGAQUFBwMCMB0GA1UdDgQW\nBBS+akj1hKKZ8p9l6OZFT0RV+UaS9zAfBgNVHSMEGDAWgBQxrTKQUum7Oke3TUG2\nC1wdrzfg0jAKBggqhkjOPQQDAgNHADBEAiA6ZspW00MPyjJBEshOS8EZMaWmTNyR\nXKI4oadUWOKQ2gIgMn/O435QjmptJjj74sqrTq2phXfCoT9hw2cX5gAH5j4=\n-----END CERTIFICATE-----\n'
const rng_cli_key = '-----BEGIN EC PRIVATE KEY-----\nMHcCAQEEIDFSia++3TwKvbz0G1+IbO0bRQuh6+GFCofiYPo/d4UOoAoGCCqGSM49\nAwEHoUQDQgAEpn4B7jwkpPtaxjPOTBecEVe9CH4dcVPw5mv6IG1thAW2jy8Nl3hu\nPUC3IEsvrrzScHcf5BwBQlg/dWcHEe9ydQ==\n-----END EC PRIVATE KEY-----\n'

struct RngServer {
	rounds int // renegotiations before the answer; -1 = for ever
	answer string
}

// rng_serve answers one connection: a request, the renegotiations, the answer,
// then a second request with no renegotiation. It returns what it saw.
fn rng_serve(mut l SSLListener, cfg RngServer) string {
	mut conn := l.accept() or { return 'accept: ${err}' }
	defer {
		conn.shutdown() or {}
	}
	mut buf := []u8{len: 64}
	conn.read(mut buf) or { return 'read: ${err}' }
	mut done := 0
	for cfg.rounds < 0 || done < cfg.rounds {
		ret := C.cx_reneg_server_run(&conn.ssl, &l.conf)
		if ret != 0 {
			return 'refused after ${done}'
		}
		done++
	}
	mut who := 'no-cert'
	if C.mbedtls_ssl_get_peer_cert(&conn.ssl) != unsafe { nil } {
		who = if C.mbedtls_ssl_get_verify_result(&conn.ssl) == 0 { 'cert' } else { 'bad-cert' }
	}
	conn.write_string(cfg.answer) or { return 'write: ${err}' }
	C.mbedtls_ssl_conf_read_timeout(&l.conf, 5000)
	n := conn.read(mut buf) or { return '${done} ${who}' }
	conn.write_string('again') or { return 'write: ${err}' }
	return '${done} ${who} ${buf[..n].bytestr()}'
}

fn rng_listener() (&SSLListener, int) {
	mut l := new_ssl_listener('127.0.0.1:0', SSLConnectConfig{
		verify:                 rng_ca
		cert:                   rng_srv_cert
		cert_key:               rng_srv_key
		validate:               false
		in_memory_verification: true
	}) or { panic(err) }
	C.mbedtls_ssl_conf_max_tls_version(&l.conf, 0x0303)
	port := (l.addr() or { panic(err) }).port() or { panic(err) }
	return l, int(port)
}

fn rng_client(port int, renegotiation bool, cert string, key string) &SSLConn {
	mut c := new_ssl_conn(SSLConnectConfig{
		verify:                 rng_ca
		cert:                   cert
		cert_key:               key
		validate:               true
		in_memory_verification: true
		read_timeout:           5 * time.second
		renegotiation:          renegotiation
	}) or { panic(err) }
	c.dial('localhost', port) or { panic(err) }
	return c
}

fn rng_read_all(mut c SSLConn, want int) !string {
	mut got := []u8{}
	mut buf := []u8{len: 4096}
	for got.len < want {
		n := c.read(mut buf)!
		if n <= 0 {
			break
		}
		got << buf[..n]
	}
	return got.bytestr()
}

fn rng_round_trip(cert string, key string, rounds int) (string, string, string) {
	mut l, port := rng_listener()
	defer {
		l.shutdown() or {}
	}
	answer := 'answer-'.repeat(10000)
	srv := spawn rng_serve(mut l, RngServer{ rounds: rounds, answer: answer })
	mut c := rng_client(port, true, cert, key)
	c.write_string('ask') or { panic(err) }
	first := rng_read_all(mut c, answer.len) or { 'error ${err.code()}' }
	assert !c.renegotiation_refused()
	assert !c.in_renegotiation()
	c.write_string('more') or { panic(err) }
	second := rng_read_all(mut c, 5) or { 'error ${err.code()}' }
	c.shutdown() or {}
	return if first == answer { 'whole' } else { first }, second, srv.wait()
}

fn test_a_client_without_a_certificate_completes_the_renegotiation() {
	first, second, saw := rng_round_trip('', '', 1)
	assert first == 'whole'
	assert second == 'again'
	assert saw == '1 no-cert more'
}

fn test_a_client_with_a_certificate_sends_it_in_the_renegotiation() {
	first, second, saw := rng_round_trip(rng_cli_cert, rng_cli_key, 2)
	assert first == 'whole'
	assert second == 'again'
	assert saw == '2 cert more'
}

fn test_by_default_a_renegotiation_is_refused_and_the_connection_says_so() {
	mut l, port := rng_listener()
	defer {
		l.shutdown() or {}
	}
	srv := spawn rng_serve(mut l, RngServer{ rounds: 1, answer: 'never' })
	mut c := rng_client(port, false, '', '')
	assert !c.renegotiation_refused()
	c.write_string('ask') or { panic(err) }
	got := rng_read_all(mut c, 5) or { '' }
	assert got == ''
	assert c.renegotiation_refused()
	assert srv.wait() == 'refused after 0'
	c.shutdown() or {}
}

fn test_a_server_that_closes_without_an_answer_is_not_a_refused_renegotiation() {
	for renegotiation in [true, false] {
		mut l, port := rng_listener()
		srv := spawn fn (mut l SSLListener) {
			mut conn := l.accept() or { return }
			mut buf := []u8{len: 64}
			conn.read(mut buf) or {}
			conn.shutdown() or {}
		}(mut l)
		mut c := rng_client(port, renegotiation, '', '')
		c.write_string('ask') or { panic(err) }
		got := rng_read_all(mut c, 5) or { '' }
		srv.wait()
		assert got == ''
		assert !c.renegotiation_refused()
		assert !c.in_renegotiation()
		c.shutdown() or {}
		l.shutdown() or {}
	}
}

fn test_a_client_taking_a_session_ticket_is_not_in_a_renegotiation() {
	mut l, port := rng_listener()
	defer {
		l.shutdown() or {}
	}
	srv := spawn rng_serve(mut l, RngServer{ rounds: 0, answer: 'plain' })
	mut c := rng_client(port, true, '', '')
	C.cx_reneg_client_in_ticket(&c.ssl, 1)
	in_ticket := c.in_renegotiation()
	C.cx_reneg_client_in_ticket(&c.ssl, 0)
	c.write_string('ask') or { panic(err) }
	assert rng_read_all(mut c, 5)! == 'plain'
	c.shutdown() or {}
	srv.wait()
	assert !in_ticket
}

fn test_a_server_without_secure_renegotiation_is_refused() {
	mut l, port := rng_listener()
	defer {
		l.shutdown() or {}
	}
	srv := spawn rng_serve(mut l, RngServer{ rounds: 1, answer: 'never' })
	mut c := rng_client(port, true, '', '')
	C.cx_reneg_client_legacy(&c.ssl)
	c.write_string('ask') or { panic(err) }
	got := rng_read_all(mut c, 5) or { '' }
	assert got == ''
	assert c.renegotiation_refused()
	assert srv.wait() == 'refused after 0'
	c.shutdown() or {}
}

fn test_a_server_that_renegotiates_for_ever_ends_at_the_read_timeout() {
	mut l, port := rng_listener()
	defer {
		l.shutdown() or {}
	}
	srv := spawn rng_serve(mut l, RngServer{ rounds: -1, answer: 'never' })
	mut c := rng_client(port, true, '', '')
	c.write_string('ask') or { panic(err) }
	c.set_read_timeout(1 * time.second)
	sw := time.new_stopwatch()
	mut code := 0
	mut buf := []u8{len: 64}
	c.read(mut buf) or { code = err.code() }
	took := sw.elapsed().milliseconds()
	c.shutdown() or {}
	saw := srv.wait()
	assert code == C.MBEDTLS_ERR_SSL_TIMEOUT, 'code ${code}'
	assert took >= 900 && took < 3000, 'the read took ${took} ms with a timeout of 1000'
	assert saw.starts_with('refused after ') && saw != 'refused after 0', saw
}
