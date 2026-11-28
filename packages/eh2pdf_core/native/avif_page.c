#include <avif/avif.h>

#ifdef _WIN32
#define EH_EXPORT __declspec(dllexport)
#else
#define EH_EXPORT __attribute__((visibility("default")))
#endif

// Install a finalizer on this slot before starting a potentially long decode.
// Its pixel pointer remains reachable if Dart cancels the worker during the call.
EH_EXPORT uint8_t **eh2pdf_avif_output_new(void) {
    uint8_t **slot = avifAlloc(sizeof(*slot));
    if (slot) *slot = NULL;
    return slot;
}

EH_EXPORT void eh2pdf_avif_output_free(void *value) {
    uint8_t **slot = value;
    if (!slot) return;
    avifFree(*slot);
    avifFree(slot);
}

// A null output requests dimensions only. The caller owns successful RGBA
// output and releases it with eh2pdf_avif_free.
EH_EXPORT int eh2pdf_avif_page(const uint8_t *bytes, size_t size, uint32_t dimensions[2], uint8_t **pixels) {
    avifDecoder *decoder = avifDecoderCreate();
    if (!decoder) return AVIF_RESULT_OUT_OF_MEMORY;
    avifResult result = avifDecoderSetIOMemory(decoder, bytes, size);
    if (result == AVIF_RESULT_OK) result = avifDecoderParse(decoder);
    if (result == AVIF_RESULT_OK) {
        dimensions[0] = decoder->image->width;
        dimensions[1] = decoder->image->height;
        if (pixels) {
            result = avifDecoderNextImage(decoder);
            if (result == AVIF_RESULT_OK) {
                avifRGBImage rgb;
                avifRGBImageSetDefaults(&rgb, decoder->image);
                rgb.depth = 8;
                rgb.format = AVIF_RGB_FORMAT_RGBA;
                result = avifRGBImageAllocatePixels(&rgb);
                if (result == AVIF_RESULT_OK) {
                    result = avifImageYUVToRGB(decoder->image, &rgb);
                    if (result == AVIF_RESULT_OK) *pixels = rgb.pixels;
                    else avifRGBImageFreePixels(&rgb);
                }
            }
        }
    }
    avifDecoderDestroy(decoder);
    return result;
}

EH_EXPORT void eh2pdf_avif_free(uint8_t *pixels) {
    avifFree(pixels);
}
