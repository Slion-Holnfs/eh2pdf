use std::borrow::Cow;
use std::fs::File;
use std::io::{BufRead, BufReader, Cursor, Read, Seek, Write};

use fast_image_resize::{
    images::{Image, ImageRef},
    FilterType, PixelType, ResizeAlg, ResizeOptions, Resizer,
};
use image::{metadata::Orientation, DynamicImage, ImageDecoder, ImageReader, Limits};
use jpeg_encoder::{ColorType, ImageBuffer, JpegColorType, SamplingFactor};

use crate::{
    ffi::{ImageInfo, ImageKind, Target},
    jpeg, Result,
};

mod shrink;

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

// The decoder and AVIF ABI supply straight (unassociated) alpha. Composite
// before filtering so invisible sample colors cannot bleed into nearby edges.
fn flatten_alpha<const N: usize>(pixels: Cow<'_, [u8]>) -> Vec<u8> {
    let stride = N + 1;
    let count = pixels.len() / stride;
    let over_white = |pixel: &[u8]| -> [u8; N] {
        let alpha = u16::from(pixel[N]);
        std::array::from_fn(|c| {
            let ink = 255 - u16::from(pixel[c]);
            (255 - (ink * alpha + 127) / 255) as u8
        })
    };
    match pixels {
        Cow::Owned(mut data) => {
            // Shrink in place. Each destination ends before the next source.
            for index in 0..count {
                let color = over_white(&data[index * stride..][..stride]);
                data[index * N..][..N].copy_from_slice(&color);
            }
            data.truncate(count * N);
            data
        }
        Cow::Borrowed(data) => {
            let mut result = Vec::with_capacity(count * N);
            for pixel in data.chunks_exact(stride) {
                result.extend_from_slice(&over_white(pixel));
            }
            result
        }
    }
}

impl Target {
    pub(crate) fn validate_size(&self) -> Result<()> {
        // The Dart raster plan rounds each edge to the nearest pixel.
        if self.width == 0
            || self.height == 0
            || self.width > 10000
            || self.height > 10000
            || u64::from(self.width) * u64::from(self.height) > 32_010_000
        {
            return Err("invalid PDF raster dimensions".into());
        }
        Ok(())
    }

    pub(crate) fn jpeg_size(&self) -> Result<(u16, u16)> {
        self.validate_size()?;
        Ok((u16::try_from(self.width)?, u16::try_from(self.height)?))
    }
}

pub(crate) fn resize_box(
    samples: Cow<'_, [u8]>,
    width: u32,
    height: u32,
    pixel_type: PixelType,
    target: &Target,
    has_alpha: bool,
) -> Result<Vec<u8>> {
    let options = ResizeOptions::new()
        .resize_alg(ResizeAlg::Convolution(FilterType::Box))
        .use_alpha(has_alpha);
    let samples = match samples {
        Cow::Owned(data) if width >= target.width && height >= target.height => {
            return shrink::resize(data, width, height, pixel_type, target, options);
        }
        other => other,
    };
    let input = ImageRef::new(width, height, &samples, pixel_type)?;
    let mut output = Image::new(target.width, target.height, pixel_type);
    Resizer::new().resize(&input, &mut output, &options)?;
    Ok(output.into_vec())
}

impl<'a> Raster<'a> {
    fn check_length(&self) -> Result<()> {
        let input_len = u64::from(self.width) * u64::from(self.height);
        if self.width == 0
            || self.height == 0
            || input_len.checked_mul(self.pixel_type.size() as u64)
                != Some(self.pixels.len() as u64)
        {
            return Err("invalid pixel buffer dimensions".into());
        }
        Ok(())
    }

    fn resize(self, target: &Target) -> Result<Cow<'a, [u8]>> {
        if (self.width, self.height) == (target.width, target.height) {
            return Ok(self.pixels);
        }
        match self.pixels {
            Cow::Owned(mut data) if self.width <= target.width && self.height <= target.height => {
                let width = self.width as usize;
                let height = self.height as usize;
                let dst_width = target.width as usize;
                let dst_height = target.height as usize;
                match self.pixel_type {
                    PixelType::U8 => {
                        enlarge_box::<1>(&mut data, width, height, dst_width, dst_height)?
                    }
                    PixelType::U8x3 => {
                        enlarge_box::<3>(&mut data, width, height, dst_width, dst_height)?
                    }
                    PixelType::U8x4 => {
                        enlarge_box::<4>(&mut data, width, height, dst_width, dst_height)?
                    }
                    _ => return Err("unsupported PDF pixel layout".into()),
                }
                Ok(Cow::Owned(data))
            }
            pixels => Ok(Cow::Owned(resize_box(
                pixels,
                self.width,
                self.height,
                self.pixel_type,
                target,
                false,
            )?)),
        }
    }

    fn encode(
        mut self,
        target: &Target,
        exif: Option<&[u8]>,
        icc: Option<&[u8]>,
    ) -> Result<Vec<u8>> {
        let (width, height) = target.jpeg_size()?;
        self.check_length()?;
        if self.pixel_type == PixelType::U8x2 {
            self.pixels = Cow::Owned(flatten_alpha::<1>(self.pixels));
            self.pixel_type = PixelType::U8;
        } else if self.pixel_type == PixelType::U8x4
            && self.pixels.as_chunks::<4>().0.iter().any(|p| p[3] != 255)
        {
            if self.width == target.width
                && self.height == target.height
                && matches!(self.pixels, Cow::Owned(_))
            {
                // The JPEG encoder ignores the fourth channel. Composite in
                // place at the decoder's native stride instead of repacking RGB.
                for pixel in self.pixels.to_mut().as_chunks_mut::<4>().0 {
                    let alpha = u16::from(pixel[3]);
                    for sample in &mut pixel[..3] {
                        let ink = 255 - u16::from(*sample);
                        *sample = (255 - (ink * alpha + 127) / 255) as u8;
                    }
                }
            } else {
                self.pixels = Cow::Owned(flatten_alpha::<3>(self.pixels));
                self.pixel_type = PixelType::U8x3;
            }
        }
        let pixel_type = self.pixel_type;
        let samples = self.resize(target)?;
        let pixels = samples.as_ref();
        let mut result = jpeg::JpegOutput::default();
        let icc = icc.filter(|profile| {
            // Some decoders (e.g. CMYK TIFF) convert the source samples to
            // RGB. A standalone JPEG may only carry a matching input profile.
            let space = if pixel_type == PixelType::U8 {
                b"GRAY"
            } else {
                b"RGB "
            };
            profile.get(16..20) == Some(space)
        });
        let mut encoder = jpeg::encoder(&mut result, target.quality, exif, icc)?;
        match pixel_type {
            PixelType::U8 if icc.is_some() => {
                encoder.encode(pixels, width, height, ColorType::Luma)?
            }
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
        Ok(result.into_bytes())
    }
}

pub(crate) fn resize_cmyk(
    pixels: Vec<u8>,
    width: u32,
    height: u32,
    target: &Target,
) -> Result<Vec<u8>> {
    let raster = Raster {
        pixels: Cow::Owned(pixels),
        pixel_type: PixelType::U8x4,
        width,
        height,
    };
    raster.check_length()?;
    Ok(raster.resize(target)?.into_owned())
}

pub(crate) fn raster_decoder<'a>(
    reader: impl BufRead + Seek + 'a,
) -> Result<impl ImageDecoder + 'a> {
    let reader = ImageReader::new(reader).with_guessed_format()?;
    let mut decoder = reader.into_decoder()?;
    let mut limits = Limits::default();
    limits.reserve(decoder.total_bytes())?;
    decoder.set_limits(limits)?;
    Ok(decoder)
}

fn raster_jpeg(reader: impl BufRead + Seek, target: &Target) -> Result<Vec<u8>> {
    let mut decoder = raster_decoder(reader)?;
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
        gray @ (DynamicImage::ImageLumaA8(_) | DynamicImage::ImageLumaA16(_)) => {
            (gray.into_luma_alpha8().into_raw(), PixelType::U8x2)
        }
        gray @ DynamicImage::ImageLuma16(_) => (gray.into_luma8().into_raw(), PixelType::U8),
        DynamicImage::ImageRgb8(rgb) => (rgb.into_raw(), PixelType::U8x3),
        DynamicImage::ImageRgba8(rgba) => (rgba.into_raw(), PixelType::U8x4),
        other if other.color().has_alpha() => (other.into_rgba8().into_raw(), PixelType::U8x4),
        other => (other.into_rgb8().into_raw(), PixelType::U8x3),
    };
    Raster {
        pixels: Cow::Owned(pixels),
        width,
        height,
        pixel_type,
    }
    .encode(target, exif.as_deref(), icc.as_deref())
}

fn rgba_jpeg(rgba: &[u8], width: u32, height: u32, target: &Target) -> Result<Vec<u8>> {
    Raster {
        pixels: Cow::Borrowed(rgba),
        width,
        height,
        pixel_type: PixelType::U8x4,
    }
    .encode(target, None, None)
}

pub(crate) fn encode_pixels(
    rgba: &[u8],
    width: u32,
    height: u32,
    output: &str,
    target: &Target,
) -> Result<()> {
    let jpeg = rgba_jpeg(rgba, width, height, target)?;
    File::create_new(output)?.write_all(&jpeg)?;
    Ok(())
}

pub(crate) fn encode_file(
    input: &str,
    output: &str,
    target: &Target,
    can_keep_original: bool,
) -> Result<bool> {
    target.jpeg_size()?;
    let mut source = BufReader::new(File::open(input)?);
    let size = source.get_ref().metadata()?.len();
    // Match the passthrough safeguards before considering the original.
    // The rounded target itself has a slightly larger permitted pixel count.
    if size <= 16 * 1024 * 1024 && source.fill_buf()?.starts_with(&[0xff, 0xd8]) {
        let header = jpeg::read_header(&mut source)?;
        source.rewind()?;
        let same_size = header.display_size() == (target.width, target.height);
        if header.can_embed()
            && header.width <= 10000
            && header.height <= 10000
            && u64::from(header.width) * u64::from(header.height) <= 32_000_000
            && (same_size || header.components == 4)
        {
            let mut bytes = vec![0; usize::try_from(size)?];
            source.read_exact(&mut bytes)?;
            if !source.fill_buf()?.is_empty() {
                return Err("JPEG input changed during compression".into());
            }
            let Some(encoded) = jpeg::recompress(
                bytes,
                header.display_size(),
                target,
                can_keep_original && same_size,
            )?
            else {
                return Ok(true);
            };
            File::create_new(output)?.write_all(&encoded)?;
            return Ok(false);
        }
    }
    let jpeg = raster_jpeg(source, target)?;
    File::create_new(output)?.write_all(&jpeg)?;
    Ok(false)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn standalone_jpegs_composite_straight_alpha_before_resizing() {
        use image::{ImageFormat, LumaA, Pixel, Rgba};
        let target = Target {
            width: 12,
            height: 8,
            quality: 100,
        };
        let rgba = image::RgbaImage::from_fn(24, 16, |x, _| match x / 8 {
            0 => Rgba([253, 11, 0, 0]),
            1 => Rgba([15, 55, 95, 128]),
            _ => Rgba([40, 80, 120, 255]),
        });
        let gray = image::ImageBuffer::from_fn(24, 16, |x, _| {
            let p = rgba.get_pixel(x, 0).0;
            LumaA([u16::from(p[0]) * 257, u16::from(p[3]) * 257])
        });
        let gray = DynamicImage::ImageLumaA16(gray);
        let jpeg_from_png = |image: DynamicImage| {
            let mut png = Cursor::new(Vec::new());
            image.write_to(&mut png, ImageFormat::Png).unwrap();
            png.rewind().unwrap();
            raster_jpeg(png, &target).unwrap()
        };
        let borrowed = rgba_jpeg(rgba.as_raw(), 24, 16, &target).unwrap();
        let owned = jpeg_from_png(DynamicImage::ImageRgba8(rgba));
        assert_eq!(borrowed, owned);
        for (jpeg, expected) in [
            (owned, [[255, 255, 255], [135, 155, 175], [40, 80, 120]]),
            (jpeg_from_png(gray), [[255; 3], [135; 3], [40; 3]]),
        ] {
            assert_eq!(
                jpeg::read_header(&mut Cursor::new(&jpeg))
                    .unwrap()
                    .components,
                3
            );
            let pixels = image::load_from_memory(&jpeg).unwrap().to_rgb8();
            for (i, expected) in expected.into_iter().enumerate() {
                let pixel = pixels.get_pixel(i as u32 * 4 + 2, 4);
                for (&actual, expected) in pixel.channels().iter().zip(expected) {
                    assert!(actual.abs_diff(expected) <= 3, "{actual} vs {expected}");
                }
            }
        }
        // Averaging a transparent red and opaque blue must produce half blue
        // on white. Red from the fully transparent neighbor is invisible.
        let pair = [255, 0, 0, 0, 0, 0, 255, 255];
        let jpeg = rgba_jpeg(
            &pair,
            2,
            1,
            &Target {
                width: 1,
                height: 1,
                quality: 100,
            },
        )
        .unwrap();
        let rgb = image::load_from_memory(&jpeg).unwrap().to_rgb8();
        assert!(rgb
            .get_pixel(0, 0)
            .0
            .into_iter()
            .zip([128, 128, 255])
            .all(|(a, b)| a.abs_diff(b) < 3));
    }

    #[test]
    fn a_gray_profile_stays_with_a_single_gray_component() {
        let mut profile = [0; 128];
        profile[16..20].copy_from_slice(b"GRAY");
        let target = Target {
            width: 16,
            height: 16,
            quality: 85,
        };
        let color = Raster {
            pixels: Cow::Borrowed(&[128; 64]),
            width: 8,
            height: 8,
            pixel_type: PixelType::U8,
        }
        .encode(&target, None, Some(&profile))
        .unwrap();
        assert_eq!(
            jpeg::read_header(&mut Cursor::new(&color))
                .unwrap()
                .components,
            1
        );
        assert_eq!(
            ImageReader::new(Cursor::new(color))
                .with_guessed_format()
                .unwrap()
                .into_decoder()
                .unwrap()
                .icc_profile()
                .unwrap()
                .as_deref(),
            Some(&profile[..])
        );
    }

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
