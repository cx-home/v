#ifndef V_NET_MBEDTLS_SESSION_H
#define V_NET_MBEDTLS_SESSION_H

// TLS session resumption support for net.mbedtls (SSLSessionStore,
// SSLConn.resumed(); https://github.com/cx-home/cx-platform-net/issues/30).
//
// A server-role SSLConn on an SSLSessionStore gets its own hook: the session
// cache and the ticket key are the store's (shared by every connection on
// it), and the hook wraps mbedtls_ssl_cache_get / mbedtls_ssl_ticket_parse so
// that a lookup that yields a session (TLS 1.2 session id or ticket; TLS 1.3
// ticket PSK) marks THIS connection as resumed. Public mbedTLS API only: each
// SSLConn has its own mbedtls_ssl_config, so the callbacks' context pointer
// can be per connection.

#include <stdlib.h>
#include <mbedtls/ssl_cache.h>
#include <mbedtls/ssl_ticket.h>
#include <mbedtls/platform_util.h>

typedef struct v_mbedtls_session_hook {
	mbedtls_ssl_cache_context *cache;
	mbedtls_ssl_ticket_context *ticket;
	int hit;
} v_mbedtls_session_hook;

static int v_mbedtls_hook_cache_get(void *data, unsigned char const *id, size_t id_len, mbedtls_ssl_session *session)
{
	v_mbedtls_session_hook *h = (v_mbedtls_session_hook *) data;
	int ret = mbedtls_ssl_cache_get(h->cache, id, id_len, session);
	if (ret == 0) {
		h->hit = 1;
	}
	return ret;
}

static int v_mbedtls_hook_cache_set(void *data, unsigned char const *id, size_t id_len, const mbedtls_ssl_session *session)
{
	v_mbedtls_session_hook *h = (v_mbedtls_session_hook *) data;
	return mbedtls_ssl_cache_set(h->cache, id, id_len, session);
}

static int v_mbedtls_hook_ticket_write(void *p_ticket, const mbedtls_ssl_session *session, unsigned char *start, const unsigned char *end, size_t *tlen, uint32_t *lifetime)
{
	v_mbedtls_session_hook *h = (v_mbedtls_session_hook *) p_ticket;
	return mbedtls_ssl_ticket_write(h->ticket, session, start, end, tlen, lifetime);
}

static int v_mbedtls_hook_ticket_parse(void *p_ticket, mbedtls_ssl_session *session, unsigned char *buf, size_t len)
{
	v_mbedtls_session_hook *h = (v_mbedtls_session_hook *) p_ticket;
	int ret = mbedtls_ssl_ticket_parse(h->ticket, session, buf, len);
	if (ret == 0) {
		h->hit = 1;
	}
	return ret;
}

// v_mbedtls_session_hook_new allocates a hook on the store's cache and ticket
// context and installs it on `conf` (server role). NULL on allocation failure.
static void *v_mbedtls_session_hook_new(mbedtls_ssl_config *conf, mbedtls_ssl_cache_context *cache, mbedtls_ssl_ticket_context *ticket)
{
	v_mbedtls_session_hook *h = (v_mbedtls_session_hook *) calloc(1, sizeof(v_mbedtls_session_hook));
	if (h == NULL) {
		return NULL;
	}
	h->cache = cache;
	h->ticket = ticket;
	mbedtls_ssl_conf_session_cache(conf, h, v_mbedtls_hook_cache_get, v_mbedtls_hook_cache_set);
	mbedtls_ssl_conf_session_tickets_cb(conf, v_mbedtls_hook_ticket_write, v_mbedtls_hook_ticket_parse, h);
	return h;
}

static int v_mbedtls_session_hook_hit(void *hook)
{
	return hook == NULL ? 0 : ((v_mbedtls_session_hook *) hook)->hit;
}

static void v_mbedtls_session_hook_free(void *hook)
{
	free(hook);
}

// v_mbedtls_ssl_session_copy copies `src` into `dst` (initialized, unused)
// through the public save/load serialization: mbedTLS has no public copy, and
// mbedtls_ssl_get_session exports each session only once.
static int v_mbedtls_ssl_session_copy(mbedtls_ssl_session *dst, const mbedtls_ssl_session *src)
{
	size_t olen = 0;
	int ret = mbedtls_ssl_session_save(src, NULL, 0, &olen);
	if (ret != MBEDTLS_ERR_SSL_BUFFER_TOO_SMALL && ret != 0) {
		return ret;
	}
	unsigned char *buf = (unsigned char *) malloc(olen == 0 ? 1 : olen);
	if (buf == NULL) {
		return MBEDTLS_ERR_SSL_ALLOC_FAILED;
	}
	ret = mbedtls_ssl_session_save(src, buf, olen, &olen);
	if (ret == 0) {
		ret = mbedtls_ssl_session_load(dst, buf, olen);
	}
	mbedtls_platform_zeroize(buf, olen);
	free(buf);
	return ret;
}

#endif
