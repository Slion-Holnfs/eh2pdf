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
