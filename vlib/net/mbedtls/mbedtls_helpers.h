#ifndef V_NET_MBEDTLS_HELPERS_H
#define V_NET_MBEDTLS_HELPERS_H

#include <stdint.h>
#include <stdlib.h>
#include <time.h>

static inline void v_mbedtls_ssl_set_bio_nonblocking(mbedtls_ssl_context *ssl, mbedtls_net_context *net)
{
	mbedtls_ssl_set_bio(ssl, net, mbedtls_net_send, mbedtls_net_recv, NULL);
}

// v_mbedtls_net_recv_timeout — mbedtls_net_recv_timeout for any descriptor:
// mbedtls' own waits with select(2) and refuses a descriptor >= FD_SETSIZE
// (1024) with MBEDTLS_ERR_NET_POLL_FAILED, so every TLS connection past about a
// thousand open descriptors failed its first read (cx-home/v#30). Below
// FD_SETSIZE it IS mbedtls' function; at and above, poll(2) in slices of at
// most 100 ms with a check that the descriptor is still open (as
// v_net_poll_one), then mbedtls_net_recv. Same contract: wait up to `timeout`
// ms (0 = no bound); a signal is MBEDTLS_ERR_SSL_WANT_READ, the bound elapsing
// MBEDTLS_ERR_SSL_TIMEOUT.
#if !defined(_WIN32)
#include <poll.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <sys/select.h>
static int v_mbedtls_net_recv_timeout(void *ctx, unsigned char *buf, size_t len, uint32_t timeout)
{
	int fd = ((mbedtls_net_context *) ctx)->fd;
	if (fd < FD_SETSIZE) {
		return mbedtls_net_recv_timeout(ctx, buf, len, timeout);
	}
	long left = timeout == 0 ? -1 : (long) timeout;
	struct pollfd p;
	p.fd = fd;
	p.events = POLLIN;
	for (;;) {
		int slice = (left < 0 || left > 100) ? 100 : (int) left;
		p.revents = 0;
		int ret = poll(&p, 1, slice);
		if (ret > 0) {
			if (p.revents & POLLNVAL) {
				return MBEDTLS_ERR_NET_RECV_FAILED;
			}
			return mbedtls_net_recv(ctx, buf, len);
		}
		if (ret < 0) {
			if (errno == EINTR) {
				return MBEDTLS_ERR_SSL_WANT_READ;
			}
			return MBEDTLS_ERR_NET_RECV_FAILED;
		}
		if (fcntl(fd, F_GETFD) == -1) {
			return MBEDTLS_ERR_NET_RECV_FAILED;
		}
		if (left >= 0) {
			left -= slice;
			if (left <= 0) {
				return MBEDTLS_ERR_SSL_TIMEOUT;
			}
		}
	}
}
#else
static int v_mbedtls_net_recv_timeout(void *ctx, unsigned char *buf, size_t len, uint32_t timeout)
{
	return mbedtls_net_recv_timeout(ctx, buf, len, timeout);
}
#endif

// v_mbedtls_client_bio — the read half of a client connection that accepts a
// server's TLS 1.2 renegotiation (SSLConnectConfig.renegotiation). mbedtls runs
// a renegotiation, and answers any number of them, inside ONE mbedtls_ssl_read,
// so a per-receive timeout does not bound that call: every flight the server
// sends starts it again. The layout is V's ClientBio. `net` points at the connection's own socket; once
// `deadline_ms` (monotonic, 0 = none) has passed, a receive answers
// MBEDTLS_ERR_SSL_TIMEOUT, and one that starts before it waits no longer than
// what is left.
typedef struct v_mbedtls_client_bio {
	mbedtls_net_context *net;
	uint64_t deadline_ms;
} v_mbedtls_client_bio;

static uint64_t v_mbedtls_now_ms(void)
{
#if defined(_WIN32)
	return (uint64_t) GetTickCount64();
#else
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (uint64_t) ts.tv_sec * 1000 + (uint64_t) ts.tv_nsec / 1000000;
#endif
}

static int v_mbedtls_bio_send(void *ctx, const unsigned char *buf, size_t len)
{
	return mbedtls_net_send(((v_mbedtls_client_bio *) ctx)->net, buf, len);
}

static int v_mbedtls_bio_recv_timeout(void *ctx, unsigned char *buf, size_t len, uint32_t timeout)
{
	v_mbedtls_client_bio *b = (v_mbedtls_client_bio *) ctx;
	if (b->deadline_ms != 0) {
		uint64_t now = v_mbedtls_now_ms();
		if (now >= b->deadline_ms) {
			return MBEDTLS_ERR_SSL_TIMEOUT;
		}
		if (timeout == 0 || b->deadline_ms - now < timeout) {
			timeout = (uint32_t) (b->deadline_ms - now);
		}
	}
	return v_mbedtls_net_recv_timeout(b->net, buf, len, timeout);
}

// v_mbedtls_client_bio_set makes `bio` (V's ClientBio, part of the connection)
// the BIO of `ssl` over `net`.
static void v_mbedtls_client_bio_set(mbedtls_ssl_context *ssl, mbedtls_net_context *net, void *bio)
{
	v_mbedtls_client_bio *b = (v_mbedtls_client_bio *) bio;
	b->net = net;
	b->deadline_ms = 0;
	mbedtls_ssl_set_bio(ssl, b, v_mbedtls_bio_send, NULL, v_mbedtls_bio_recv_timeout);
}

// v_mbedtls_client_bio_deadline arms the deadline `timeout_ms` from now (0 = none).
static void v_mbedtls_client_bio_deadline(void *bio, uint32_t timeout_ms)
{
	((v_mbedtls_client_bio *) bio)->deadline_ms = timeout_ms == 0 ? 0 : v_mbedtls_now_ms() + timeout_ms;
}

// v_mbedtls_ssl_hello_request_last — 1 when the last message this TLS 1.2
// client took off the connection is a HelloRequest while no handshake runs:
// the server asked for a renegotiation, it was refused, and nothing followed.
static int v_mbedtls_ssl_hello_request_last(const mbedtls_ssl_context *ssl)
{
	return ssl->MBEDTLS_PRIVATE(conf) != NULL &&
	       ssl->MBEDTLS_PRIVATE(conf)->MBEDTLS_PRIVATE(endpoint) == MBEDTLS_SSL_IS_CLIENT &&
	       ssl->MBEDTLS_PRIVATE(tls_version) == MBEDTLS_SSL_VERSION_TLS1_2 &&
	       ssl->MBEDTLS_PRIVATE(state) == MBEDTLS_SSL_HANDSHAKE_OVER &&
	       ssl->MBEDTLS_PRIVATE(in_msgtype) == MBEDTLS_SSL_MSG_HANDSHAKE &&
	       ssl->MBEDTLS_PRIVATE(in_msg) != NULL &&
	       ssl->MBEDTLS_PRIVATE(in_msg)[0] == MBEDTLS_SSL_HS_HELLO_REQUEST;
}

// v_mbedtls_ssl_in_renegotiation — 1 while a renegotiation has begun and not
// ended: a read that fails then failed in it. Not `state`: a TLS 1.3 client
// leaves HANDSHAKE_OVER for each session ticket it takes too.
static int v_mbedtls_ssl_in_renegotiation(const mbedtls_ssl_context *ssl)
{
#if defined(MBEDTLS_SSL_RENEGOTIATION)
	return ssl->MBEDTLS_PRIVATE(renego_status) == 1; // ssl_misc.h's MBEDTLS_SSL_RENEGOTIATION_IN_PROGRESS
#else
	return 0;
#endif
}

#endif
