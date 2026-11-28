#include <dart_native_api.h>
#include <limits.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#define EH_EXPORT __declspec(dllexport)
#else
#define EH_EXPORT __attribute__((visibility("default")))
#endif

typedef struct { uint64_t id; } EhHttpHandle;
typedef struct { const uint8_t *ptr; size_t len; } Bytes;
typedef bool (*VmPost)(Dart_Port, Dart_CObject *);
typedef bool (*PostBytes)(VmPost, int64_t, int32_t, Bytes);

extern uint64_t eh_rs_http_open(PostBytes, VmPost, Bytes, Bytes);
extern uint64_t eh_rs_http_start(uint64_t, int64_t, Bytes, uint8_t, int64_t, int64_t, int64_t);
extern void eh_rs_http_close(uint64_t);
extern void eh_rs_http_finish(uint64_t);
extern void eh_rs_http_cancel(uint64_t);
extern void eh_rs_http_read(uint64_t);
extern void eh_rs_http_upload(uint64_t, Bytes, bool);

// A Rust slice, including an empty slice, always has a non-null address.
static const uint8_t empty;
static Bytes view(const void *data, size_t len) {
  return (Bytes){len ? data : &empty, len};
}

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

static EhHttpHandle *register_handle(EhHttpHandle *token, uint64_t id) {
  if (!id) {
    free(token);
    return NULL;
  }
  token->id = id;
  return token;
}

EH_EXPORT EhHttpHandle *eh_http_open_v3(const char *setting, VmPost post,
                                       const uint8_t *agent, intptr_t length) {
  if (!setting || !post || length < 0 || length > INT_MAX || (length && !agent)) return NULL;
  size_t setting_length = strlen(setting);
  if (setting_length > INT_MAX) return NULL;
  EhHttpHandle *token = malloc(sizeof(*token));
  if (!token) return NULL;
  return register_handle(token, eh_rs_http_open(post_bytes, post, view(setting, setting_length),
                                                view(agent, (size_t)length)));
}

EH_EXPORT EhHttpHandle *eh_http_start_v3(const EhHttpHandle *client, int64_t port,
                                         const uint8_t *data, intptr_t length, uint8_t flags,
                                         int64_t connect, int64_t send, int64_t read) {
  if (!client || !port || !data || length <= 0 || length > INT_MAX) return NULL;
  EhHttpHandle *token = malloc(sizeof(*token));
  if (!token) return NULL;
  return register_handle(token, eh_rs_http_start(client->id, port, view(data, (size_t)length),
                                                 flags, connect, send, read));
}

EH_EXPORT void eh_http_read_v3(EhHttpHandle *token) {
  if (token) eh_rs_http_read(token->id);
}

EH_EXPORT void eh_http_upload_v3(EhHttpHandle *token, const uint8_t *data, int length) {
  if (!token) return;
  bool valid = length >= 0 && length <= 64 * 1024 && (!length || data);
  eh_rs_http_upload(token->id, view(data, valid ? (size_t)length : 0), valid);
}

EH_EXPORT void eh_http_cancel_v3(EhHttpHandle *token) {
  if (token) eh_rs_http_cancel(token->id);
}

// NativeFinalizer owns the C token. Rust workers only hold the registry ID.
EH_EXPORT void eh_http_finalize_client_v3(void *context) {
  EhHttpHandle *token = context;
  if (token) {
    eh_rs_http_close(token->id);
    free(token);
  }
}

EH_EXPORT void eh_http_finalize_request_v3(void *context) {
  EhHttpHandle *token = context;
  if (token) {
    eh_rs_http_cancel(token->id);
    free(token);
  }
}

EH_EXPORT void eh_http_finish_v3(void *context) {
  EhHttpHandle *token = context;
  if (token) {
    eh_rs_http_finish(token->id);
    free(token);
  }
}
