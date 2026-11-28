#include <dart_native_api.h>
#include <stdint.h>
#include <stdlib.h>
#include "_cgo_export.h"

// Dart_PostCObject copies the byte slice before returning. Go keeps ownership
// of its buffers, including when the receiving isolate has already exited.
bool eh_http_post(EhDartPost post, int64_t port, int kind, const uint8_t *data,
                  intptr_t length) {
  if (!post || length < 0 || (length && !data)) return false;
  Dart_CObject tag = {.type = Dart_CObject_kInt32, .value.as_int32 = kind};
  if (!data) return post(port, &tag);
  Dart_CObject bytes = {.type = Dart_CObject_kTypedData,
                        .value.as_typed_data = {.type = Dart_TypedData_kUint8,
                                                .length = length,
                                                .values = data}};
  Dart_CObject *items[] = {&tag, &bytes};
  Dart_CObject message = {.type = Dart_CObject_kArray,
                          .value.as_array = {.length = 2, .values = items}};
  return post(port, &message);
}

#ifdef _WIN32
#define EH_EXPORT __declspec(dllexport)
#else
#define EH_EXPORT __attribute__((visibility("default")))
#endif

// NativeFinalizer passes this C allocation to its matching release function.
// Only the registry ID crosses into the asynchronous Go worker.
static EhHttpHandle *register_handle(EhHttpHandle *token, uint64_t id) {
  if (!id) {
    free(token);
    return NULL;
  }
  token->id = id;
  return token;
}

EH_EXPORT EhHttpHandle *eh_http_open_v3(char *setting, EhDartPost post,
                                         char *agent, intptr_t length) {
  EhHttpHandle *token = malloc(sizeof(*token));
  if (!token) return NULL;
  return register_handle(token, eh_http_register_client(setting, post, agent, length));
}

EH_EXPORT EhHttpHandle *eh_http_start_v3(EhHttpHandle *client, int64_t port,
                                          char *data, intptr_t length, uint8_t flags,
                                          int64_t connect, int64_t send, int64_t read) {
  if (!client) return NULL;
  EhHttpHandle *token = malloc(sizeof(*token));
  if (!token) return NULL;
  return register_handle(token, eh_http_register_request(client->id, port, data,
                                                         length, flags, connect, send, read));
}

EH_EXPORT void eh_http_finalize_client_v3(void *context) {
  EhHttpHandle *token = context;
  if (token) {
    eh_http_close(token->id);
    free(token);
  }
}

EH_EXPORT void eh_http_finalize_request_v3(void *context) {
  EhHttpHandle *token = context;
  if (token) {
    eh_http_cancel_v3(token);
    free(token);
  }
}

EH_EXPORT void eh_http_finish_v3(void *context) {
  EhHttpHandle *token = context;
  if (token) {
    eh_http_finish_post(token->id);
    free(token);
  }
}
