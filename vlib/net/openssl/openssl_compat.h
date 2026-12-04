// Match the init API to the OpenSSL headers that are actually available.
#if defined(LIBRESSL_VERSION_NUMBER) || !defined(OPENSSL_VERSION_NUMBER) \
	|| OPENSSL_VERSION_NUMBER < 0x10100000L
static int v_net_openssl_init_ssl(void) {
	SSL_load_error_strings();
	return SSL_library_init();
}
#else
static int v_net_openssl_init_ssl(void) {
	return OPENSSL_init_ssl(OPENSSL_INIT_LOAD_SSL_STRINGS, 0);
}
#endif

// SSL_get1_peer_certificate is only available in OpenSSL 3.x.
#if defined(LIBRESSL_VERSION_NUMBER) || !defined(OPENSSL_VERSION_NUMBER) \
	|| OPENSSL_VERSION_NUMBER < 0x30000000L
static X509 *v_net_openssl_get1_peer_certificate(SSL *ssl) {
	return SSL_get_peer_certificate(ssl);
}
#else
static X509 *v_net_openssl_get1_peer_certificate(SSL *ssl) {
	return SSL_get1_peer_certificate(ssl);
}
#endif

// ALPN (SSL_set_alpn_protos / SSL_get0_alpn_selected) is only available in
// OpenSSL 1.0.2 and later. On older OpenSSL-compatible headers, fall back to
// no-op shims so the module still links; ALPN is simply unavailable there.
// LibreSSL reports a high OPENSSL_VERSION_NUMBER and provides ALPN, so it uses
// the native path below.
#if !defined(OPENSSL_VERSION_NUMBER) || OPENSSL_VERSION_NUMBER < 0x10002000L
static int v_net_openssl_set_alpn_protos(SSL *ssl, const unsigned char *protos, unsigned int protos_len) {
	(void)ssl;
	(void)protos;
	(void)protos_len;
	return -1; // ALPN unsupported on this OpenSSL version
}
static void v_net_openssl_get0_alpn_selected(SSL *ssl, const unsigned char **data, unsigned int *len) {
	(void)ssl;
	*data = NULL;
	*len = 0;
}
#else
static int v_net_openssl_set_alpn_protos(SSL *ssl, const unsigned char *protos, unsigned int protos_len) {
	return SSL_set_alpn_protos(ssl, protos, protos_len);
}
static void v_net_openssl_get0_alpn_selected(SSL *ssl, const unsigned char **data, unsigned int *len) {
	SSL_get0_alpn_selected(ssl, data, len);
}
#endif

// LibreSSL and older OpenSSL-compatible headers may not expose the async
// SSL_ERROR constants, but V's SSLError enum needs stable values for them.
#ifndef SSL_ERROR_WANT_ASYNC
#define SSL_ERROR_WANT_ASYNC 9
#endif

#ifndef SSL_ERROR_WANT_ASYNC_JOB
#define SSL_ERROR_WANT_ASYNC_JOB 10
#endif

// https://github.com/cx-home/v/issues/112: SSL_set_fd's socket BIO writes with
// write() / send(fd, buf, len, 0), so on Linux (no SO_NOSIGPIPE) a TLS write to
// a connection the peer has closed raises SIGPIPE and ends the process (exit
// 141) — SSL_write, SSL_shutdown's close alert and the handshake alike. Where
// MSG_NOSIGNAL is defined, v_net_openssl_set_fd attaches the fd through a copy
// of BIO_s_socket() whose write is send(fd, buf, len, MSG_NOSIGNAL): the write
// returns -1 / EPIPE and SSL_write reports SSL_ERROR_SYSCALL instead (the
// mbedtls_net_send fix of https://github.com/cx-home/v/issues/110). Elsewhere,
// on LibreSSL, before OpenSSL 1.1.0, or when the BIO_meth getters are compiled
// out, it is plain SSL_set_fd.
#if !defined(_WIN32)
#include <errno.h>
#include <sys/socket.h>
#endif
#if !defined(_WIN32) && defined(MSG_NOSIGNAL) && !defined(LIBRESSL_VERSION_NUMBER) \
	&& defined(OPENSSL_VERSION_NUMBER) && OPENSSL_VERSION_NUMBER >= 0x10100000L \
	&& !defined(OPENSSL_NO_DEPRECATED_3_5)
#include <pthread.h>
#include <string.h>

static BIO_METHOD *v_net_openssl_nosigpipe_method = NULL;
static pthread_once_t v_net_openssl_nosigpipe_once = PTHREAD_ONCE_INIT;

static int v_net_openssl_nosigpipe_write(BIO *b, const char *buf, int len) {
	int fd = -1;
	int ret;
	if (buf == NULL || len <= 0) {
		return 0;
	}
	if (BIO_get_fd(b, &fd) < 0 || fd < 0) {
		return -1;
	}
	errno = 0;
	ret = (int)send(fd, buf, (size_t)len, MSG_NOSIGNAL);
	BIO_clear_retry_flags(b);
	if (ret <= 0 && BIO_sock_should_retry(ret)) {
		BIO_set_retry_write(b);
	}
	return ret;
}

static int v_net_openssl_nosigpipe_puts(BIO *b, const char *str) {
	return v_net_openssl_nosigpipe_write(b, str, (int)strlen(str));
}

#if defined(__GNUC__) || defined(__clang__)
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wdeprecated-declarations"
#endif
static void v_net_openssl_nosigpipe_init(void) {
	const BIO_METHOD *sock = BIO_s_socket();
	BIO_METHOD *m = BIO_meth_new(BIO_TYPE_SOCKET, "socket (MSG_NOSIGNAL)");
	if (sock == NULL || m == NULL) {
		if (m != NULL) {
			BIO_meth_free(m);
		}
		return;
	}
	if (BIO_meth_set_write(m, v_net_openssl_nosigpipe_write) != 1
		|| BIO_meth_set_puts(m, v_net_openssl_nosigpipe_puts) != 1
		|| BIO_meth_set_read(m, BIO_meth_get_read(sock)) != 1
		|| BIO_meth_set_ctrl(m, BIO_meth_get_ctrl(sock)) != 1
		|| BIO_meth_set_create(m, BIO_meth_get_create(sock)) != 1
		|| BIO_meth_set_destroy(m, BIO_meth_get_destroy(sock)) != 1) {
		BIO_meth_free(m);
		return;
	}
	v_net_openssl_nosigpipe_method = m;
}
#if defined(__GNUC__) || defined(__clang__)
#pragma GCC diagnostic pop
#endif

static int v_net_openssl_set_fd(SSL *ssl, int fd) {
	BIO *bio;
	pthread_once(&v_net_openssl_nosigpipe_once, v_net_openssl_nosigpipe_init);
	if (v_net_openssl_nosigpipe_method == NULL) {
		return SSL_set_fd(ssl, fd);
	}
	bio = BIO_new(v_net_openssl_nosigpipe_method);
	if (bio == NULL) {
		return 0;
	}
	BIO_set_fd(bio, fd, BIO_NOCLOSE);
	SSL_set_bio(ssl, bio, bio);
	return 1;
}
#else
static int v_net_openssl_set_fd(SSL *ssl, int fd) {
	return SSL_set_fd(ssl, fd);
}
#endif
