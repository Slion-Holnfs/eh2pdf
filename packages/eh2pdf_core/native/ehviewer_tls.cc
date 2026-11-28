// Memory BIOs keep TCP, cancellation and backpressure in Dart. The TLS peer
// identity is set independently of the optional ClientHello server_name.
#include <openssl/err.h>
#include <openssl/pem.h>
#include <openssl/ssl.h>
#include <openssl/x509v3.h>
#include <cstring>
#include <memory>

#ifdef _WIN32
#define API extern "C" __declspec(dllexport)
#else
#define API extern "C" __attribute__((visibility("default")))
#endif

namespace {
constexpr unsigned char roots[] = {
#include "roots.inc"
};
bssl::UniquePtr<SSL_CTX> make_context(const unsigned char* data, size_t size, bool der = false) {
  bssl::UniquePtr<SSL_CTX> ctx(SSL_CTX_new(TLS_client_method()));
  bssl::UniquePtr<BIO> input(BIO_new_mem_buf(data, size));
  if (!ctx || !input || !SSL_CTX_set_min_proto_version(ctx.get(), TLS1_2_VERSION))
    return nullptr;
  auto* store = SSL_CTX_get_cert_store(ctx.get());
  int count = 0;
  while (BIO_pending(input.get()) > 0) {
    auto* cert = der ? d2i_X509_bio(input.get(), nullptr)
                     : PEM_read_bio_X509(input.get(), nullptr, nullptr, nullptr);
    if (!cert) {
      if (der) return nullptr;
      break;
    }
    bssl::UniquePtr<X509> owner(cert);
    if (!X509_STORE_add_cert(store, cert)) return nullptr;
    ++count;
  }
  ERR_clear_error(); // end of PEM input
  SSL_CTX_set_verify(ctx.get(), SSL_VERIFY_PEER, nullptr);
  return count ? std::move(ctx) : nullptr;
}
}  // namespace

// A null root override uses the same Mozilla bundle as the ECH transport.
// SSL_new takes a reference to the context, including a per-test context.
API SSL* ehv_new(const char* origin, const unsigned char* pem, size_t size) {
  static const auto builtin = make_context(roots, sizeof(roots), /*der=*/true);
  auto custom = pem ? make_context(pem, size) : nullptr;
  auto* ctx = pem ? custom.get() : builtin.get();
  bssl::UniquePtr<SSL> ssl(ctx ? SSL_new(ctx) : nullptr);
  bssl::UniquePtr<BIO> in(BIO_new(BIO_s_mem())), out(BIO_new(BIO_s_mem()));
  if (!ssl || !in || !out || !origin || !*origin) return nullptr;
  X509_VERIFY_PARAM* verify = SSL_get0_param(ssl.get());
  X509_VERIFY_PARAM_set_hostflags(verify, X509_CHECK_FLAG_NO_PARTIAL_WILDCARDS | X509_CHECK_FLAG_NEVER_CHECK_SUBJECT);
  if (!X509_VERIFY_PARAM_set1_host(verify, origin, std::strlen(origin))) return nullptr;
  SSL_set_bio(ssl.get(), in.release(), out.release());
  SSL_set_connect_state(ssl.get());
  // Only HTTP/1.1 is consumed by dart:io HttpClient.
  const unsigned char alpn[] = {8,'h','t','t','p','/','1','.','1'};
  if (SSL_set_alpn_protos(ssl.get(), alpn, sizeof(alpn)) != 0) return nullptr;
  return ssl.release();
}

API void ehv_free(SSL* ssl) { SSL_free(ssl); }

// 0 means wait for more network input, -2 a clean peer shutdown, -1 failure.
// Resolve SSL_get_error immediately on the same native thread as the call.
static int status(SSL* ssl, int n) {
  if (n > 0) return n;
  switch (SSL_get_error(ssl, n)) {
    case SSL_ERROR_WANT_READ:
    case SSL_ERROR_WANT_WRITE: return 0;
    case SSL_ERROR_ZERO_RETURN: return -2;
    default: return -1;
  }
}
API int ehv_handshake(SSL* ssl) {
  ERR_clear_error();
  return status(ssl, SSL_do_handshake(ssl));
}
API int ehv_feed(SSL* ssl, const unsigned char* p, int n) {
  return BIO_write(SSL_get_rbio(ssl), p, n);
}
API int ehv_drain(SSL* ssl, unsigned char* p, int n) {
  BIO* out = SSL_get_wbio(ssl);
  return BIO_pending(out) ? BIO_read(out, p, n) : 0;
}
API int ehv_read(SSL* ssl, unsigned char* p, int n) {
  ERR_clear_error();
  return status(ssl, SSL_read(ssl, p, n));
}
API int ehv_write(SSL* ssl, const unsigned char* p, int n) {
  ERR_clear_error();
  return status(ssl, SSL_write(ssl, p, n));
}
API const char* ehv_error(SSL* ssl) {
  const long result = SSL_get_verify_result(ssl);
  if (result != X509_V_OK) return X509_verify_cert_error_string(result);
  auto* reason = ERR_reason_error_string(ERR_peek_last_error());
  return reason ? reason : "TLS connection failed";
}
API void ehv_shutdown(SSL* ssl) { SSL_shutdown(ssl); }
