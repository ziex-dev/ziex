// What OpenSSL and its forks declare differently: macros in some, functions in others.
#include <openssl/err.h>
#include <openssl/ssl.h>

int zx_tls_set_host(SSL *ssl, const char *host) {
    return (int)SSL_set_tlsext_host_name(ssl, host);
}

int zx_tls_set_min_version(SSL_CTX *ctx) {
    return (int)SSL_CTX_set_min_proto_version(ctx, TLS1_2_VERSION);
}

void zx_tls_last_error(char *buf, size_t len) {
    ERR_error_string_n(ERR_get_error(), buf, len);
}
