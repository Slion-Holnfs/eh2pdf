#include <avif/avif.h>
#include <stdint.h>

#ifdef _WIN32
#define EH_EXPORT __declspec(dllexport)
#else
#define EH_EXPORT __attribute__((visibility("default")))
#endif

typedef struct {
    uint32_t width;
    uint32_t height;
    size_t length;
    uint8_t *pixels;
    uint32_t bits;
    avifRWData icc;
} EhAvifPage;

// Register the owned slot before decode so a cancelled Dart worker can release
// a successful pixel allocation even when it never resumes the caller.
EH_EXPORT EhAvifPage *eh2pdf_avif_output_new_v3(void) {
    EhAvifPage *page = avifAlloc(sizeof(*page));
    if (page) {
        page->width = 0;
        page->height = 0;
        page->length = 0;
        page->pixels = NULL;
        page->bits = 0;
        page->icc.data = NULL;
        page->icc.size = 0;
    }
    return page;
}

EH_EXPORT void eh2pdf_avif_output_free_v3(void *value) {
    EhAvifPage *page = value;
    if (!page) return;
    avifFree(page->pixels);
    avifRWDataFree(&page->icc);
    avifFree(page);
}

enum { PROBE, DECODE_RGBA8, DECODE_NATIVE_DEPTH };

EH_EXPORT int eh2pdf_avif_page_v3(const uint8_t *bytes, size_t size, EhAvifPage *output, int decode) {
    if (!bytes || !size || size > PTRDIFF_MAX || !output || output->pixels || output->icc.data ||
        decode < PROBE || decode > DECODE_NATIVE_DEPTH) {
        return AVIF_RESULT_INVALID_ARGUMENT;
    }
    avifDecoder *decoder = avifDecoderCreate();
    if (!decoder) return AVIF_RESULT_OUT_OF_MEMORY;
    // Match the Rust image decoder's default 512 MiB allocation limit.
    const uint32_t maxRgbaBytes = 512u * 1024u * 1024u;
    const uint32_t maxRgbaPixels = maxRgbaBytes / 4u;
    if (decode && decoder->imageSizeLimit > maxRgbaPixels) decoder->imageSizeLimit = maxRgbaPixels;
    avifResult result = avifDecoderSetIOMemory(decoder, bytes, size);
    if (result == AVIF_RESULT_OK) result = avifDecoderParse(decoder);
    if (result == AVIF_RESULT_OK && decode) {
        if (decode == DECODE_NATIVE_DEPTH && decoder->image->depth > 8 &&
            decoder->imageSizeLimit > maxRgbaBytes / 8u) {
            decoder->imageSizeLimit = maxRgbaBytes / 8u;
        }
        if ((uint64_t)decoder->image->width * decoder->image->height > decoder->imageSizeLimit) {
            result = AVIF_RESULT_INVALID_ARGUMENT;
        } else {
            result = avifDecoderNextImage(decoder);
        }
    }
    if (result == AVIF_RESULT_OK) {
        output->width = decoder->image->width;
        output->height = decoder->image->height;
        if (decode) {
            avifRGBImage rgb;
            avifRGBImageSetDefaults(&rgb, decoder->image);
            rgb.depth = (decode == DECODE_NATIVE_DEPTH && decoder->image->depth > 8) ? 16 : 8;
            rgb.format = AVIF_RGB_FORMAT_RGBA;
            rgb.alphaPremultiplied = AVIF_FALSE;
            const uint32_t stride = (rgb.depth / 8u) * 4u;
            result = (!rgb.width || !rgb.height || rgb.width > UINT32_MAX / stride ||
                      (uint64_t)rgb.width * rgb.height > maxRgbaBytes / stride)
                ? AVIF_RESULT_INVALID_ARGUMENT : avifRGBImageAllocatePixels(&rgb);
            if (result == AVIF_RESULT_OK) {
                if (!rgb.pixels || rgb.rowBytes != rgb.width * stride || rgb.height > PTRDIFF_MAX / rgb.rowBytes) {
                    result = AVIF_RESULT_INVALID_ARGUMENT;
                } else {
                    result = avifImageYUVToRGB(decoder->image, &rgb);
                }
                if (result == AVIF_RESULT_OK) {
                    output->pixels = rgb.pixels;
                    output->length = (size_t)rgb.rowBytes * rgb.height;
                    output->bits = rgb.depth;
                    if (decode == DECODE_NATIVE_DEPTH) {
                        // Transfer ownership with the decoded pixels to the same finalizer.
                        output->icc = decoder->image->icc;
                        decoder->image->icc.data = NULL;
                        decoder->image->icc.size = 0;
                    }
                } else {
                    avifRGBImageFreePixels(&rgb);
                }
            }
        }
    }
    avifDecoderDestroy(decoder);
    return result;
}
