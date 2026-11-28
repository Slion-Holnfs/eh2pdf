#include <dart_native_api.h>
#include <limits.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef _WIN32
#define EH_EXPORT __declspec(dllexport)
#else
#define EH_EXPORT __attribute__((visibility("default")))
#endif

typedef struct { const uint8_t *ptr; size_t len; } Bytes;
typedef bool (*VmPost)(Dart_Port, Dart_CObject *);
typedef bool (*PostBytes)(VmPost, int64_t, int32_t, Bytes);

extern uintptr_t eh_rs_http_reserve(void);
extern uint8_t *eh_rs_http_buffer(uintptr_t, size_t, bool);
extern bool eh_rs_http_open(uintptr_t, PostBytes, VmPost, size_t);
extern bool eh_rs_http_start(uintptr_t, uintptr_t, int64_t, uint8_t, int64_t, int64_t, int64_t);
extern void eh_rs_http_close(uintptr_t);
extern void eh_rs_http_finish(uintptr_t);
extern void eh_rs_http_cancel(uintptr_t);
extern void eh_rs_http_read(uintptr_t);
extern void eh_rs_http_upload(uintptr_t, size_t);

// Dart_PostCObject copies typed data before returning. The request owns the
// source bytes and keeps the VM callback attached for the entire call.
static bool post_bytes(VmPost post, int64_t port, int32_t kind, Bytes data) {
  if (!post || data.len > INTPTR_MAX || (data.len && !data.ptr)) return false;
  Dart_CObject tag = {.type = Dart_CObject_kInt32, .value.as_int32 = kind};
  if (!data.len) return post(port, &tag);
  Dart_CObject bytes = {.type = Dart_CObject_kTypedData,
                        .value.as_typed_data = {.type = Dart_TypedData_kUint8,
                                                .length = (intptr_t)data.len,
                                                .values = data.ptr}};
  Dart_CObject *items[] = {&tag, &bytes};
  Dart_CObject message = {.type = Dart_CObject_kArray,
                          .value.as_array = {.length = 2, .values = items}};
  return post(port, &message);
}

// The VM carries an opaque cookie to NativeFinalizer. It is a registry ID
// that fits in a native word. No C allocation or pointer dereference is needed.
EH_EXPORT void *eh_http_reserve_v4(void) { return (void *)eh_rs_http_reserve(); }

EH_EXPORT uint8_t *eh_http_buffer_v4(void *token, intptr_t length, bool upload) {
  return token && length >= 0 ? eh_rs_http_buffer((uintptr_t)token, (size_t)length, upload) : NULL;
}

EH_EXPORT bool eh_http_open_v4(void *token, VmPost post, intptr_t setting_length) {
  return token && post && setting_length >= 0 &&
         eh_rs_http_open((uintptr_t)token, post_bytes, post, (size_t)setting_length);
}

EH_EXPORT bool eh_http_start_v4(void *token, void *client, int64_t port,
                               uint8_t flags, int64_t connect, int64_t send, int64_t read) {
  return token && client && port && eh_rs_http_start((uintptr_t)token, (uintptr_t)client,
                                                     port, flags, connect, send, read);
}

EH_EXPORT void eh_http_read_v4(void *token) { eh_rs_http_read((uintptr_t)token); }
EH_EXPORT void eh_http_upload_v4(void *token, intptr_t length) {
  eh_rs_http_upload((uintptr_t)token, (size_t)length);
}
EH_EXPORT void eh_http_cancel_v4(void *token) { eh_rs_http_cancel((uintptr_t)token); }
EH_EXPORT void eh_http_close_v4(void *token) { eh_rs_http_close((uintptr_t)token); }
EH_EXPORT void eh_http_finish_v4(void *token) { eh_rs_http_finish((uintptr_t)token); }
