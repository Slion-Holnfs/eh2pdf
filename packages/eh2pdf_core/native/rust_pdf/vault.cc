#include "eh2pdf_engine.h"

#ifdef _WIN32
#define EH_EXPORT extern "C" __declspec(dllexport)
#else
#define EH_EXPORT extern "C" __attribute__((visibility("default")))
#endif

EH_EXPORT VaultBuffer_t* eh2pdf_vault_new_v1(size_t size) {
  return engine_vault_new(size);
}

EH_EXPORT uint8_t* eh2pdf_vault_bytes_v1(VaultBuffer_t* buffer, size_t expected) {
  if (!buffer) return nullptr;
  const auto bytes = engine_vault_bytes(buffer);
  return bytes.len == expected ? bytes.ptr : nullptr;
}

EH_EXPORT int32_t eh2pdf_vault_crypt_v1(VaultBuffer_t* buffer, size_t aad_len, uint8_t encrypt) {
  if (!buffer) return -1;
  return engine_vault_crypt(buffer, aad_len, encrypt);
}

// A NativeFinalizer and an explicit close have the same ownership contract.
EH_EXPORT void eh2pdf_vault_free_v1(void* buffer) {
  if (buffer) engine_vault_free(static_cast<VaultBuffer_t*>(buffer));
}
