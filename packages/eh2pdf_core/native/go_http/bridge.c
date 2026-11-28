#include <dart_native_api.h>
#include <stdint.h>
#include "_cgo_export.h"

// Dart_PostCObject copies the byte slice before returning. Go keeps ownership
// of its buffers, including when the receiving isolate has already exited.
bool eh_http_post(uintptr_t entry, int64_t port, int kind, const uint8_t *data,
                  intptr_t length) {
  typedef bool (*Post)(Dart_Port, Dart_CObject *);
  Dart_CObject tag = {.type = Dart_CObject_kInt32, .value.as_int32 = kind};
  if (!data) return ((Post)entry)(port, &tag);
  Dart_CObject bytes = {.type = Dart_CObject_kTypedData,
                        .value.as_typed_data = {.type = Dart_TypedData_kUint8,
                                                .length = length,
                                                .values = data}};
  Dart_CObject *items[] = {&tag, &bytes};
  Dart_CObject message = {.type = Dart_CObject_kArray,
                          .value.as_array = {.length = 2, .values = items}};
  return ((Post)entry)(port, &message);
}

#ifdef _WIN32
#define EH_EXPORT __declspec(dllexport)
#else
#define EH_EXPORT __attribute__((visibility("default")))
#endif

EH_EXPORT void eh_http_finalize_client(void *id) {
  eh_http_close((uintptr_t)id);
}

EH_EXPORT void eh_http_finalize_request(void *id) {
  eh_http_cancel((uintptr_t)id);
}
