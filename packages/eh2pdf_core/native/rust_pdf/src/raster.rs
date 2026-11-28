use std::borrow::Cow;
use std::fs::File;
use std::io::{BufRead, BufReader, Cursor, Seek};

use fast_image_resize::{
    images::{Image, ImageRef},
    FilterType, PixelType, ResizeAlg, ResizeOptions, Resizer,
};
use image::{metadata::Orientation, DynamicImage, ImageDecoder, ImageReader, Limits};
use jpeg_encoder::{ColorType, Encoder, ImageBuffer, JpegColorType, SamplingFactor};

use crate::{
    ffi::{ImageInfo, ImageKind, Offsets, PageSpec, Target},
    jpeg::{self, Jpeg},
    page::write_fragment,
    Result,
};

pub(crate) fn probe_image(path: &str) -> Result<ImageInfo> {
    let input = File::open(path)?;
    let bytes = input.metadata()?.len();
    probe(BufReader::new(input), bytes)
}

pub(crate) fn probe_bytes(bytes: &[u8]) -> Result<ImageInfo> {
    probe(Cursor::new(bytes), bytes.len() as u64)
}

fn probe(mut input: impl BufRead + Seek, bytes: u64) -> Result<ImageInfo> {
    let signature = input.fill_buf()?;
    let (kind, width, height) = if signature.starts_with(&[0xff, 0xd8]) {
        let jpeg = jpeg::read_header(&mut input)?;
        let (w, h) = jpeg.display_size();
        let kind = if jpeg.can_embed() {
            ImageKind::Jpeg
        } else {
            ImageKind::Raster
        };
        (kind, w, h)
    } else if signature.get(4..8) == Some(b"ftyp")
        && matches!(
            signature.get(8..12),
            Some(b"avif" | b"avis" | b"heic" | b"heix")
        )
    {
        (ImageKind::Avif, 0, 0) // The existing bundled libavif decoder handles these.
    } else {
        let reader = ImageReader::new(input).with_guessed_format()?;
        if reader
            .format()
            .is_some_and(|format| format.reading_enabled())
        {
            let mut decoder = reader.into_decoder()?;
            let (w, h) = decoder.dimensions();
            if decoder.orientation()?.to_exif() >= 5 {
                (ImageKind::Raster, h, w)
            } else {
                (ImageKind::Raster, w, h)
            }
        } else {
            // Less common formats supported by the public Dart image API.
            (ImageKind::Other, 0, 0)
        }
    };
    Ok(ImageInfo {
        bytes,
        width,
        height,
        kind,
    })
}

struct Raster<'a> {
    pixels: Cow<'a, [u8]>,
    width: u32,
    height: u32,
    pixel_type: PixelType,
}

// Grayscale samples are already the Y plane of an RGB JPEG. Neutral chroma
// keeps the three-component JPEG expected by PDF readers without expanding
// the decoded image to a second full-size RGB allocation.
struct GrayRgbJpeg<'a> {
    luma: &'a [u8],
    width: u16,
    height: u16,
}

impl ImageBuffer for GrayRgbJpeg<'_> {
    fn get_jpeg_color_type(&self) -> JpegColorType {
        JpegColorType::Ycbcr
    }

    fn width(&self) -> u16 {
        self.width
    }

    fn height(&self) -> u16 {
        self.height
    }

    fn fill_buffers(&self, row: u16, buffers: &mut [Vec<u8>; 4]) {
        let width = usize::from(self.width);
        let start = usize::from(row) * width;
        buffers[0].extend_from_slice(&self.luma[start..start + width]);
        for chroma in &mut buffers[1..3] {
            chroma.resize(chroma.len() + width, 128);
        }
    }
}

// On enlargement a Box kernel covers just one input pixel per output
// coordinate. Walk backwards: an input pixel's index is always <= its
// destination. The decoder's allocation can therefore hold the enlarged
// image as well, including at exact half-pixel boundaries.
fn enlarge_box<const N: usize>(
    data: &mut Vec<u8>,
    src_width: usize,
    src_height: usize,
    dst_width: usize,
    dst_height: usize,
) -> Result<()> {
    let new_len = dst_width * dst_height * N;
    data.try_reserve_exact(new_len - data.len())?;
    data.resize(new_len, 0);
    let (pixels, _) = data.as_chunks_mut::<N>();
    let x_scale = src_width as f64 / dst_width as f64;
    let y_scale = src_height as f64 / dst_height as f64;
    let columns: Vec<usize> = (0..dst_width)
        .map(|x| ((x as f64 + 0.5) * x_scale) as usize)
        .collect();
    for y in (0..dst_height).rev() {
        let source = ((y as f64 + 0.5) * y_scale) as usize * src_width;
        let dest = y * dst_width;
        for (x, &src_x) in columns.iter().enumerate().rev() {
            pixels[dest + x] = pixels[source + src_x];
        }
    }
    Ok(())
}

impl Raster<'_> {
    fn encode(
        mut self,
        target: &Target,
        exif: Option<&[u8]>,
        icc: Option<&[u8]>,
    ) -> Result<Vec<u8>> {
        let width = u16::try_from(target.width)?;
        let height = u16::try_from(target.height)?;
        if width == 0
            || height == 0
            || width > 10000
            || height > 10000
            || u64::from(width) * u64::from(height) > 32_010_000
        {
            // The Dart raster plan rounds each edge to the nearest pixel.
            return Err("invalid PDF raster dimensions".into());
        }
        let input_len = u64::from(self.width) * u64::from(self.height);
        if self.width == 0
            || self.height == 0
            || input_len.checked_mul(self.pixel_type.size() as u64)
                != Some(self.pixels.len() as u64)
        {
            return Err("invalid pixel buffer dimensions".into());
        }
        let mut resized = None;
        if self.width != target.width || self.height != target.height {
            match &mut self.pixels {
                Cow::Owned(data) if self.width <= target.width && self.height <= target.height => {
                    let width = self.width as usize;
                    let height = self.height as usize;
                    let dst_width = target.width as usize;
                    let dst_height = target.height as usize;
                    match self.pixel_type {
                        PixelType::U8 => {
                            enlarge_box::<1>(data, width, height, dst_width, dst_height)?
                        }
                        PixelType::U8x3 => {
                            enlarge_box::<3>(data, width, height, dst_width, dst_height)?
                        }
                        PixelType::U8x4 => {
                            enlarge_box::<4>(data, width, height, dst_width, dst_height)?
                        }
                        _ => return Err("unsupported PDF pixel layout".into()),
                    }
                }
                pixels => {
                    let input = ImageRef::new(self.width, self.height, pixels, self.pixel_type)?;
                    let mut output = Image::new(target.width, target.height, self.pixel_type);
                    let options = ResizeOptions::new()
                        .resize_alg(ResizeAlg::Convolution(FilterType::Box))
                        .use_alpha(false);
                    Resizer::new().resize(&input, &mut output, &options)?;
                    resized = Some(output);
                }
            }
        }
        let pixels = resized.as_ref().map_or(self.pixels.as_ref(), Image::buffer);
        let mut result = Vec::new();
        let mut encoder = Encoder::new(&mut result, target.quality.clamp(1, 100));
        encoder.set_sampling_factor(SamplingFactor::R_4_4_4);
        if let Some(icc) = icc {
            encoder.add_icc_profile(icc)?;
        }
        if let Some(exif) = exif.filter(|chunk| chunk.len() <= 65527) {
            let mut app1 = b"Exif\0\0".to_vec();
            app1.extend_from_slice(exif);
            encoder.add_app_segment(1, app1)?;
        }
        match self.pixel_type {
            PixelType::U8 => {
                // Subsampling a constant chroma plane preserves every value.
                encoder.set_sampling_factor(SamplingFactor::R_4_2_0);
                encoder.encode_image(GrayRgbJpeg {
                    luma: pixels,
                    width,
                    height,
                })?;
            }
            PixelType::U8x3 => encoder.encode(pixels, width, height, ColorType::Rgb)?,
            PixelType::U8x4 => encoder.encode(pixels, width, height, ColorType::Rgba)?,
            _ => return Err("unsupported PDF pixel layout".into()),
        }
        Ok(result)
    }
}

pub(crate) fn prepare_raster(
    input: &str,
    fragment: &str,
    page: &PageSpec,
    key: &[u8],
    target: &Target,
) -> Result<Offsets> {
    let reader = ImageReader::new(BufReader::new(File::open(input)?)).with_guessed_format()?;
    let mut decoder = reader.into_decoder()?;
    let mut limits = Limits::default();
    limits.reserve(decoder.total_bytes())?;
    decoder.set_limits(limits)?;
    let orientation = decoder.orientation()?;
    let mut exif = decoder.exif_metadata()?;
    if let Some(ref mut chunk) = exif {
        let _ = Orientation::remove_from_exif_chunk(chunk);
    }
    let icc = decoder.icc_profile()?;
    // ImageDecoder reads the first composited canvas for animated inputs.
    let mut decoded = DynamicImage::from_decoder(decoder)?;
    decoded.apply_orientation(orientation);
    let width = decoded.width();
    let height = decoded.height();
    let (pixels, pixel_type) = match decoded {
        DynamicImage::ImageLuma8(gray) => (gray.into_raw(), PixelType::U8),
        gray @ (DynamicImage::ImageLumaA8(_)
        | DynamicImage::ImageLuma16(_)
        | DynamicImage::ImageLumaA16(_)) => (gray.into_luma8().into_raw(), PixelType::U8),
        DynamicImage::ImageRgb8(rgb) => (rgb.into_raw(), PixelType::U8x3),
        DynamicImage::ImageRgba8(rgba) => (rgba.into_raw(), PixelType::U8x4),
        other => (other.into_rgb8().into_raw(), PixelType::U8x3),
    };
    let jpeg = Raster {
        pixels: Cow::Owned(pixels),
        width,
        height,
        pixel_type,
    }
    .encode(target, exif.as_deref(), icc.as_deref())?;
    write_fragment(
        fragment,
        page,
        key,
        &jpeg,
        &Jpeg::rgb(target.width, target.height),
    )
}

pub(crate) fn prepare_pixels(
    rgba: &[u8],
    width: u32,
    height: u32,
    fragment: &str,
    page: &PageSpec,
    key: &[u8],
    target: &Target,
) -> Result<Offsets> {
    let jpeg = Raster {
        pixels: Cow::Borrowed(rgba),
        width,
        height,
        pixel_type: PixelType::U8x4,
    }
    .encode(target, None, None)?;
    write_fragment(
        fragment,
        page,
        key,
        &jpeg,
        &Jpeg::rgb(target.width, target.height),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn in_place_enlargement_matches_box_convolution() {
        fn compare<const N: usize>(pixel_type: PixelType) {
            for (sw, sh, dw, dh) in [
                (1, 1, 13, 2),
                (8, 5, 8, 9),
                (32, 7, 33, 14),
                (15, 13, 45, 39),
                (31, 27, 64, 27),
                (32, 16, 63, 33),
                (960, 3, 1022, 4),
                (3, 1360, 4, 1448),
            ] {
                let mut pixels: Vec<_> = (0..sw * sh * N)
                    .map(|n| (((n * 251) >> 3) % 256) as u8)
                    .collect();
                let input = ImageRef::new(sw as u32, sh as u32, &pixels, pixel_type).unwrap();
                let mut output = Image::new(dw as u32, dh as u32, pixel_type);
                let options = ResizeOptions::new()
                    .resize_alg(ResizeAlg::Convolution(FilterType::Box))
                    .use_alpha(false);
                Resizer::new()
                    .resize(&input, &mut output, &options)
                    .unwrap();
                enlarge_box::<N>(&mut pixels, sw, sh, dw, dh).unwrap();
                assert_eq!(
                    pixels,
                    output.buffer(),
                    "{sw}x{sh} -> {dw}x{dh}, {N} components"
                );
            }
        }
        compare::<1>(PixelType::U8);
        compare::<3>(PixelType::U8x3);
        compare::<4>(PixelType::U8x4);
    }
}
