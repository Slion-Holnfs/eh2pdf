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
} EhAvifPage;

// Register the owned slot before decode so a cancelled Dart worker can release
// a successful pixel allocation even when it never resumes the caller.
EH_EXPORT EhAvifPage *eh2pdf_avif_output_new_v2(void) {
    EhAvifPage *page = avifAlloc(sizeof(*page));
    if (page) {
        page->width = 0;
        page->height = 0;
        page->length = 0;
        page->pixels = NULL;
    }
    return page;
}

EH_EXPORT void eh2pdf_avif_output_free_v2(void *value) {
    EhAvifPage *page = value;
    if (!page) return;
    avifFree(page->pixels);
    avifFree(page);
}

EH_EXPORT int eh2pdf_avif_page_v2(const uint8_t *bytes, size_t size, EhAvifPage *output, int decode) {
    if (!bytes || !size || size > PTRDIFF_MAX || !output || output->pixels) {
        return AVIF_RESULT_INVALID_ARGUMENT;
    }
    avifDecoder *decoder = avifDecoderCreate();
    if (!decoder) return AVIF_RESULT_OUT_OF_MEMORY;
    // Match the Rust image decoder's default 512 MiB allocation limit.
    const uint32_t maxRgbaPixels = 512u * 1024u * 1024u / 4u;
    if (decode && decoder->imageSizeLimit > maxRgbaPixels) decoder->imageSizeLimit = maxRgbaPixels;
    avifResult result = avifDecoderSetIOMemory(decoder, bytes, size);
    if (result == AVIF_RESULT_OK) result = avifDecoderParse(decoder);
    if (result == AVIF_RESULT_OK && decode) result = avifDecoderNextImage(decoder);
    if (result == AVIF_RESULT_OK) {
        output->width = decoder->image->width;
        output->height = decoder->image->height;
        if (decode) {
            avifRGBImage rgb;
            avifRGBImageSetDefaults(&rgb, decoder->image);
            rgb.depth = 8;
            rgb.format = AVIF_RGB_FORMAT_RGBA;
            result = avifRGBImageAllocatePixels(&rgb);
            if (result == AVIF_RESULT_OK) {
                if (!rgb.pixels || !rgb.width || !rgb.height || rgb.width > UINT32_MAX / 4 ||
                    rgb.rowBytes != rgb.width * 4 || rgb.height > PTRDIFF_MAX / rgb.rowBytes) {
                    result = AVIF_RESULT_INVALID_ARGUMENT;
                } else {
                    result = avifImageYUVToRGB(decoder->image, &rgb);
                }
                if (result == AVIF_RESULT_OK) {
                    output->pixels = rgb.pixels;
                    output->length = (size_t)rgb.rowBytes * rgb.height;
                } else {
                    avifRGBImageFreePixels(&rgb);
                }
            }
        }
    }
    avifDecoderDestroy(decoder);
    return result;
}
