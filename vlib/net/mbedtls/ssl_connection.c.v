module mbedtls

import io
import net
import sync
import time

const mbedtls_client_read_timeout_ms = $d('mbedtls_client_read_timeout_ms', 10_000)
const mbedtls_server_read_timeout_ms = $d('mbedtls_server_read_timeout_ms', 41_000)
const default_mbedtls_client_read_timeout = mbedtls_client_read_timeout_ms * time.millisecond
const default_mbedtls_server_read_timeout = mbedtls_server_read_timeout_ms * time.millisecond

fn init_rng(mut ctr_drbg C.mbedtls_ctr_drbg_context, mut entropy C.mbedtls_entropy_context) ! {
	$if trace_ssl ? {
		eprintln(@METHOD)
	}
	C.mbedtls_ctr_drbg_init(&ctr_drbg)
	C.mbedtls_entropy_init(&entropy)
	ret := C.mbedtls_ctr_drbg_seed(&ctr_drbg, C.mbedtls_entropy_func, &entropy, 0, 0)
	if ret != 0 {
		C.mbedtls_ctr_drbg_free(&ctr_drbg)
		C.mbedtls_entropy_free(&entropy)
		return error_with_code('net.mbedtls init_rng, failed to seed ssl context: ${ret}', ret)
	}
	// C.mbedtls_debug_set_threshold(5)
}

fn free_rng(mut ctr_drbg C.mbedtls_ctr_drbg_context, mut entropy C.mbedtls_entropy_context) {
	C.mbedtls_ctr_drbg_free(&ctr_drbg)
	C.mbedtls_entropy_free(&entropy)
}

// SSLCerts represents a pair of CA and client certificates + key
pub struct SSLCerts {
pub mut:
	cacert      C.mbedtls_x509_crt
	client_cert C.mbedtls_x509_crt
	client_key  C.mbedtls_pk_context
}

// new_sslcerts initializes and returns a pair of SSL certificates and key
pub fn new_sslcerts() &SSLCerts {
	mut certs := SSLCerts{}
	C.mbedtls_x509_crt_init(&certs.cacert)
	C.mbedtls_x509_crt_init(&certs.client_cert)
	C.mbedtls_pk_init(&certs.client_key)
	return &certs
}

// new_sslcerts_in_memory creates a pair of SSL certificates, given their contents (not paths).
pub fn new_sslcerts_in_memory(verify string, cert string, cert_key string) !&SSLCerts {
	mut ctr_drbg := C.mbedtls_ctr_drbg_context{}
	mut entropy := C.mbedtls_entropy_context{}
	init_rng(mut ctr_drbg, mut entropy)!
	defer {
		free_rng(mut ctr_drbg, mut entropy)
	}
	return new_sslcerts_in_memory_with_rng(verify, cert, cert_key, &ctr_drbg)
}

fn new_sslcerts_in_memory_with_rng(verify string, cert string, cert_key string, rng &C.mbedtls_ctr_drbg_context) !&SSLCerts {
	mut certs := new_sslcerts()
	if verify != '' {
		ret := C.mbedtls_x509_crt_parse(&certs.cacert, verify.str, verify.len + 1)
		if ret != 0 {
			return error_with_code('net.mbedtls new_sslcerts_in_memory, mbedtls_x509_crt_parse error 1 ret: ${ret}',
				ret)
		}
	}
	if cert != '' {
		ret := C.mbedtls_x509_crt_parse(&certs.client_cert, cert.str, cert.len + 1)
		if ret != 0 {
			return error_with_code('net.mbedtls new_sslcerts_in_memory, mbedtls_x509_crt_parse error 2 ret: ${ret}',
				ret)
		}
	}
	if cert_key != '' {
		unsafe {
			ret := C.mbedtls_pk_parse_key(&certs.client_key, cert_key.str, cert_key.len + 1, 0, 0,
				C.mbedtls_ctr_drbg_random, rng)
			if ret != 0 {
				return error_with_code('net.mbedtls new_sslcerts_in_memory, mbedtls_pk_parse_key error ret: ${ret}',
					ret)
			}
		}
	}
	return certs
}

// new_sslcerts_from_file creates a new pair of SSL certificates, given their paths on the filesystem.
pub fn new_sslcerts_from_file(verify string, cert string, cert_key string) !&SSLCerts {
	mut ctr_drbg := C.mbedtls_ctr_drbg_context{}
	mut entropy := C.mbedtls_entropy_context{}
	init_rng(mut ctr_drbg, mut entropy)!
	defer {
		free_rng(mut ctr_drbg, mut entropy)
	}
	return new_sslcerts_from_file_with_rng(verify, cert, cert_key, &ctr_drbg)
}

fn new_sslcerts_from_file_with_rng(verify string, cert string, cert_key string, rng &C.mbedtls_ctr_drbg_context) !&SSLCerts {
	mut certs := new_sslcerts()
	if verify != '' {
		ret := C.mbedtls_x509_crt_parse_file(&certs.cacert, &char(verify.str))
		if ret != 0 {
			return error_with_code('net.mbedtls new_sslcerts_from_file, mbedtls_x509_crt_parse_file error 1 ret: ${ret}',
				ret)
		}
	}
	if cert != '' {
		ret := C.mbedtls_x509_crt_parse_file(&certs.client_cert, &char(cert.str))
		if ret != 0 {
			return error_with_code('net.mbedtls new_sslcerts_from_file, mbedtls_x509_crt_parse_file error 2 ret: ${ret}',
				ret)
		}
	}
	if cert_key != '' {
		unsafe {
			ret := C.mbedtls_pk_parse_keyfile(&certs.client_key, &char(cert_key.str), 0,
				C.mbedtls_ctr_drbg_random, rng)
			if ret != 0 {
				return error_with_code('net.mbedtls new_sslcerts_from_file, mbedtls_pk_parse_keyfile error ret: ${ret}',
					ret)
			}
		}
	}
	return certs
}

// cleanup frees the SSL certificates
pub fn (mut c SSLCerts) cleanup() {
	C.mbedtls_x509_crt_free(&c.cacert)
	C.mbedtls_x509_crt_free(&c.client_cert)
	C.mbedtls_pk_free(&c.client_key)
}

// SSLConn is the current connection
pub struct SSLConn {
pub:
	config SSLConnectConfig
pub mut:
	server_fd    C.mbedtls_net_context
	ssl          C.mbedtls_ssl_context
	conf         C.mbedtls_ssl_config
	certs        &SSLCerts = unsafe { nil }
	ctr_drbg     C.mbedtls_ctr_drbg_context
	entropy      C.mbedtls_entropy_context
	handle       int
	duration     time.Duration
	opened       bool
	ip           string
	read_timeout time.Duration

	owns_socket bool
	// alpn_list is a NUL-terminated C array of pointers to the protocol
	// strings in config.alpn_protocols. mbedtls stores this pointer without
	// copying, so it must outlive the SSL config; it is freed in shutdown().
	alpn_list &&char = unsafe { nil }
	// last_write_sent reports the most recent write_ptr's progress for retry
	// decisions: 0 = provably nothing was sent (safe to replay), or -1 = the
	// count is indeterminate because a failed/retryable write may have already
	// flushed a record to the peer (TLS cannot prove zero). On full success it
	// equals the bytes written.
	last_write_sent int
	// TLS session resumption (session.c.v): the client's kept session
	// (keep_session), the server's per-connection hook on its
	// SSLSessionStore, and whether the server handshake resumed.
	kept_session &SSLSession = unsafe { nil }
	session_hook voidptr
	was_resumed  bool
	// the BIO of a connection with config.renegotiation (mbedtls_helpers.h):
	// holds every receive to the running read's deadline
	client_bio ClientBio
}

// ClientBio is mbedtls_helpers.h's v_mbedtls_client_bio, field for field.
struct ClientBio {
mut:
	net         voidptr
	deadline_ms u64
}

// SSLIdentityGen is one rotated server-identity generation (rotate_certs).
// A connection is set up against the generation current at its accept and
// keeps pointing into that generation's conf for its whole lifetime — so
// generations are retained until listener shutdown, never freed on rotation.
@[heap]
struct SSLIdentityGen {
mut:
	conf  C.mbedtls_ssl_config
	certs &SSLCerts = unsafe { nil }
}

// ssl_listener_backlog — the listen queue an SSLListener asks for (the
// kernel clamps it); net.listen_tcp's default backlog is 128.
const ssl_listener_backlog = 4096

// SSLListener listens on a TCP port and accepts connection secured with TLS
pub struct SSLListener {
	saddr  string
	config SSLConnectConfig
mut:
	server_fd C.mbedtls_net_context
	ssl       C.mbedtls_ssl_context
	conf      C.mbedtls_ssl_config
	certs     &SSLCerts = unsafe { nil }
	ctr_drbg  C.mbedtls_ctr_drbg_context
	entropy   C.mbedtls_entropy_context
	rng_mutex &sync.Mutex = sync.new_mutex()
	opened    bool
	// alpn_list is a NUL-terminated C array of pointers to the protocol
	// strings in config.alpn_protocols, advertised by accepted connections.
	// It must outlive the SSL config and is freed in shutdown().
	alpn_list &&char = unsafe { nil }
	// Runtime certificate rotation (rotate_certs): `active` (nil → the
	// init-time embedded conf) is the identity NEW connections are set up
	// with; superseded generations park in `retained` until shutdown because
	// live connections still reference them. rot_mu guards the swap and the
	// accept-side read.
	rot_mu   &sync.Mutex     = unsafe { nil }
	active   &SSLIdentityGen = unsafe { nil }
	retained []&SSLIdentityGen
	// handle		int
	// duration	time.Duration
}

// create a new SSLListener binding to `saddr`
pub fn new_ssl_listener(saddr string, config SSLConnectConfig) !&SSLListener {
	mut listener := &SSLListener{
		saddr:  saddr
		config: config
	}
	listener.init()!
	listener.opened = true
	return listener
}

// addr retrieves the local ip address and port number the listener is bound
// to — for a listener bound to port 0, the port the kernel chose
// (cx-home/cx-private#1551, decision 1551-b). It is the same getsockname a
// `TcpListener.addr()` makes, on the listener's own server socket.
pub fn (l &SSLListener) addr() !net.Addr {
	if !l.opened {
		return error('net.mbedtls: SSLListener.addr: the listener is not open')
	}
	return net.addr_from_socket_handle(l.server_fd.fd)
}

// finish the listener and clean up resources
pub fn (mut l SSLListener) shutdown() ! {
	$if trace_ssl ? {
		eprintln(@METHOD)
	}
	if unsafe { l.certs != nil } {
		l.certs.cleanup()
	}
	// Rotated identity generations (rotate_certs) are freed only here — live
	// connections referenced them until now.
	if l.active != unsafe { nil } {
		l.retained << l.active
		l.active = unsafe { nil }
	}
	for mut gen in l.retained {
		if gen.certs != unsafe { nil } {
			gen.certs.cleanup()
		}
		C.mbedtls_ssl_config_free(&gen.conf)
	}
	l.retained.clear()
	C.mbedtls_ssl_free(&l.ssl)
	C.mbedtls_ssl_config_free(&l.conf)
	free_rng(mut l.ctr_drbg, mut l.entropy)
	if l.alpn_list != unsafe { nil } {
		unsafe {
			C.free(l.alpn_list)
			l.alpn_list = nil
		}
	}
	if l.opened {
		C.mbedtls_net_free(&l.server_fd)
	}
}

// internal function to init and bind the listener
fn (mut l SSLListener) init() ! {
	$if trace_ssl ? {
		eprintln(@METHOD)
	}

	lhost, lport := net.split_address(l.saddr)!
	if l.config.cert == '' || l.config.cert_key == '' {
		return error('net.mbedtls SSLListener.init, no certificate or key provided')
	}
	if l.config.validate && l.config.verify == '' {
		return error('net.mbedtls SSLListener.init, no root CA provided')
	}
	l.rot_mu = sync.new_mutex()
	C.mbedtls_net_init(&l.server_fd)
	C.mbedtls_ssl_init(&l.ssl)
	C.mbedtls_ssl_config_init(&l.conf)
	init_rng(mut l.ctr_drbg, mut l.entropy)!
	l.certs = &SSLCerts{}
	C.mbedtls_x509_crt_init(&l.certs.client_cert)
	C.mbedtls_pk_init(&l.certs.client_key)

	unsafe {
		C.mbedtls_ssl_conf_rng(&l.conf, tls_listener_rng, l)
	}

	mut ret := 0

	if l.config.in_memory_verification {
		l.certs = new_sslcerts_in_memory_with_rng(l.config.verify, l.config.cert,
			l.config.cert_key, &l.ctr_drbg) or {
			return error('net.mbedtls SSLListener.init, cert failure 1, err: ${err}')
		}
	} else {
		l.certs = new_sslcerts_from_file_with_rng(l.config.verify, l.config.cert,
			l.config.cert_key, &l.ctr_drbg) or {
			return error('net.mbedtls SSLListener.init, cert failure 2, err: ${err}')
		}
	}

	if l.config.validate {
		C.mbedtls_ssl_conf_authmode(&l.conf, C.MBEDTLS_SSL_VERIFY_REQUIRED)
	}

	mut bind_ip := unsafe { nil }
	if lhost != '' {
		bind_ip = voidptr(lhost.str)
	}
	bind_port := lport.str()

	ret = C.mbedtls_net_bind(&l.server_fd, bind_ip, voidptr(bind_port.str), C.MBEDTLS_NET_PROTO_TCP)

	if ret != 0 {
		return error_with_code("net.mbedtls SSLListener.init, mbedtls_net_bind can't bind to ${l.saddr} error ret: ${ret}",
			ret)
	}
	// mbedtls_net_bind listens with MBEDTLS_NET_LISTEN_BACKLOG, 10: a burst of
	// clients connecting at once (a server's restart, a load balancer's pool
	// warming) overflowed the queue and their SYNs were dropped into the
	// kernel's retransmit back-off. Listen again with net's TCP listener
	// backlog — the kernel clamps it to its own limit (somaxconn); a second
	// listen() on a listening socket only resizes the queue (cx-home/v#30).
	C.listen(l.server_fd.fd, ssl_listener_backlog)

	ret = C.mbedtls_ssl_config_defaults(&l.conf, C.MBEDTLS_SSL_IS_SERVER,
		C.MBEDTLS_SSL_TRANSPORT_STREAM, C.MBEDTLS_SSL_PRESET_DEFAULT)
	if ret != 0 {
		return error_with_code("net.mbedtls SSLListener.init, mbedtls_ssl_config_defaults can't set config defaults ret: ${ret}",
			ret)
	}
	listener_read_timeout := ssl_listener_read_timeout(l.config)
	$if trace_mbedtls_timeouts ? {
		dump(listener_read_timeout)
	}
	C.mbedtls_ssl_conf_read_timeout(&l.conf, ssl_read_timeout_ms(listener_read_timeout))

	C.mbedtls_ssl_conf_ca_chain(&l.conf, &l.certs.cacert, unsafe { nil })
	ret = C.mbedtls_ssl_conf_own_cert(&l.conf, &l.certs.client_cert, &l.certs.client_key)
	if ret != 0 {
		return error_with_code("net.mbedtls SSLListener.init, mbedtls_ssl_conf_own_cert can't load certificate ret: ${ret}",
			ret)
	}

	// Advertise ALPN protocols for accepted connections to select from.
	// See the matching client-side logic in SSLConn.init for lifetime notes.
	if l.config.alpn_protocols.len > 0 {
		n := l.config.alpn_protocols.len
		l.alpn_list = unsafe { &&char(C.malloc(isize((n + 1) * int(sizeof(voidptr))))) }
		if l.alpn_list == unsafe { nil } {
			return error('net.mbedtls SSLListener.init, failed to allocate ALPN list')
		}
		unsafe {
			for i, proto in l.config.alpn_protocols {
				l.alpn_list[i] = &char(proto.str)
			}
			l.alpn_list[n] = &char(0)
		}
		ret = C.mbedtls_ssl_conf_alpn_protocols(&l.conf, voidptr(l.alpn_list))
		if ret != 0 {
			return error_with_code('net.mbedtls SSLListener.init, mbedtls_ssl_conf_alpn_protocols failed ret: ${ret}',
				ret)
		}
	}

	ret = C.mbedtls_ssl_setup(&l.ssl, &l.conf)
	if ret != 0 {
		return error_with_code("net.mbedtls SSLListener.init, mbedtls_ssl_setup can't setup ssl ret: ${ret}",
			ret)
	}

	if get_cert_callback := l.config.get_certificate {
		l.init_sni(get_cert_callback)
	}
}

fn tls_listener_rng(p_rng voidptr, output &u8, output_len usize) int {
	mut listener := unsafe { &SSLListener(p_rng) }
	listener.rng_mutex.lock()
	defer {
		listener.rng_mutex.unlock()
	}
	return C.mbedtls_ctr_drbg_random(&listener.ctr_drbg, output, output_len)
}

// rotate_certs installs a new server identity (cert/key + optional client-CA)
// for connections accepted AFTER this call. Established and in-flight
// connections keep the identity generation they were set up with; superseded
// generations are retained until shutdown() so no live connection ever
// dereferences freed material. Identity only: the listener's bound socket,
// RNG, read timeout, and ALPN protocol list are shared across generations.
// On error the running identity is untouched (validate-then-swap).
pub fn (mut l SSLListener) rotate_certs(config SSLConnectConfig) ! {
	$if trace_ssl ? {
		eprintln(@METHOD)
	}
	if config.cert == '' || config.cert_key == '' {
		return error('net.mbedtls SSLListener.rotate_certs, no certificate or key provided')
	}
	if config.validate && config.verify == '' {
		return error('net.mbedtls SSLListener.rotate_certs, no root CA provided')
	}
	mut gen := &SSLIdentityGen{}
	C.mbedtls_ssl_config_init(&gen.conf)
	mut ok := false
	defer {
		if !ok {
			if gen.certs != unsafe { nil } {
				gen.certs.cleanup()
			}
			C.mbedtls_ssl_config_free(&gen.conf)
		}
	}
	mut ret := C.mbedtls_ssl_config_defaults(&gen.conf, C.MBEDTLS_SSL_IS_SERVER,
		C.MBEDTLS_SSL_TRANSPORT_STREAM, C.MBEDTLS_SSL_PRESET_DEFAULT)
	if ret != 0 {
		return error_with_code("net.mbedtls SSLListener.rotate_certs, mbedtls_ssl_config_defaults can't set config defaults ret: ${ret}",
			ret)
	}
	C.mbedtls_ssl_conf_read_timeout(&gen.conf, mbedtls_server_read_timeout_ms)
	unsafe {
		// Route through the listener's mutex-guarded RNG helper (upstream's
		// thread-safety convention for l.conf) — rotated generations share the
		// listener's ctr_drbg, so they need the same serialization.
		C.mbedtls_ssl_conf_rng(&gen.conf, tls_listener_rng, l)
	}
	gen.certs = if config.in_memory_verification {
		new_sslcerts_in_memory_with_rng(config.verify, config.cert, config.cert_key, &l.ctr_drbg) or {
			return error('net.mbedtls SSLListener.rotate_certs, cert failure (in-memory), err: ${err}')
		}
	} else {
		new_sslcerts_from_file_with_rng(config.verify, config.cert, config.cert_key, &l.ctr_drbg) or {
			return error('net.mbedtls SSLListener.rotate_certs, cert failure (file), err: ${err}')
		}
	}
	if config.validate {
		C.mbedtls_ssl_conf_authmode(&gen.conf, C.MBEDTLS_SSL_VERIFY_REQUIRED)
	}
	C.mbedtls_ssl_conf_ca_chain(&gen.conf, &gen.certs.cacert, unsafe { nil })
	ret = C.mbedtls_ssl_conf_own_cert(&gen.conf, &gen.certs.client_cert, &gen.certs.client_key)
	if ret != 0 {
		return error_with_code("net.mbedtls SSLListener.rotate_certs, mbedtls_ssl_conf_own_cert can't load certificate ret: ${ret}",
			ret)
	}
	if l.alpn_list != unsafe { nil } {
		ret = C.mbedtls_ssl_conf_alpn_protocols(&gen.conf, voidptr(l.alpn_list))
		if ret != 0 {
			return error_with_code('net.mbedtls SSLListener.rotate_certs, mbedtls_ssl_conf_alpn_protocols failed ret: ${ret}',
				ret)
		}
	}
	l.rot_mu.lock()
	if l.active != unsafe { nil } {
		l.retained << l.active
	}
	l.active = gen
	l.rot_mu.unlock()
	ok = true
}

// current_conf resolves the ssl config new connections are set up against:
// the latest rotated generation, or the init-time embedded conf when no
// rotation has happened.
fn (mut l SSLListener) current_conf() &C.mbedtls_ssl_config {
	if l.rot_mu == unsafe { nil } { // pre-init defensive: no rotation possible yet
		return &l.conf
	}
	l.rot_mu.lock()
	defer {
		l.rot_mu.unlock()
	}
	if l.active != unsafe { nil } {
		return &l.active.conf
	}
	return &l.conf
}

// setup SNI callback
fn (mut l SSLListener) init_sni(get_cert_callback fn (mut SSLListener, string) !&SSLCerts) {
	$if trace_ssl ? {
		eprintln(@METHOD)
	}
	C.mbedtls_ssl_conf_sni(&l.conf, fn [get_cert_callback, mut l] (p_info voidptr, ssl &C.mbedtls_ssl_context, name &u8, lng usize) int {
		host := unsafe { name.vstring_literal_with_len(int(lng)) }
		if certs := get_cert_callback(mut l, host) {
			return C.mbedtls_ssl_set_hs_own_cert(ssl, &certs.client_cert, &certs.client_key)
		} else {
			return -1
		}
	}, &l.conf)
}

// accepts a new connection and returns a SSLConn of the connected client
pub fn (mut l SSLListener) accept() !&SSLConn {
	mut conn := l.accept_tcp_connection()!

	C.mbedtls_ssl_init(&conn.ssl)
	C.mbedtls_ssl_config_init(&conn.conf)
	// current_conf, not &l.conf: a rotated identity generation (rotate_certs)
	// must govern every NEW handshake, on every accept path.
	ret := C.mbedtls_ssl_setup(&conn.ssl, l.current_conf())
	if ret != 0 {
		conn.shutdown() or {}
		return error_with_code('net.mbedtls SSLListener.accept, mbedtls_ssl_setup SSL setup failed ret: ${ret}',
			ret)
	}

	C.mbedtls_ssl_set_bio(&conn.ssl, &conn.server_fd, C.mbedtls_net_send, C.mbedtls_net_recv,
		C.v_mbedtls_net_recv_timeout)
	conn.server_handshake(net.infinite_timeout)!
	return conn
}

fn (mut l SSLListener) accept_tcp_connection() !&SSLConn {
	mut conn := &SSLConn{
		config:       l.config
		duration:     ssl_listener_read_timeout(l.config)
		read_timeout: ssl_listener_read_timeout(l.config)
		opened:       true
	}
	ip := [16]u8{}
	iplen := usize(0)

	ret := C.mbedtls_net_accept(&l.server_fd, &conn.server_fd, &ip, 16, &iplen)
	if ret != 0 {
		return error_with_code("net.mbedtls SSLListener.accept, mbedtls_net_accept can't accept connection ret: ${ret}",
			ret)
	}
	conn.handle = conn.server_fd.fd
	conn.owns_socket = true
	if iplen == 4 {
		conn.ip = '${ip[0]}.${ip[1]}.${ip[2]}.${ip[3]}'
	}
	return conn
}

// do_handshake_loop drives the non-blocking TLS server handshake to completion
// (or `deadline`). It never calls shutdown: on any error it just returns, leaving
// cleanup to the caller. server_handshake wraps it for the synchronous accept
// path (self-shutdown on error); the threaded server path (complete_handshake)
// lets its worker defer own the single shutdown instead.
fn (mut conn SSLConn) do_handshake_loop(deadline time.Time) ! {
	mut ret := C.mbedtls_ssl_handshake(&conn.ssl)
	for ret != 0 {
		match ret {
			C.MBEDTLS_ERR_SSL_WANT_READ {
				conn.wait_for_read(ssl_remaining_timeout(deadline))!
			}
			C.MBEDTLS_ERR_SSL_WANT_WRITE {
				conn.wait_for_write(ssl_remaining_timeout(deadline))!
			}
			else {
				return error_with_code('net.mbedtls SSLListener.accept, mbedtls_ssl_handshake failed 1; handshake ret: ${ret}',
					ret)
			}
		}

		ret = C.mbedtls_ssl_handshake(&conn.ssl)
	}
}

fn (mut conn SSLConn) server_handshake(timeout time.Duration) ! {
	deadline := ssl_timeout_deadline(timeout)
	conn.do_handshake_loop(deadline) or {
		conn.shutdown() or {
			$if trace_ssl ? {
				eprintln('${@METHOD} shutdown ---> res: ${err}')
			}
		}
		return err
	}
}

// accept_with_timeout waits up to `timeout` for a new client before accepting it.
pub fn (mut l SSLListener) accept_with_timeout(timeout time.Duration) !&SSLConn {
	return l.accept_with_timeouts(timeout, timeout)
}

// accept_raw_with_timeout waits up to `accept_timeout` for a new client, accepts
// the raw TCP connection and sets up its (non-blocking) SSL context, but does NOT
// perform the TLS handshake. The returned conn is non-blocking with a non-blocking
// bio; the caller must run conn.complete_handshake to finish negotiation. This lets
// the threaded server accept on one thread and handshake on a worker thread.
pub fn (mut l SSLListener) accept_raw_with_timeout(accept_timeout time.Duration) !&SSLConn {
	wait_for(l.server_fd.fd, .read, accept_timeout)!
	mut conn := l.accept_tcp_connection()!

	C.mbedtls_ssl_init(&conn.ssl)
	C.mbedtls_ssl_config_init(&conn.conf)
	net.set_blocking(conn.handle, false) or {
		conn.shutdown() or {}
		return err
	}
	ret := C.mbedtls_ssl_setup(&conn.ssl, l.current_conf())
	if ret != 0 {
		conn.shutdown() or {}
		return error_with_code('net.mbedtls SSLListener.accept, mbedtls_ssl_setup SSL setup failed ret: ${ret}',
			ret)
	}

	C.v_mbedtls_ssl_set_bio_nonblocking(&conn.ssl, &conn.server_fd)
	return conn
}

// complete_handshake finishes the TLS server handshake on a conn returned by
// accept_raw_with_timeout, waiting up to `timeout`, then restores blocking mode
// and the blocking bio. It never calls shutdown: on any error it returns and the
// caller owns cleanup (so the conn is shut down exactly once, by the caller).
pub fn (mut conn SSLConn) complete_handshake(timeout time.Duration) ! {
	deadline := ssl_timeout_deadline(timeout)
	conn.do_handshake_loop(deadline)!
	net.set_blocking(conn.handle, true)!
	C.mbedtls_ssl_set_bio(&conn.ssl, &conn.server_fd, C.mbedtls_net_send, C.mbedtls_net_recv,
		C.v_mbedtls_net_recv_timeout)
}

// accept_with_timeouts waits up to `accept_timeout` for a new client, then
// waits up to `handshake_timeout` for the TLS server handshake to complete.
pub fn (mut l SSLListener) accept_with_timeouts(accept_timeout time.Duration, handshake_timeout time.Duration) !&SSLConn {
	mut conn := l.accept_raw_with_timeout(accept_timeout)!
	conn.complete_handshake(handshake_timeout) or {
		conn.shutdown() or {}
		return err
	}
	return conn
}

@[params]
pub struct SSLConnectConfig {
pub:
	verify   string // the path to a rootca.pem file, containing trusted CA certificate(s)
	cert     string // the path to a cert.pem file, containing client certificate(s) for the request
	cert_key string // the path to a key.pem file, containing private keys for the client certificate(s)
	validate bool   // set this to true, if you want to stop requests, when their certificates are found to be invalid

	in_memory_verification bool // if true, verify, cert, and cert_key are read from memory, not from a file

	get_certificate ?fn (mut SSLListener, string) !&SSLCerts

	read_timeout time.Duration = default_mbedtls_client_read_timeout // the SSL client read timeout

	alpn_protocols []string // the list of ALPN protocols to advertise, e.g. ['h2', 'http/1.1']; empty means no ALPN extension is sent

	// Optional TLS protocol-version bounds (mbedtls_ssl_protocol_version values:
	// 0x0303 = TLS 1.2, 0x0304 = TLS 1.3). 0 = mbedTLS default (negotiate the
	// highest mutually supported). Cap max to TLS 1.2 for peers that mishandle a
	// mbedTLS 1.3 handshake (e.g. some FTPS servers under PROT P).
	max_tls_version u16
	min_tls_version u16
	// DTLS handshake retransmission window (dtls.c.v). 0 ⇒ mbedTLS / RFC 6347
	// default (1 s … 60 s). Set a bound to fail fast on a dial to an unbound peer
	// (hermetic tests); leave 0 in production.
	dtls_handshake_min_ms u32
	dtls_handshake_max_ms u32
	// is_server configures the SSLConn for the SERVER role: the handshake it
	// performs is the server side (MBEDTLS_SSL_IS_SERVER), `cert`/`cert_key` are
	// the SERVER's identity, and `verify` is the CLIENT CA. This is what
	// accept_conn (the explicit-upgrade / STARTTLS path) needs and what
	// SSLListener does not cover, because a listener owns the socket it bound
	// and an upgrade happens on a socket that was already accepted.
	is_server bool
	// TLS session resumption (session.c.v). Client: keep_session keeps this
	// connection's session for SSLConn.session() (TLS 1.3: the newest ticket);
	// resume offers a saved session before the handshake (connect / dial) —
	// the same SSLSession may be offered on any number of connections.
	// Server: session_store shares one session cache and ticket key between
	// server-role connections, and SSLConn.resumed() reads the result.
	keep_session  bool
	resume        &SSLSession      = unsafe { nil }
	session_store &SSLSessionStore = unsafe { nil }
	// renegotiation: a client accepts a TLS 1.2 renegotiation the server starts
	// (a HelloRequest; web servers ask for a client certificate this way). Only
	// with a server that supports secure renegotiation (RFC 5746) and presents
	// the certificate of the first handshake again. Off by default: the
	// renegotiation runs inside a read and WRITES, so set it only on a
	// connection that one thread reads and writes. Off, or refused, the server
	// gets a no_renegotiation alert and renegotiation_refused() reports it.
	// TLS 1.3 has no renegotiation. No effect in the server role.
	renegotiation bool
}

fn ssl_read_timeout_ms(timeout time.Duration) u32 {
	if timeout <= 0 || timeout == net.infinite_timeout {
		return 0
	}
	timeout_ms := timeout.milliseconds()
	if timeout_ms > i64(max_u32) {
		return max_u32
	}
	return u32(timeout_ms)
}

fn ssl_listener_read_timeout(config SSLConnectConfig) time.Duration {
	if config.read_timeout == default_mbedtls_client_read_timeout {
		return default_mbedtls_server_read_timeout
	}
	return config.read_timeout
}

fn ssl_timeout_deadline(timeout time.Duration) time.Time {
	if timeout <= 0 || timeout == net.infinite_timeout {
		return time.unix(0)
	}
	return time.now().add(timeout)
}

fn ssl_remaining_timeout(deadline time.Time) time.Duration {
	if deadline.unix() == 0 {
		return net.infinite_timeout
	}
	remaining := deadline - time.now()
	if remaining <= 0 {
		return time.nanosecond
	}
	return remaining
}

// read_timeout returns the current SSL read timeout.
pub fn (s &SSLConn) read_timeout() time.Duration {
	return s.read_timeout
}

// set_read_timeout sets the SSL read timeout for subsequent operations.
pub fn (mut s SSLConn) set_read_timeout(timeout time.Duration) {
	s.read_timeout = timeout
	s.duration = timeout
	C.mbedtls_ssl_conf_read_timeout(&s.conf, ssl_read_timeout_ms(timeout))
}

// new_ssl_conn returns a new SSLConn with the given config.
pub fn new_ssl_conn(config SSLConnectConfig) !&SSLConn {
	$if trace_ssl ? {
		eprintln(@METHOD)
	}
	mut conn := &SSLConn{
		config:       config
		duration:     config.read_timeout
		read_timeout: config.read_timeout
	}
	conn.init()!
	return conn
}

// new_ssl_server_conn returns a new SERVER-role SSLConn with the given config,
// ready for accept_conn over a socket this process has already accepted (the
// explicit-upgrade path: SMTP/IMAP STARTTLS, RFC 3207 / RFC 9051 §6.2.1).
//
// `config.cert` / `config.cert_key` are the SERVER's identity and are REQUIRED
// — the same precondition SSLListener.init enforces, checked here for the same
// reason: a server that reaches the handshake with no certificate fails with an
// mbedTLS internal code that says nothing about what the operator got wrong.
// `config.verify` (with `config.validate`) is the CLIENT CA for mutual TLS.
pub fn new_ssl_server_conn(config SSLConnectConfig) !&SSLConn {
	$if trace_ssl ? {
		eprintln(@METHOD)
	}
	if config.cert == '' || config.cert_key == '' {
		return error('net.mbedtls new_ssl_server_conn, no certificate or key provided')
	}
	if config.validate && config.verify == '' {
		return error('net.mbedtls new_ssl_server_conn, no client CA provided')
	}
	mut conn := &SSLConn{
		config:       SSLConnectConfig{
			...config
			is_server: true
		}
		duration:     config.read_timeout
		read_timeout: config.read_timeout
	}
	conn.init()!
	return conn
}

// accept_conn performs the SERVER side of the TLS handshake over an EXISTING,
// already-accepted TCP connection, the mirror of `connect` (which performs the
// client side over an existing TCP connection). It is the third combination
// this module needs and the one it did not have: SSLListener.accept does the
// server handshake only on a socket the listener itself bound, and an upgrade
// by definition happens on a socket that was accepted in the clear and has
// already carried cleartext application traffic.
//
// No hostname is set: a server sends no SNI and has no peer name to verify.
// The connection is NOT owned (owns_socket stays false) — the caller keeps the
// net.TcpConn and closes the file descriptor with it, exactly as after connect.
pub fn (mut s SSLConn) accept_conn(mut tcp_conn net.TcpConn) ! {
	$if trace_ssl ? {
		eprintln(@METHOD)
	}
	if s.opened {
		return error('net.mbedtls SSLConn.accept_conn, ssl connection was already open')
	}
	if !s.config.is_server {
		return error('net.mbedtls SSLConn.accept_conn, this SSLConn is client-role; build it with new_ssl_server_conn')
	}
	s.handle = tcp_conn.sock.handle
	s.set_read_timeout(tcp_conn.read_timeout())
	s.server_fd.fd = s.handle
	C.mbedtls_ssl_set_bio(&s.ssl, &s.server_fd, C.mbedtls_net_send, C.mbedtls_net_recv,
		C.v_mbedtls_net_recv_timeout)
	// WANT_READ/WANT_WRITE are not errors -- mbedtls's own docs require every
	// caller to retry the handshake call on them. On this blocking BIO each
	// retry's internal recv already blocks up to read_timeout (via
	// mbedtls_net_recv_timeout), so a client that opened the connection and
	// then went silent surfaces as MBEDTLS_ERR_SSL_TIMEOUT rather than
	// spinning here forever.
	mut ret := C.mbedtls_ssl_handshake(&s.ssl)
	for ret == C.MBEDTLS_ERR_SSL_WANT_READ || ret == C.MBEDTLS_ERR_SSL_WANT_WRITE {
		ret = C.mbedtls_ssl_handshake(&s.ssl)
	}
	if ret != 0 {
		return error_with_code('net.mbedtls SSLConn.accept_conn, mbedtls_ssl_handshake failed; ret: ${ret}',
			ret)
	}
	s.session_handshake_done()
	s.opened = true
}

// Select operation
enum Select {
	read
	write
	except
}

// close terminates the ssl connection and does cleanup
pub fn (mut s SSLConn) close() ! {
	s.shutdown()!
}

// close_notify sends a TLS close-notify alert to the peer (a clean, in-protocol
// stream termination) WITHOUT freeing the connection. Some peers — e.g. an FTPS
// data channel under PROT P — treat a missing close-notify as a truncated
// transfer, so callers send this after the final write, before close().
// Best-effort: the return is the mbedtls status (0 on success), ignorable.
pub fn (mut s SSLConn) close_notify() int {
	if !s.opened {
		return 0
	}
	return C.mbedtls_ssl_close_notify(&s.ssl)
}

// shutdown terminates the ssl connection and does cleanup
pub fn (mut s SSLConn) shutdown() ! {
	$if trace_ssl ? {
		eprintln(@METHOD)
	}
	if !s.opened {
		return error('net.mbedtls SSLConn.shutdown, connection was not open')
	}
	// Mark closed before freeing so a second shutdown (e.g. a worker defer racing
	// close_idle) is a harmless no-op rather than a double-free of the mbedtls
	// contexts below.
	s.opened = false
	if unsafe { s.certs != nil } {
		C.mbedtls_x509_crt_free(&s.certs.cacert)
		C.mbedtls_x509_crt_free(&s.certs.client_cert)
		C.mbedtls_pk_free(&s.certs.client_key)
	}
	C.mbedtls_ssl_free(&s.ssl)
	C.mbedtls_ssl_config_free(&s.conf)
	free_rng(mut s.ctr_drbg, mut s.entropy)
	s.session_free()
	if s.alpn_list != unsafe { nil } {
		unsafe {
			C.free(s.alpn_list)
			s.alpn_list = nil
		}
	}
	if s.owns_socket {
		net.shutdown(s.handle)
		net.close(s.handle)!
	}
}

// negotiated_alpn returns the ALPN protocol selected during the TLS
// handshake (e.g. 'h2' or 'http/1.1'), or an empty string if no protocol
// was negotiated.
pub fn (s &SSLConn) negotiated_alpn() string {
	// mbedtls_ssl_get_alpn_protocol returns a `const char *`; cast away const
	// for V, since we only read from it (and copy it below).
	p := &char(C.mbedtls_ssl_get_alpn_protocol(&s.ssl))
	if p == unsafe { nil } {
		return ''
	}
	return unsafe { cstring_to_vstring(p) }
}

// connect to server using mbedtls
fn (mut s SSLConn) init() ! {
	$if trace_ssl ? {
		eprintln(@METHOD)
	}
	C.mbedtls_net_init(&s.server_fd)
	C.mbedtls_ssl_init(&s.ssl)
	C.mbedtls_ssl_config_init(&s.conf)
	init_rng(mut s.ctr_drbg, mut s.entropy)!
	mut ret := 0
	role := if s.config.is_server { C.MBEDTLS_SSL_IS_SERVER } else { C.MBEDTLS_SSL_IS_CLIENT }
	ret = C.mbedtls_ssl_config_defaults(&s.conf, role, C.MBEDTLS_SSL_TRANSPORT_STREAM,
		C.MBEDTLS_SSL_PRESET_DEFAULT)
	if ret != 0 {
		return error_with_code('net.mbedtls SSLConn.init, mbedtls_ssl_config_defaults failed to set SSL configuration ret: ${ret}',
			ret)
	}
	// Optional protocol-version bounds (e.g. cap to TLS 1.2 for FTPS peers that
	// crash on a mbedTLS 1.3 handshake). Applied after config_defaults.
	if s.config.max_tls_version != 0 {
		C.mbedtls_ssl_conf_max_tls_version(&s.conf, int(s.config.max_tls_version))
	}
	if s.config.min_tls_version != 0 {
		C.mbedtls_ssl_conf_min_tls_version(&s.conf, int(s.config.min_tls_version))
	}
	$if trace_mbedtls_timeouts ? {
		dump(s.read_timeout)
	}
	s.set_read_timeout(s.read_timeout)

	unsafe {
		C.mbedtls_ssl_conf_rng(&s.conf, C.mbedtls_ctr_drbg_random, &s.ctr_drbg)
	}

	// Advertise ALPN protocols (e.g. ['h2', 'http/1.1']) when requested.
	// mbedtls expects a NUL-terminated array of NUL-terminated C strings, and
	// keeps the pointer without copying, so both the array and the backing
	// strings must outlive the config. The strings live in s.config; the array
	// is allocated here and freed in shutdown().
	if s.config.alpn_protocols.len > 0 {
		n := s.config.alpn_protocols.len
		s.alpn_list = unsafe { &&char(C.malloc(isize((n + 1) * int(sizeof(voidptr))))) }
		if s.alpn_list == unsafe { nil } {
			return error('net.mbedtls SSLConn.init, failed to allocate ALPN list')
		}
		unsafe {
			for i, proto in s.config.alpn_protocols {
				s.alpn_list[i] = &char(proto.str)
			}
			s.alpn_list[n] = &char(0)
		}
		ret = C.mbedtls_ssl_conf_alpn_protocols(&s.conf, voidptr(s.alpn_list))
		if ret != 0 {
			return error_with_code('net.mbedtls SSLConn.init, mbedtls_ssl_conf_alpn_protocols failed ret: ${ret}',
				ret)
		}
	}
	if s.config.verify != '' || s.config.cert != '' || s.config.cert_key != '' {
		s.certs = &SSLCerts{}
		C.mbedtls_x509_crt_init(&s.certs.cacert)
		C.mbedtls_x509_crt_init(&s.certs.client_cert)
		C.mbedtls_pk_init(&s.certs.client_key)
	}

	if s.config.in_memory_verification {
		if s.config.verify != '' {
			ret = C.mbedtls_x509_crt_parse(&s.certs.cacert, s.config.verify.str,

				s.config.verify.len + 1)
		}
		if s.config.cert != '' {
			ret = C.mbedtls_x509_crt_parse(&s.certs.client_cert, s.config.cert.str,

				s.config.cert.len + 1)
		}
		if s.config.cert_key != '' {
			unsafe {
				ret = C.mbedtls_pk_parse_key(&s.certs.client_key, s.config.cert_key.str,

					s.config.cert_key.len + 1, 0, 0, C.mbedtls_ctr_drbg_random, &s.ctr_drbg)
			}
		}
	} else {
		if s.config.verify != '' {
			ret = C.mbedtls_x509_crt_parse_file(&s.certs.cacert, &char(s.config.verify.str))
		}
		if s.config.cert != '' {
			ret = C.mbedtls_x509_crt_parse_file(&s.certs.client_cert, &char(s.config.cert.str))
		}
		if s.config.cert_key != '' {
			unsafe {
				ret = C.mbedtls_pk_parse_keyfile(&s.certs.client_key, &char(s.config.cert_key.str),
					0, C.mbedtls_ctr_drbg_random, &s.ctr_drbg)
			}
		}
	}
	if ret < 0 {
		return error_with_code('net.mbedtls SSLConn.init, failed to set certificates, ret: ${ret}',
			ret)
	}

	if unsafe { s.certs != nil } {
		C.mbedtls_ssl_conf_ca_chain(&s.conf, &s.certs.cacert, 0)
		// An own certificate only when the caller gave one (cert AND key). With
		// only `verify` set, client_cert/client_key are initialized but EMPTY:
		// configured as the client's identity, mbedtls answers a server's
		// CertificateRequest by failing the handshake (-28160) instead of
		// sending an empty Certificate message — every CA-pinned call to a
		// server that requests an optional client certificate (kube-apiserver)
		// failed (cx-home/v#78).
		if s.config.cert != '' && s.config.cert_key != '' {
			ret = C.mbedtls_ssl_conf_own_cert(&s.conf, &s.certs.client_cert, &s.certs.client_key)
			if ret != 0 {
				return error_with_code('net.mbedtls SSLConn.init, mbedtls_ssl_conf_own_cert failed ret: ${ret}',
					ret)
			}
		}
	}

	if s.config.validate {
		C.mbedtls_ssl_conf_authmode(&s.conf, C.MBEDTLS_SSL_VERIFY_REQUIRED)
	} else if s.config.is_server {
		// A server's authmode governs whether it REQUESTS a client certificate.
		// VERIFY_NONE, not VERIFY_OPTIONAL: OPTIONAL still sends a
		// CertificateRequest, so an ordinary (non-mTLS) server would ask every
		// client for a certificate it has already decided not to check — which
		// breaks clients that treat the request as mandatory and tells a peer
		// nothing true about this server's policy.
		C.mbedtls_ssl_conf_authmode(&s.conf, C.MBEDTLS_SSL_VERIFY_NONE)
	} else {
		C.mbedtls_ssl_conf_authmode(&s.conf, C.MBEDTLS_SSL_VERIFY_OPTIONAL)
	}

	s.session_conf_init()!

	if s.config.renegotiation && !s.config.is_server {
		C.mbedtls_ssl_conf_renegotiation(&s.conf, C.MBEDTLS_SSL_RENEGOTIATION_ENABLED)
	}

	ret = C.mbedtls_ssl_setup(&s.ssl, &s.conf)
	if ret != 0 {
		return error_with_code('net.mbedtls SSLConn.init, mbedtls_ssl_setup failed to setup SSL connection ret: ${ret}',
			ret)
	}
}

// set_client_bio points mbedtls at the connection's socket (connect / dial).
fn (mut s SSLConn) set_client_bio() {
	if s.config.renegotiation {
		C.v_mbedtls_client_bio_set(&s.ssl, &s.server_fd, &s.client_bio)
		return
	}
	C.mbedtls_ssl_set_bio(&s.ssl, &s.server_fd, C.mbedtls_net_send, C.mbedtls_net_recv,
		C.v_mbedtls_net_recv_timeout)
}

// arm_client_bio starts the read timeout for one read or write: every receive
// mbedtls makes inside it is held to that one deadline.
fn (mut s SSLConn) arm_client_bio() {
	if s.config.renegotiation {
		C.v_mbedtls_client_bio_deadline(&s.client_bio, ssl_read_timeout_ms(s.duration))
	}
}

// renegotiation_refused reports that the last thing the server sent is a
// request to renegotiate TLS 1.2 which this client refused, with nothing after
// it: read when a read ends with no data, it tells why.
pub fn (s &SSLConn) renegotiation_refused() bool {
	return s.opened && C.v_mbedtls_ssl_hello_request_last(&s.ssl) == 1
}

// in_renegotiation reports that a renegotiation has begun and not ended: after
// a failed read, that the read failed in it.
pub fn (s &SSLConn) in_renegotiation() bool {
	return s.opened && C.v_mbedtls_ssl_in_renegotiation(&s.ssl) == 1
}

// connect sets up an ssl connection on an existing TCP connection
pub fn (mut s SSLConn) connect(mut tcp_conn net.TcpConn, hostname string) ! {
	$if trace_ssl ? {
		eprintln('${@METHOD} hostname: ${hostname}')
	}
	if s.opened {
		return error('net.mbedtls SSLConn.connect, ssl connection was already open')
	}
	s.handle = tcp_conn.sock.handle
	s.set_read_timeout(tcp_conn.read_timeout())
	mut ret := C.mbedtls_ssl_set_hostname(&s.ssl, &char(hostname.str))
	if ret != 0 {
		return error_with_code('net.mbedtls SSLConn.connect, mbedtls_ssl_set_hostname failed to set hostname',
			ret)
	}
	s.session_offer()!
	s.server_fd.fd = s.handle
	s.set_client_bio()
	ret = C.mbedtls_ssl_handshake(&s.ssl)
	// WANT_READ/WANT_WRITE are not errors -- mbedtls's own docs require every
	// caller to retry the handshake call on them. On this blocking BIO each
	// retry's internal recv already blocks up to read_timeout (via
	// mbedtls_net_recv_timeout), so a genuinely stalled peer still surfaces
	// as MBEDTLS_ERR_SSL_TIMEOUT rather than spinning here forever.
	for ret == C.MBEDTLS_ERR_SSL_WANT_READ || ret == C.MBEDTLS_ERR_SSL_WANT_WRITE {
		ret = C.mbedtls_ssl_handshake(&s.ssl)
	}
	if ret != 0 {
		return error_with_code('net.mbedtls SSLConn.connect, mbedtls_ssl_handshake failed 2; ret: ${ret}',
			ret)
	}
	s.opened = true
}

// dial opens an ssl connection on hostname:port
pub fn (mut s SSLConn) dial(hostname string, port int) ! {
	$if trace_ssl ? {
		eprintln('${@METHOD} hostname: ${hostname} | port: ${port}')
	}
	if s.opened {
		return error('net.mbedtls SSLConn.dial, the ssl connection was already open')
	}
	mut connected := false
	defer {
		if !connected {
			if unsafe { s.certs != nil } {
				C.mbedtls_x509_crt_free(&s.certs.cacert)
				C.mbedtls_x509_crt_free(&s.certs.client_cert)
				C.mbedtls_pk_free(&s.certs.client_key)
				s.certs = unsafe { nil }
			}
			C.mbedtls_net_free(&s.server_fd)
			C.mbedtls_ssl_free(&s.ssl)
			C.mbedtls_ssl_config_free(&s.conf)
			free_rng(mut s.ctr_drbg, mut s.entropy)
			s.handle = 0
			s.owns_socket = false
		}
	}
	s.owns_socket = true

	mut ret := C.mbedtls_ssl_set_hostname(&s.ssl, &char(hostname.str))
	if ret != 0 {
		return error_with_code('net.mbedtls SSLConn.dial, failed to set hostname', ret)
	}
	s.session_offer()!

	port_str := port.str()
	ret = C.mbedtls_net_connect(&s.server_fd, &char(hostname.str), &char(port_str.str),
		C.MBEDTLS_NET_PROTO_TCP)
	if ret != 0 {
		return error_with_code('net.mbedtls SSLConn.dial, failed to connect to host', ret)
	}
	s.set_client_bio()
	s.handle = s.server_fd.fd
	ret = C.mbedtls_ssl_handshake(&s.ssl)
	// See the identical retry loop in SSLConn.connect() above for why
	// WANT_READ/WANT_WRITE must be retried rather than treated as fatal.
	for ret == C.MBEDTLS_ERR_SSL_WANT_READ || ret == C.MBEDTLS_ERR_SSL_WANT_WRITE {
		ret = C.mbedtls_ssl_handshake(&s.ssl)
	}
	if ret != 0 {
		return error_with_code('net.mbedtls SSLConn.dial, mbedtls_ssl_handshake failed 3; ret: ${ret}',
			ret)
	}
	s.opened = true
	connected = true
}

// addr retrieves the local ip address and port number for this connection
pub fn (s &SSLConn) addr() !net.Addr {
	return net.addr_from_socket_handle(s.handle)
}

// peer_addr retrieves the ip address and port number used by the peer
pub fn (s &SSLConn) peer_addr() !net.Addr {
	return net.peer_addr_from_socket_handle(s.handle)
}

// socket_read_into_ptr reads `len` bytes into `buf`
pub fn (mut s SSLConn) socket_read_into_ptr(buf_ptr &u8, len int) !int {
	mut res := 0
	$if trace_ssl ? {
		defer(fn) {
			if len > 0 {
				eprintln('${@METHOD} res: ${res}: buf_ptr: ${voidptr(buf_ptr):x}, len: ${len}, hex: ${unsafe { buf_ptr.vbytes(len).hex() }} data: `${unsafe { buf_ptr.vstring_with_len(len) }}`')
			}
		}
	}

	deadline := ssl_timeout_deadline(s.duration)
	s.arm_client_bio()
	// s.wait_for_read(deadline - time.now())!
	for {
		res = C.mbedtls_ssl_read(&s.ssl, buf_ptr, len)
		if res > 0 {
			return res
		} else if res == 0 {
			$if trace_ssl ? {
				eprintln('${@METHOD} ---> res: io.Eof')
			}
			return io.Eof{}
		} else {
			match res {
				C.MBEDTLS_ERR_SSL_WANT_READ {
					s.wait_for_read(ssl_remaining_timeout(deadline)) or {
						$if trace_ssl ? {
							eprintln('${@METHOD} ---> res: ${err}, C.MBEDTLS_ERR_SSL_WANT_READ')
						}
						return err
					}
				}
				C.MBEDTLS_ERR_SSL_WANT_WRITE {
					s.wait_for_write(ssl_remaining_timeout(deadline)) or {
						$if trace_ssl ? {
							eprintln('${@METHOD} ---> res: ${err}, C.MBEDTLS_ERR_SSL_WANT_WRITE')
						}
						return err
					}
				}
				C.MBEDTLS_ERR_SSL_RECEIVED_NEW_SESSION_TICKET {
					// TLS 1.3 servers can deliver tickets asynchronously while the
					// connection is otherwise healthy. Keep reading application data
					// (after keeping the ticket, when keep_session asked for it).
					s.session_keep_ticket()
					continue
				}
				C.MBEDTLS_ERR_SSL_PEER_CLOSE_NOTIFY {
					$if trace_ssl ? {
						eprintln('${@METHOD} ---> res: 0 C.MBEDTLS_ERR_SSL_PEER_CLOSE_NOTIFY')
					}
					return 0
				}
				C.MBEDTLS_ERR_SSL_TIMEOUT {
					$if trace_ssl ? {
						eprintln('${@METHOD} ---> res: C.MBEDTLS_ERR_SSL_TIMEOUT')
					}
					return error_with_code('net.mbedtls SSLConn.socket_read_into_ptr, did not receive any data within ${s.read_timeout.milliseconds()}ms. Use conn.set_read_timeout(...) to increase the timeout',
						res)
				}
				else {
					$if trace_ssl ? {
						eprintln('${@METHOD} ---> res: could not read using SSL')
					}
					return error_with_code('net.mbedtls SSLConn.socket_read_into_ptr, could not read using SSL',
						res)
				}
			}
		}
	}
	// Dead code, just to satisfy the compiler:
	return error('net.mbedtls SSLConn.socket_read_into_ptr, unknown error')
}

// read reads data from the ssl connection into `buffer`
pub fn (mut s SSLConn) read(mut buffer []u8) !int {
	$if trace_ssl ? {
		eprintln('${@METHOD} buffer.len: ${buffer.len}')
	}
	return s.socket_read_into_ptr(&u8(buffer.data), buffer.len)
}

// write_ptr writes `len` bytes from `bytes` to the ssl connection
pub fn (mut s SSLConn) write_ptr(bytes &u8, len int) !int {
	mut total_sent := 0
	$if trace_ssl ? {
		defer(fn) {
			eprintln('${@METHOD} total_sent: ${total_sent}, bytes: ${voidptr(bytes):x}, len: ${len}, hex: ${unsafe { bytes.vbytes(len).hex() }}, data:-=-=-=-\n${unsafe { bytes.vstring_with_len(len) }}\n-=-=-=-')
		}
	}

	s.last_write_sent = 0
	deadline := ssl_timeout_deadline(s.duration)
	s.arm_client_bio()
	unsafe {
		mut ptr_base := bytes
		for total_sent < len {
			ptr := ptr_base + total_sent
			remaining := len - total_sent
			mut sent := C.mbedtls_ssl_write(&s.ssl, ptr, remaining)
			if sent <= 0 {
				// The write did not fully complete; a retryable error can leave a
				// record partially flushed, so the sent count is no longer
				// provable. Mark it indeterminate (a later full success below
				// resets it to the exact length).
				s.last_write_sent = -1
				match sent {
					C.MBEDTLS_ERR_SSL_WANT_READ {
						s.wait_for_read(ssl_remaining_timeout(deadline))!
						continue
					}
					C.MBEDTLS_ERR_SSL_WANT_WRITE {
						s.wait_for_write(ssl_remaining_timeout(deadline))!
						continue
					}
					else {
						$if trace_ssl ? {
							eprintln('${@METHOD} ---> res: could not write SSL, sent: ${sent}')
						}
						return error_with_code('net.mbedtls SSLConn.write_ptr, could not write using SSL',
							sent)
					}
				}
			}
			total_sent += sent
			s.last_write_sent = total_sent
		}
	}
	return total_sent
}

// write writes data from `bytes` to the ssl connection
pub fn (mut s SSLConn) write(bytes []u8) !int {
	return s.write_ptr(&u8(bytes.data), bytes.len)
}

// write_string writes a string to the ssl connection
pub fn (mut s SSLConn) write_string(str string) !int {
	$if trace_ssl ? {
		eprintln('${@METHOD} str: ${str}')
	}
	return s.write_ptr(str.str, str.len)
}

// Select waits for an io operation (specified by parameter `test`) to be available.
// net.poll_ready (poll(2)) underneath, so a descriptor >= FD_SETSIZE (1024) waits
// like any other — select(2) refused it on macOS (EINVAL) and overflowed its
// fd_set on glibc (cx-home/v#30). A signal retries with the time left; the
// bound elapsing is net.err_timed_out.
fn select(handle int, test Select, timeout time.Duration) !bool {
	$if trace_ssl ? {
		eprintln('${@METHOD} handle: ${handle}, timeout: ${timeout}')
	}
	what := match test {
		.read { net.PollFor.read }
		.write { net.PollFor.write }
		.except { net.PollFor.except }
	}

	is_infinite := timeout <= 0 || timeout == net.infinite_timeout
	deadline := ssl_timeout_deadline(timeout)
	mut remaining := if is_infinite { net.infinite_timeout } else { timeout }
	for {
		ready := net.poll_ready(handle, what, remaining) or {
			if err.code() == C.EINTR {
				if !is_infinite {
					remaining = ssl_remaining_timeout(deadline)
				}
				continue
			}
			return error_with_code('net.mbedtls select, failed: ${err.msg()}', err.code())
		}
		if !ready {
			return net.err_timed_out
		}
		$if trace_ssl ? {
			eprintln('${@METHOD} ---> ready')
		}
		return true
	}
	return net.err_timed_out
}

// wait_for wraps the common wait code
fn wait_for(handle int, what Select, timeout time.Duration) ! {
	ready := select(handle, what, timeout)!
	if ready {
		return
	}

	return net.err_timed_out
}

// wait_for_write waits for a write io operation to be available. Pure
// raw-socket select() on s.handle — never touches the TLS context, so it is
// safe to call without holding any lock that guards concurrent access to the
// context itself (see h2_pooled_transport.v).
pub fn (mut s SSLConn) wait_for_write(timeout time.Duration) ! {
	return wait_for(s.handle, .write, timeout)
}

// wait_for_read waits for a read io operation to be available. Pure
// raw-socket select() on s.handle — never touches the TLS context, so it is
// safe to call without holding any lock that guards concurrent access to the
// context itself (see h2_pooled_transport.v).
pub fn (mut s SSLConn) wait_for_read(timeout time.Duration) ! {
	return wait_for(s.handle, .read, timeout)
}
