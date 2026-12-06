module mbedtls

// TLS session resumption (https://github.com/cx-home/cx-platform-net/issues/30).
//
// Client: SSLConnectConfig.keep_session keeps the connection's session (TLS
// 1.2: the one negotiated by the handshake; TLS 1.3: the newest ticket the
// server sent), SSLConn.session() hands out a copy of it, and
// SSLConnectConfig.resume offers a saved session before the handshake of a
// later connection — the same SSLSession may be offered any number of times
// (an FTPS control channel's session on each data channel).
//
// Server: SSLConnectConfig.session_store shares one session cache and one
// ticket key between server-role SSLConns, and SSLConn.resumed() reports
// whether a connection's handshake resumed a session from that store.

#include <mbedtls/ssl_cache.h>
#include <mbedtls/ssl_ticket.h>
#insert "@VEXEROOT/vlib/net/mbedtls/mbedtls_session.h"

@[typedef]
pub struct C.mbedtls_ssl_session {}

@[typedef]
pub struct C.mbedtls_ssl_cache_context {}

@[typedef]
pub struct C.mbedtls_ssl_ticket_context {}

fn C.mbedtls_ssl_session_init(&C.mbedtls_ssl_session)
fn C.mbedtls_ssl_session_free(&C.mbedtls_ssl_session)
fn C.mbedtls_ssl_get_session(&C.mbedtls_ssl_context, &C.mbedtls_ssl_session) i32
fn C.mbedtls_ssl_set_session(&C.mbedtls_ssl_context, &C.mbedtls_ssl_session) i32
fn C.mbedtls_ssl_get_version_number(&C.mbedtls_ssl_context) int
fn C.mbedtls_ssl_conf_tls13_enable_signal_new_session_tickets(&C.mbedtls_ssl_config, int)

fn C.mbedtls_ssl_cache_init(&C.mbedtls_ssl_cache_context)
fn C.mbedtls_ssl_cache_free(&C.mbedtls_ssl_cache_context)
fn C.mbedtls_ssl_ticket_init(&C.mbedtls_ssl_ticket_context)
fn C.mbedtls_ssl_ticket_setup(&C.mbedtls_ssl_ticket_context, fn (voidptr, &u8, usize) int, voidptr, int, u32) i32
fn C.mbedtls_ssl_ticket_free(&C.mbedtls_ssl_ticket_context)

fn C.v_mbedtls_session_hook_new(&C.mbedtls_ssl_config, &C.mbedtls_ssl_cache_context, &C.mbedtls_ssl_ticket_context) voidptr
fn C.v_mbedtls_session_hook_hit(voidptr) int
fn C.v_mbedtls_session_hook_free(voidptr)
fn C.v_mbedtls_ssl_session_copy(&C.mbedtls_ssl_session, &C.mbedtls_ssl_session) i32

// ssl_session_ticket_lifetime_s — how long a ticket from an SSLSessionStore
// is accepted (mbedtls_ssl_ticket_setup; the store's keys rotate on it too).
const ssl_session_ticket_lifetime_s = u32(86400)

// SSLSession is a saved TLS session, taken from a connection with
// SSLConn.session() and offered on a later one with
// SSLConnectConfig.resume. It owns its mbedtls_ssl_session; free() releases it.
@[heap]
pub struct SSLSession {
mut:
	session C.mbedtls_ssl_session
	freed   bool
}

fn new_ssl_session() &SSLSession {
	mut s := &SSLSession{}
	C.mbedtls_ssl_session_init(&s.session)
	return s
}

// copy returns an independent copy of the session.
fn (s &SSLSession) copy() !&SSLSession {
	if s.freed {
		return error('net.mbedtls SSLSession.copy, the session was freed')
	}
	mut c := new_ssl_session()
	ret := C.v_mbedtls_ssl_session_copy(&c.session, &s.session)
	if ret != 0 {
		c.free()
		return error_with_code('net.mbedtls SSLSession.copy, could not copy the session; ret: ${ret}',
			ret)
	}
	return c
}

// free releases the session's mbedTLS state. A second free is a no-op. A
// freed session must not be offered again.
pub fn (mut s SSLSession) free() {
	if s.freed {
		return
	}
	s.freed = true
	C.mbedtls_ssl_session_free(&s.session)
}

// SSLSessionStore is the server side of resumption: one session cache (TLS 1.2
// session ids) and one ticket key (TLS 1.2 and TLS 1.3 tickets) shared by
// every server-role SSLConn built with `session_store: store`. Thread-safe
// (mbedTLS locks the cache and the ticket context). free() releases it after
// the last connection on it is shut down.
@[heap]
pub struct SSLSessionStore {
mut:
	cache    C.mbedtls_ssl_cache_context
	ticket   C.mbedtls_ssl_ticket_context
	ctr_drbg C.mbedtls_ctr_drbg_context
	entropy  C.mbedtls_entropy_context
	freed    bool
}

// new_ssl_session_store returns a session store with a fresh ticket key.
pub fn new_ssl_session_store() !&SSLSessionStore {
	mut st := &SSLSessionStore{}
	init_rng(mut st.ctr_drbg, mut st.entropy)!
	C.mbedtls_ssl_cache_init(&st.cache)
	C.mbedtls_ssl_ticket_init(&st.ticket)
	ret := unsafe {
		C.mbedtls_ssl_ticket_setup(&st.ticket, C.mbedtls_ctr_drbg_random, &st.ctr_drbg,
			C.MBEDTLS_CIPHER_AES_256_GCM, ssl_session_ticket_lifetime_s)
	}
	if ret != 0 {
		st.free()
		return error_with_code('net.mbedtls new_ssl_session_store, mbedtls_ssl_ticket_setup failed; ret: ${ret}',
			ret)
	}
	return st
}

// free releases the store. A second free is a no-op.
pub fn (mut st SSLSessionStore) free() {
	if st.freed {
		return
	}
	st.freed = true
	C.mbedtls_ssl_ticket_free(&st.ticket)
	C.mbedtls_ssl_cache_free(&st.cache)
	free_rng(mut st.ctr_drbg, mut st.entropy)
}

// session_conf_init applies the session settings of s.config to s.conf: a
// client that keeps its session asks mbedTLS to report TLS 1.3 tickets; a
// server on a store gets its per-connection hook. Called from init() before
// mbedtls_ssl_setup.
fn (mut s SSLConn) session_conf_init() ! {
	if s.config.is_server {
		if s.config.session_store != unsafe { nil } {
			mut st := s.config.session_store
			if st.freed {
				return error('net.mbedtls SSLConn.init, the session store was freed')
			}
			s.session_hook = C.v_mbedtls_session_hook_new(&s.conf, &st.cache, &st.ticket)
			if s.session_hook == unsafe { nil } {
				return error('net.mbedtls SSLConn.init, failed to allocate the session hook')
			}
		}
	} else if s.config.keep_session {
		C.mbedtls_ssl_conf_tls13_enable_signal_new_session_tickets(&s.conf,
			C.MBEDTLS_SSL_TLS1_3_SIGNAL_NEW_SESSION_TICKETS_ENABLED)
	}
}

// session_offer offers config.resume on a client connection; called after the
// hostname is set and before the handshake. A session the server does not
// take back is a full handshake, as without it.
fn (mut s SSLConn) session_offer() ! {
	if s.config.is_server || s.config.resume == unsafe { nil } {
		return
	}
	r := s.config.resume
	if r.freed {
		return error('net.mbedtls SSLConn, the session offered in `resume` was freed')
	}
	ret := C.mbedtls_ssl_set_session(&s.ssl, &r.session)
	if ret != 0 {
		return error_with_code('net.mbedtls SSLConn, mbedtls_ssl_set_session failed; ret: ${ret}',
			ret)
	}
}

// session_keep_ticket keeps the newest TLS 1.3 ticket; called when a read
// returns MBEDTLS_ERR_SSL_RECEIVED_NEW_SESSION_TICKET.
fn (mut s SSLConn) session_keep_ticket() {
	if !s.config.keep_session {
		return
	}
	mut fresh := new_ssl_session()
	if C.mbedtls_ssl_get_session(&s.ssl, &fresh.session) != 0 {
		fresh.free()
		return
	}
	if s.kept_session != unsafe { nil } {
		s.kept_session.free()
	}
	s.kept_session = fresh
}

// session_handshake_done records the server-side resumption result.
fn (mut s SSLConn) session_handshake_done() {
	if s.session_hook != unsafe { nil } {
		s.was_resumed = C.v_mbedtls_session_hook_hit(s.session_hook) != 0
	}
}

// session_free releases the connection's session state (shutdown).
fn (mut s SSLConn) session_free() {
	if s.kept_session != unsafe { nil } {
		s.kept_session.free()
		s.kept_session = unsafe { nil }
	}
	if s.session_hook != unsafe { nil } {
		C.v_mbedtls_session_hook_free(s.session_hook)
		s.session_hook = unsafe { nil }
	}
}

// session returns a copy of the connection's session, to offer on a later
// connection with SSLConnectConfig.resume (client role, after the handshake,
// with `keep_session: true`). On TLS 1.2 it is the session the handshake
// negotiated (with its ticket, if the server sent one); on TLS 1.3 it is the
// newest ticket the server has sent so far — tickets arrive after the
// handshake and are taken in by read(), so read at least once first. The
// caller owns the copy (free()).
pub fn (mut s SSLConn) session() !&SSLSession {
	if s.config.is_server {
		return error('net.mbedtls SSLConn.session, a server-role connection has no session to offer')
	}
	if !s.config.keep_session {
		return error('net.mbedtls SSLConn.session, the connection was not built with keep_session: true')
	}
	if !s.opened {
		return error('net.mbedtls SSLConn.session, the connection is not open')
	}
	if s.kept_session == unsafe { nil } {
		if C.mbedtls_ssl_get_version_number(&s.ssl) == 0x0304 {
			return error('net.mbedtls SSLConn.session, no TLS 1.3 session ticket received yet (read from the connection first)')
		}
		mut kept := new_ssl_session()
		ret := C.mbedtls_ssl_get_session(&s.ssl, &kept.session)
		if ret != 0 {
			kept.free()
			return error_with_code('net.mbedtls SSLConn.session, mbedtls_ssl_get_session failed; ret: ${ret}',
				ret)
		}
		s.kept_session = kept
	}
	return s.kept_session.copy()
}

// resumed reports whether this server-role connection's handshake resumed a
// session from its SSLSessionStore (a session-id cache hit or an accepted
// ticket). False for a connection with no store and for client-role ones.
pub fn (s &SSLConn) resumed() bool {
	return s.was_resumed
}
