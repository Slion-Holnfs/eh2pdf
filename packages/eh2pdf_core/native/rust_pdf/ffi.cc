#include "eh2pdf_engine.h"
#include <algorithm>
#include <array>
#include <cstddef>
#include <limits>

#ifdef _WIN32
#define EH_EXPORT extern "C" __declspec(dllexport)
#else
#define EH_EXPORT extern "C" __attribute__((visibility("default")))
#endif

namespace {
bool valid_bytes(const uint8_t* ptr, size_t len) {
  return ptr && len <= static_cast<size_t>(std::numeric_limits<std::ptrdiff_t>::max());
}

bool valid_rgba(const uint8_t* ptr, size_t len, uint32_t width, uint32_t height, uint8_t bits) {
  if (bits != 8 && bits != 16) return false;
  const size_t stride = 4 * (bits / 8);
  return valid_bytes(ptr, len) && width && height && len % stride == 0 &&
         len / stride == static_cast<uint64_t>(width) * height;
}

// Rust receives initialized, disjoint outputs even if a caller reuses its
// error or result storage. Only copy back after the borrowed inputs expire.
template <typename T, typename Operation>
int32_t with_result(T* out, uint8_t* error, size_t capacity, Operation operation) {
  if (!out || !valid_bytes(error, capacity) || !capacity) return -1;
  std::array<uint8_t, 1024> message{};
  T result{};
  const auto status = operation(&result, slice_mut_uint8_t{message.data(), message.size()});
  if (status == 0) {
    *out = result;
  } else {
    const auto end = std::find(message.begin(), message.end(), uint8_t{0});
    const auto len = std::min(capacity - 1, static_cast<size_t>(end - message.begin()));
    std::copy_n(message.data(), len, error);
    error[len] = 0;
  }
  return status;
}
}  // namespace

EH_EXPORT uint32_t eh2pdf_crc32(uint32_t previous, const uint8_t* bytes, size_t length) {
  if (!valid_bytes(bytes, length) || !length) return previous;
  return engine_crc32(previous, {bytes, length});
}

EH_EXPORT int32_t eh2pdf_zip_validate(
    const uint8_t* input, size_t input_len, uint8_t is_path, uint8_t* error, size_t capacity) {
  if (!valid_bytes(input, input_len) || is_path > 1) return -1;
  uint8_t unused{};
  return with_result(&unused, error, capacity, [&](auto*, auto message) {
    return engine_validate_zip({input, input_len}, is_path != 0, message);
  });
}

EH_EXPORT int32_t eh2pdf_zip_extract(
    const uint8_t* input, size_t input_len, uint8_t flags,
    const uint8_t* staging, size_t staging_len, int64_t gallery_id, int64_t expected,
    uint64_t limit, const uint8_t* marker, size_t marker_len, size_t* count,
    uint8_t* error, size_t capacity) {
  if (!valid_bytes(input, input_len) || !valid_bytes(staging, staging_len) ||
      !valid_bytes(marker, marker_len)) return -1;
  return with_result(count, error, capacity, [&](auto* result, auto message) {
    return engine_extract_zip({input, input_len}, flags, {staging, staging_len},
                              gallery_id, expected, limit, {marker, marker_len}, result, message);
  });
}

EH_EXPORT int32_t eh2pdf_gzip_extract(
    const uint8_t* input, size_t input_len, uint8_t is_path, const uint8_t* output,
    size_t output_len, uint64_t limit, uint8_t* error, size_t capacity) {
  if (!valid_bytes(input, input_len) || !valid_bytes(output, output_len) || is_path > 1) return -1;
  uint8_t unused{};
  return with_result(&unused, error, capacity, [&](auto*, auto message) {
    return engine_extract_gzip({input, input_len}, is_path != 0, {output, output_len}, limit, message);
  });
}

EH_EXPORT int32_t eh2pdf_cbz_write(
    const uint8_t* output, size_t output_len, const uint8_t* entries, size_t entries_len,
    size_t page_count, const uint8_t* xml, size_t xml_len,
    const uint8_t* cancel_marker, size_t marker_len, uint32_t dos_datetime,
    uint8_t* error, size_t capacity) {
  if (!valid_bytes(output, output_len) || !valid_bytes(entries, entries_len) ||
      !valid_bytes(xml, xml_len) || !valid_bytes(cancel_marker, marker_len)) return -1;
  uint8_t unused{};
  return with_result(&unused, error, capacity, [&](auto*, auto message) {
    return engine_write_cbz({output, output_len}, {entries, entries_len}, page_count,
                            {xml, xml_len}, {cancel_marker, marker_len}, dos_datetime, message);
  });
}

EH_EXPORT int32_t eh2pdf_pdf_probe_v2(const uint8_t* input, size_t input_size, ImageInfo_t* info,
                                      uint8_t* error, size_t capacity) {
  if (!valid_bytes(input, input_size)) return -1;
  return with_result(info, error, capacity, [&](auto* out, auto message) {
    return engine_probe_image({input, input_size}, out, message);
  });
}

EH_EXPORT int32_t eh2pdf_pdf_probe_bytes(const uint8_t* input, size_t length, ImageInfo_t* info,
                                         uint8_t* error, size_t capacity) {
  if (!valid_bytes(input, length)) return -1;
  return with_result(info, error, capacity, [&](auto* out, auto message) {
    return engine_probe_bytes({input, length}, out, message);
  });
}

EH_EXPORT int32_t eh2pdf_archive_animation(
    const uint8_t* input, size_t length, ArchiveAnimation_t* animation, uint8_t* error, size_t capacity) {
  if (!valid_bytes(input, length)) return -1;
  return with_result(animation, error, capacity, [&](auto* out, auto message) {
    return engine_archive_animation({input, length}, out, message);
  });
}

EH_EXPORT int32_t eh2pdf_pdf_write_page_v3(
    const uint8_t* input, size_t input_size, const uint8_t* output, size_t output_size,
    const PageSpec_t* page, const Target_t* target, const uint8_t* key, size_t key_size,
    const uint8_t* rgba, size_t rgba_size, uint32_t width, uint32_t height, uint8_t bits,
    const uint8_t* icc, size_t icc_size,
    Offsets_t* offsets, uint8_t* error, size_t capacity) {
  if (!page || !valid_bytes(output, output_size) ||
      (key ? key_size != 32 : key_size != 0)) return -1;
  static const uint8_t empty = 0;
  const slice_ref_uint8_t file_key{key ? key : &empty, key_size};
  const slice_ref_uint8_t dest{output, output_size};
  return with_result(offsets, error, capacity, [&](auto* out, auto message) -> int32_t {
    if (rgba) {
      if (input || input_size || !target || !valid_rgba(rgba, rgba_size, width, height, bits)) return -1;
      if (icc ? !valid_bytes(icc, icc_size) : icc_size != 0) return -1;
      return engine_prepare_pixels({rgba, rgba_size}, width, height, bits, {icc ? icc : &empty, icc_size},
                                   dest, page, file_key, target, out, message);
    }
    if (rgba_size || width || height || bits || icc || icc_size || !valid_bytes(input, input_size)) return -1;
    const slice_ref_uint8_t source{input, input_size};
    if (target) return engine_prepare_raster(source, dest, page, file_key, target, out, message);
    return engine_append_jpeg(source, dest, page, file_key, out, message);
  });
}

EH_EXPORT int32_t eh2pdf_pdf_encode_jpeg(
    const uint8_t* input, size_t input_size, const uint8_t* output, size_t output_size,
    const Target_t* target, const uint8_t* rgba, size_t rgba_size, uint32_t width, uint32_t height,
    uint8_t can_keep_original, uint8_t* kept, uint8_t* error, size_t capacity) {
  if (!target || !output_size || !valid_bytes(output, output_size) || can_keep_original > 1 ||
      target->quality < 1 || target->quality > 100) return -1;
  const slice_ref_uint8_t dest{output, output_size};
  return with_result(kept, error, capacity, [&](auto* result, auto message) -> int32_t {
    if (rgba) {
      if (input || input_size || can_keep_original || !valid_rgba(rgba, rgba_size, width, height, 8)) return -1;
      return engine_encode_pixels({rgba, rgba_size}, width, height, dest, target, message);
    }
    if (rgba_size || width || height || !input_size || !valid_bytes(input, input_size)) return -1;
    return engine_encode_file({input, input_size}, dest, target, can_keep_original != 0, result, message);
  });
}

EH_EXPORT int32_t eh2pdf_pdf_append_fragment_v2(
    const uint8_t* input, size_t input_size, const uint8_t* output, size_t output_size,
    uint64_t* base, uint8_t* error, size_t capacity) {
  if (!valid_bytes(input, input_size) || !valid_bytes(output, output_size)) return -1;
  return with_result(base, error, capacity, [&](auto* out, auto message) {
    return engine_append_fragment({input, input_size}, {output, output_size}, out, message);
  });
}
