#ifndef V_MBEDTLS_RENEGOTIATION_TEST_H
#define V_MBEDTLS_RENEGOTIATION_TEST_H

#include <mbedtls/ssl.h>
#include <mbedtls/net_sockets.h>

// ssl_misc.h's MBEDTLS_SSL_RENEGOTIATION_DONE, a name internal to mbedtls
#define CX_RENEG_DONE 2

// cx_reneg_server_run starts a renegotiation on a server connection, asking for
// an optional client certificate, and reads until it is complete. 0 = done; an
// mbedtls code when the client refused it, went away or took over 10 seconds.
static int cx_reneg_server_run(mbedtls_ssl_context *ssl, mbedtls_ssl_config *conf)
{
	int ret, waits = 0;
	unsigned char b[1];
	mbedtls_ssl_conf_renegotiation(conf, MBEDTLS_SSL_RENEGOTIATION_ENABLED);
	mbedtls_ssl_conf_authmode(conf, MBEDTLS_SSL_VERIFY_OPTIONAL);
	// a server's read goes on past the renegotiation to the next application
	// data; the client sends none, so the read has to end by itself
	mbedtls_ssl_conf_read_timeout(conf, 50);
	ret = mbedtls_ssl_renegotiate(ssl);
	while (ret == 0 && ssl->MBEDTLS_PRIVATE(renego_status) != CX_RENEG_DONE) {
		ret = mbedtls_ssl_read(ssl, b, 1);
		if (ret == 0) {
			ret = MBEDTLS_ERR_SSL_CONN_EOF;
		} else if (ret == MBEDTLS_ERR_SSL_TIMEOUT && ++waits < 200) {
			ret = 0;
		}
	}
	return ret;
}

// cx_reneg_client_legacy makes the client see its server as one without secure
// renegotiation (RFC 5746).
static void cx_reneg_client_legacy(mbedtls_ssl_context *ssl)
{
	ssl->MBEDTLS_PRIVATE(secure_renegotiation) = MBEDTLS_SSL_LEGACY_RENEGOTIATION;
}

// cx_reneg_client_in_ticket puts a client where a TLS 1.3 one is while it takes
// a session ticket (on = 1), and back.
static void cx_reneg_client_in_ticket(mbedtls_ssl_context *ssl, int on)
{
	ssl->MBEDTLS_PRIVATE(state) = on ? MBEDTLS_SSL_TLS1_3_NEW_SESSION_TICKET : MBEDTLS_SSL_HANDSHAKE_OVER;
}

#endif
