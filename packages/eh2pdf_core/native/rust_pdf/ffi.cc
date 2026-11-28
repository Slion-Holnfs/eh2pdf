#include "eh2pdf_engine.h"
#include <cstddef>
#include <limits>

#ifdef _WIN32
#define EH_EXPORT extern "C" __declspec(dllexport)
#else
#define EH_EXPORT extern "C" __attribute__((visibility("default")))
#endif

EH_EXPORT uint32_t eh2pdf_crc32(uint32_t previous, const uint8_t* bytes, size_t length) {
  if (!bytes || length == 0) return previous;
  return engine_crc32(previous, {bytes, length});
}

EH_EXPORT int32_t eh2pdf_pdf_probe(const char* input, ImageInfo_t* info,
                                   uint8_t* error, size_t capacity) {
  if (!input || !info || !error) return -1;
  return engine_probe_image(input, info, {error, capacity});
}

EH_EXPORT int32_t eh2pdf_pdf_probe_bytes(const uint8_t* input, size_t length, ImageInfo_t* info,
                                         uint8_t* error, size_t capacity) {
  if (!input || !info || !error) return -1;
  return engine_probe_bytes({input, length}, info, {error, capacity});
}

EH_EXPORT int32_t eh2pdf_pdf_write_page(
    const char* input, const char* output, const PageSpec_t* page,
    const Target_t* target, const uint8_t* key, const uint8_t* rgba,
    uint32_t width, uint32_t height, Offsets_t* offsets, uint8_t* error, size_t capacity) {
  if (!output || !page || !offsets || !error) return -1;
  static const uint8_t empty = 0;
  const slice_ref_uint8_t file_key = key ? slice_ref_uint8_t{key, 32}
                                         : slice_ref_uint8_t{&empty, 0};
  const slice_mut_uint8_t message{error, capacity};
  if (rgba) {
    if (!target || width == 0 || height == 0 ||
        width > std::numeric_limits<std::ptrdiff_t>::max() / 4 / height) return -1;
    return engine_prepare_pixels({rgba, static_cast<size_t>(width) * height * 4},
                                 width, height, output, page, file_key, target, offsets, message);
  }
  if (!input) return -1;
  if (target) return engine_prepare_raster(input, output, page, file_key, target, offsets, message);
  return engine_append_jpeg(input, output, page, file_key, offsets, message);
}

EH_EXPORT int32_t eh2pdf_pdf_append_fragment(const char* input, const char* output,
                                             uint64_t* base, uint8_t* error, size_t capacity) {
  if (!input || !output || !base || !error) return -1;
  return engine_append_fragment(input, output, base, {error, capacity});
}
