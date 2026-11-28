#include "eh2pdf_engine.h"
#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>

#ifdef _WIN32
#define EH_EXPORT extern "C" __declspec(dllexport)
#else
#define EH_EXPORT extern "C" __attribute__((visibility("default")))
#endif

// Both records cross Dart's non-leaf FFI by value. Their fixed-size arrays
// remain valid throughout the call, including during GC or worker shutdown.
struct PdfR6Input {
  uint8_t password_length, user_length;
  uint8_t password[127], salt[8], user[48];
};
struct PdfR6Digest {
  uint8_t valid, bytes[32];
};
static_assert(sizeof(PdfR6Input) == 185 && sizeof(PdfR6Digest) == 33);

EH_EXPORT PdfR6Digest eh2pdf_password_hash_r6_v1(PdfR6Input input) noexcept {
  PdfR6Digest result{};
  if (input.password_length == 0 || input.password_length > sizeof(input.password) ||
      (input.user_length != 0 && input.user_length != sizeof(input.user))) return result;
  result.valid = engine_password_hash_r6({input.password, input.password_length},
                                         {input.salt, sizeof(input.salt)},
                                         {input.user, input.user_length},
                                         {result.bytes, sizeof(result.bytes)}) == 0;
  return result;
}

// Dart pins its ranges for this synchronous call. Copy the small, read-only
// inputs so the Rust mutable slice is unconditionally unique.
EH_EXPORT int eh2pdf_encrypt_cbc_v2(const uint8_t* key, size_t key_len,
                                const uint8_t* iv, size_t iv_len, uint8_t* data, size_t len) noexcept {
  if (!key || !iv || iv_len != 16 || !data || (key_len != 16 && key_len != 32) ||
      len > 64 * 1024 || len % 16 != 0) return -1;
  std::array<uint8_t, 32> key_copy;
  std::array<uint8_t, 16> iv_copy;
  std::copy_n(key, key_len, key_copy.begin());
  std::copy_n(iv, iv_copy.size(), iv_copy.begin());
  return engine_encrypt_pdf_cbc({key_copy.data(), key_len},
                                {iv_copy.data(), iv_copy.size()}, {data, len});
}
