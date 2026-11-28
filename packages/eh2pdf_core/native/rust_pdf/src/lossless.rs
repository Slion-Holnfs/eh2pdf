use std::borrow::Cow;
use std::fs::File;
use std::io::{self, BufRead, BufReader, Seek, Write};

use fast_image_resize::{images::Image, MulDiv, PixelType};
use image::{
    metadata::Orientation, DynamicImage, ExtendedColorType, ImageBuffer, ImageDecoder, ImageFormat,
    Limits,
};
use tiff::{
    decoder::{Decoder as TiffDecoder, DecodingResult},
    tags::{ExtraSamples, Tag},
};
use zune_core::{colorspace::ColorSpace, options::DecoderOptions};
use zune_jpeg::JpegDecoder;

use crate::{
    ffi::{Offsets, PageSpec, Target},
    jpeg::{self, Jpeg},
    page::{write_lossless_fragment, LosslessImage, Prediction, RgbFlate},
    raster::{raster_decoder, resize_box},
    Result,
};

pub(crate) struct Samples<'a> {
    bytes: Cow<'a, [u8]>,
    width: u32,
    height: u32,
    color: ExtendedColorType,
}

type DecodedRaster = (Samples<'static>, Option<Vec<u8>>);

// Continuous-tone pages often have a different, nearby value in each adjacent
// pixel. Encoding their horizontal differences (PDF TIFF predictor 2) makes
// those values cheaper to deflate. Sample a bounded number of neighbors so
// flat ink, small pages and uncorrelated noise keep the ordinary Flate stream.
fn predict_horizontal<const CHANNELS: usize>(bytes: &mut [u8], width: u32) -> Result<Prediction> {
    if bytes.len() < 128 * 1024 || width < 32 {
        return Ok(Prediction::None);
    }
    let step = bytes.len() / 1024;
    let neighbors = bytes[CHANNELS..].iter().zip(bytes.iter()).step_by(step);
    let mut nearby = 0;
    let mut count = 0;
    for (&sample, &left) in neighbors {
        nearby += usize::from((1..=31).contains(&sample.abs_diff(left)));
        count += 1;
    }
    if nearby * 2 <= count {
        return Ok(Prediction::None);
    }
    let row_bytes = width as usize * CHANNELS;
    // A regularly repeating color ramp can have small deltas and already
    // deflate very well. Compare the actual encoders on three 4 KiB strips.
    let mut ordinary = flate2::write::ZlibEncoder::new(Vec::new(), flate2::Compression::fast());
    let mut predicted = fdeflate::Compressor::new(Vec::new())?;
    let mut strip = [0; 4096];
    let mut rgb = Vec::new();
    for quarter in 1..=3 {
        let start = bytes.len() / 4 * quarter;
        ordinary.write_all(&bytes[start..][..strip.len()])?;
        for (j, output) in strip.iter_mut().enumerate() {
            let i = start + j;
            *output = if i % row_bytes < CHANNELS {
                bytes[i]
            } else {
                bytes[i].wrapping_sub(bytes[i - CHANNELS])
            };
        }
        predicted.write_data(&strip)?;
        if CHANNELS == 3 {
            // Only whole RGB pixels belong in the length-three match trial.
            let aligned = start.next_multiple_of(3) - start;
            rgb.extend_from_slice(strip[aligned..].as_chunks::<3>().0.as_flattened());
        }
    }
    let ordinary_size = ordinary.finish()?.len();
    let predicted_size = predicted.finish()?.len();
    let mut prediction = if predicted_size * 10 < ordinary_size * 9 {
        Prediction::Horizontal
    } else {
        Prediction::None
    };
    if CHANNELS == 3
        && rgb
            .as_chunks::<3>()
            .0
            .iter()
            .filter(|[r, g, b]| r == g && g == b)
            .count()
            > rgb.len() / 6
    {
        let size = io::copy(&mut RgbFlate::new(&rgb)?, &mut io::sink())? as usize;
        if size * 10 < predicted_size.min(ordinary_size) * 9 {
            prediction = Prediction::RgbTriplets;
        }
    }
    if prediction == Prediction::None {
        return Ok(prediction);
    }
    for row in bytes.chunks_exact_mut(row_bytes) {
        // Work backwards so the left sample still holds its original value.
        for i in (CHANNELS..row.len()).rev() {
            row[i] = row[i].wrapping_sub(row[i - CHANNELS]);
        }
    }
    Ok(prediction)
}

impl<'a> Samples<'a> {
    pub(crate) fn rgba(bytes: &'a [u8], width: u32, height: u32, bits: u8) -> Result<Self> {
        let color = match bits {
            8 => ExtendedColorType::Rgba8,
            16 => ExtendedColorType::Rgba16,
            _ => return Err("unsupported RGBA sample depth".into()),
        };
        Ok(Self {
            bytes: Cow::Borrowed(bytes),
            width,
            height,
            color,
        })
    }

    fn oriented(
        mut image: DynamicImage,
        color: ExtendedColorType,
        orientation: Orientation,
    ) -> Self {
        image.apply_orientation(orientation);
        Self {
            width: image.width(),
            height: image.height(),
            bytes: Cow::Owned(image.into_bytes()),
            color,
        }
    }

    fn has_alpha(&self) -> bool {
        self.color
            .color_type()
            .is_some_and(|color| color.has_alpha())
    }

    fn bits(&self) -> u8 {
        (self.color.bits_per_pixel() / u16::from(self.color.channel_count())) as u8
    }

    fn pixel_type(&self) -> Result<PixelType> {
        use ExtendedColorType::*;
        Ok(match self.color {
            L8 => PixelType::U8,
            La8 => PixelType::U8x2,
            Rgb8 => PixelType::U8x3,
            Rgba8 | Cmyk8 => PixelType::U8x4,
            L16 => PixelType::U16,
            La16 => PixelType::U16x2,
            Rgb16 => PixelType::U16x3,
            Rgba16 | Cmyk16 => PixelType::U16x4,
            Rgb32F => PixelType::F32x3,
            Rgba32F => PixelType::F32x4,
            _ => return Err("unsupported PDF pixel layout".into()),
        })
    }

    fn into_pdf_samples(mut self, target: &Target) -> Result<Self> {
        target.validate_size()?;
        let pixel_type = self.pixel_type()?;
        let pixels = u64::from(self.width) * u64::from(self.height);
        if pixels == 0
            || pixels.checked_mul(pixel_type.size() as u64) != Some(self.bytes.len() as u64)
        {
            return Err("invalid pixel buffer dimensions".into());
        }
        Limits::default().reserve_usize(self.bytes.len())?;
        if target.width > self.width || target.height > self.height {
            return Err("lossless PDF raster target exceeds the input dimensions".into());
        }
        if (self.width, self.height) != (target.width, target.height) {
            // An FFI byte span can start at an odd address. The resizer
            // requires aligned 16-bit samples. Unscaled spans need no alignment.
            if self.bits() == 16 && self.bytes.as_ptr().align_offset(2) != 0 {
                self.bytes.to_mut();
            }
            let has_alpha = self.has_alpha();
            self.bytes = Cow::Owned(resize_box(
                self.bytes,
                self.width,
                self.height,
                pixel_type,
                target,
                has_alpha,
            )?);
            (self.width, self.height) = (target.width, target.height);
        }
        if matches!(
            self.color,
            ExtendedColorType::Rgb32F | ExtendedColorType::Rgba32F
        ) {
            // PDF integer image samples can represent up to 16 bits. Keep
            // float precision through any safety resize, then quantize once.
            let data = self.bytes.to_mut();
            for index in 0..data.len() / 4 {
                let value = f32::from_ne_bytes(data[index * 4..][..4].try_into()?);
                let sample = (value.clamp(0., 1.) * f32::from(u16::MAX)).round() as u16;
                data[index * 2..][..2].copy_from_slice(&sample.to_ne_bytes());
            }
            data.truncate(data.len() / 2);
            self.color = if self.has_alpha() {
                ExtendedColorType::Rgba16
            } else {
                ExtendedColorType::Rgb16
            };
        }
        Ok(self)
    }

    pub(crate) fn write(
        self,
        fragment: &str,
        page: &PageSpec,
        key: &[u8],
        target: &Target,
        icc: Option<&[u8]>,
    ) -> Result<Offsets> {
        let mut samples = self.into_pdf_samples(target)?;
        let has_alpha = samples.has_alpha();
        let components = samples.color.channel_count() - u8::from(has_alpha);
        let prediction = match (&mut samples.bytes, samples.color) {
            (Cow::Owned(data), ExtendedColorType::L8) => {
                predict_horizontal::<1>(data, samples.width)?
            }
            (Cow::Owned(data), ExtendedColorType::Rgb8) => {
                predict_horizontal::<3>(data, samples.width)?
            }
            (Cow::Owned(data), ExtendedColorType::Cmyk8) => {
                predict_horizontal::<4>(data, samples.width)?
            }
            _ => Prediction::None,
        };
        write_lossless_fragment(
            fragment,
            page,
            key,
            &LosslessImage {
                width: samples.width,
                height: samples.height,
                components,
                bits: samples.bits(),
                has_alpha,
                prediction,
                samples: &samples.bytes,
                icc,
            },
        )
    }
}

// image's TIFF decoder converts ink plates to RGB. Keep the four source
// components together through orientation and any safety resize. The RGBA
// buffer is only used to move groups of four samples during orientation.
fn tiff_inks(reader: impl BufRead + Seek, color: ExtendedColorType) -> Result<DynamicImage> {
    let mut tiff = TiffDecoder::new(reader)?;
    let (width, height) = tiff.dimensions()?;
    let layout = tiff.image_buffer_layout()?;
    let pixels = u64::from(width) * u64::from(height);
    if pixels.checked_mul(u64::from(color.bits_per_pixel() / 8)) != Some(layout.complete_len as u64)
        || !matches!(layout.planes, 1 | 4)
    {
        return Err("invalid TIFF ink plane layout".into());
    }
    let mut limits = Limits::default();
    limits.reserve_usize(layout.complete_len)?;
    if layout.planes == 4 {
        limits.reserve_usize(layout.complete_len)?;
    }
    let mut tiff_limits = tiff::decoder::Limits::default();
    tiff_limits.decoding_buffer_size = layout.complete_len;
    tiff_limits.intermediate_buffer_size =
        usize::try_from(limits.max_alloc.unwrap_or(u64::MAX)).unwrap_or(usize::MAX);
    let mut decoded = DecodingResult::U8(Vec::new());
    tiff.with_limits(tiff_limits)
        .read_image_to_buffer(&mut decoded)?;

    fn interleave<T: Copy>(planes: usize, samples: Vec<T>) -> Vec<T> {
        if planes == 1 {
            return samples;
        }
        let pixels = samples.len() / 4;
        let mut packed = Vec::with_capacity(samples.len());
        for i in 0..pixels {
            packed.extend([
                samples[i],
                samples[pixels + i],
                samples[2 * pixels + i],
                samples[3 * pixels + i],
            ]);
        }
        packed
    }
    let image = match (decoded, color) {
        (DecodingResult::U8(data), ExtendedColorType::Cmyk8) => {
            ImageBuffer::from_raw(width, height, interleave(layout.planes, data))
                .map(DynamicImage::ImageRgba8)
        }
        (DecodingResult::U16(data), ExtendedColorType::Cmyk16) => {
            ImageBuffer::from_raw(width, height, interleave(layout.planes, data))
                .map(DynamicImage::ImageRgba16)
        }
        _ => None,
    };
    image.ok_or_else(|| "invalid TIFF ink sample buffer".into())
}

// Oversized JPEGs reach the raster path even when only the file byte limit
// was exceeded. Read their four channels without combining black into RGB.
fn jpeg_inks(reader: impl BufRead + Seek, header: &Jpeg) -> Result<DecodedRaster> {
    let options = DecoderOptions::default()
        .set_strict_mode(true)
        .set_max_width(header.width as usize)
        .set_max_height(header.height as usize);
    let mut decoder = JpegDecoder::new_with_options(reader, options);
    decoder.decode_headers()?;
    let space = decoder
        .input_colorspace()
        .ok_or("missing JPEG color space")?;
    if !matches!(space, ColorSpace::CMYK | ColorSpace::YCCK)
        || decoder.dimensions() != Some((header.width as usize, header.height as usize))
    {
        return Err("JPEG ink planes differ from the frame header".into());
    }
    decoder.set_options(options.jpeg_set_out_colorspace(space));
    Limits::default().reserve_usize(
        decoder
            .output_buffer_size()
            .ok_or("JPEG raster too large")?,
    )?;
    let mut pixels = decoder.decode()?;
    let icc = decoder.icc_profile();
    drop(decoder);
    if space == ColorSpace::CMYK {
        for sample in &mut pixels {
            *sample = !*sample;
        }
    } else {
        // Adobe transform 2 stores BT.601 full-range YCbCr of the three
        // ink plates and an inverted black plate. Use the decoder's 14-bit
        // inverse coefficients and rounding, retaining black independently.
        for pixel in pixels.as_chunks_mut::<4>().0 {
            let y = (i32::from(pixel[0]) << 14) + 8191;
            let cb = i32::from(pixel[1]) - 128;
            let cr = i32::from(pixel[2]) - 128;
            let sample = |value: i32| (value >> 14).clamp(0, 255) as u8;
            *pixel = [
                sample(y + 22970 * cr),
                sample(y - 5638 * cb - 11700 * cr),
                sample(y + 29032 * cb),
                !pixel[3],
            ];
        }
    }
    let inks = ImageBuffer::from_raw(header.width, header.height, pixels)
        .ok_or("invalid JPEG ink sample buffer")?;
    let orientation =
        Orientation::from_exif(header.orientation).unwrap_or(Orientation::NoTransforms);
    Ok((
        Samples::oriented(
            DynamicImage::ImageRgba8(inks),
            ExtendedColorType::Cmyk8,
            orientation,
        ),
        icc,
    ))
}

// The generic JPEG reader copies the entire compressed file before decoding.
// On safety-resized pages that allocation overlaps the full-size pixel buffer.
fn read_jpeg_pixels(reader: impl BufRead + Seek, header: &Jpeg) -> Result<Option<DecodedRaster>> {
    let (width, height) = (header.width, header.height);
    let options = DecoderOptions::default()
        .set_strict_mode(true)
        .set_max_width(width as usize)
        .set_max_height(height as usize);
    let mut decoder = JpegDecoder::new_with_options(reader, options);
    decoder.decode_headers()?;
    if decoder.dimensions() != Some((width as usize, height as usize)) {
        return Err("JPEG dimensions changed during decode".into());
    }
    let (output, color) = match (header.components, decoder.input_colorspace()) {
        (1, Some(ColorSpace::Luma)) => (ColorSpace::Luma, ExtendedColorType::L8),
        (3, Some(ColorSpace::RGB | ColorSpace::YCbCr)) => {
            (ColorSpace::RGB, ExtendedColorType::Rgb8)
        }
        _ => return Ok(None),
    };
    decoder.set_options(options.jpeg_set_out_colorspace(output));
    let bytes = u64::from(width) * u64::from(height) * u64::from(color.channel_count());
    let mut limits = Limits::default();
    limits.check_dimensions(width, height)?;
    limits.reserve(bytes)?;
    let len = usize::try_from(bytes)?;
    if decoder.output_buffer_size() != Some(len) {
        return Err("unexpected JPEG sample buffer length".into());
    }
    let orientation = decoder
        .exif()
        .and_then(|chunk| Orientation::from_exif_chunk(chunk))
        .unwrap_or(Orientation::NoTransforms);
    let icc = decoder.icc_profile();
    let mut pixels = vec![0; len];
    decoder.decode_into(&mut pixels)?;
    let image = if output == ColorSpace::Luma {
        ImageBuffer::from_raw(width, height, pixels).map(DynamicImage::ImageLuma8)
    } else {
        ImageBuffer::from_raw(width, height, pixels).map(DynamicImage::ImageRgb8)
    }
    .ok_or("invalid JPEG sample buffer")?;
    Ok(Some((Samples::oriented(image, color, orientation), icc)))
}

fn decode(mut reader: impl BufRead + Seek) -> Result<DecodedRaster> {
    let format = image::guess_format(reader.fill_buf()?).ok();
    if format == Some(ImageFormat::Jpeg) {
        let header = jpeg::read_header(&mut reader)?;
        reader.rewind()?;
        if header.components == 4 && header.can_embed() {
            return jpeg_inks(reader, &header);
        }
        if header.can_embed() {
            match read_jpeg_pixels(&mut reader, &header) {
                Ok(Some(raster)) => return Ok(raster),
                // Preserve the compatibility decoder for unusual component
                // layouts and JPEG variants that need its unsupported status.
                Ok(None) => {}
                Err(err)
                    if matches!(
                        err.downcast_ref::<zune_jpeg::errors::DecodeErrors>(),
                        Some(zune_jpeg::errors::DecodeErrors::Unsupported(_))
                    ) => {}
                Err(err) => return Err(err),
            }
            reader.rewind()?;
        }
    }
    let is_tiff = format == Some(ImageFormat::Tiff);
    let mut decoder = raster_decoder(&mut reader)?;
    let icc = decoder.icc_profile()?;
    let original = decoder.original_color_type();
    let orientation = decoder.orientation()?;
    let inks = is_tiff
        && matches!(
            original,
            ExtendedColorType::Cmyk8 | ExtendedColorType::Cmyk16
        );
    let color = if inks {
        original
    } else {
        decoder.color_type().into()
    };
    let mut samples = if !inks && orientation == Orientation::NoTransforms {
        // Read directly into the final allocation even for 16-bit PNG/TIFF.
        // ImageDecoder returns integer and float samples in native byte order.
        let (width, height) = decoder.dimensions();
        let mut bytes = vec![0; usize::try_from(decoder.total_bytes())?];
        decoder.read_image(&mut bytes)?;
        Samples {
            bytes: Cow::Owned(bytes),
            width,
            height,
            color,
        }
    } else {
        let image = if inks {
            drop(decoder);
            reader.rewind()?;
            tiff_inks(&mut reader, color)?
        } else {
            DynamicImage::from_decoder(decoder)?
        };
        Samples::oriented(image, color, orientation)
    };
    if is_tiff && samples.has_alpha() {
        reader.rewind()?;
        let associated = TiffDecoder::new(reader)?
            .find_tag_unsigned_vec::<u16>(Tag::ExtraSamples)?
            .is_some_and(|kinds| kinds.first() == Some(&ExtraSamples::AssociatedAlpha.to_u16()));
        if associated {
            // A PDF soft mask contains straight alpha. Associated TIFF colors
            // already include that factor, so divide it out exactly once.
            let pixel_type = samples.pixel_type()?;
            let mut image = Image::from_slice_u8(
                samples.width,
                samples.height,
                samples.bytes.to_mut(),
                pixel_type,
            )?;
            MulDiv::new().divide_alpha_inplace(&mut image)?;
        }
    }
    Ok((samples, icc))
}

pub(crate) fn prepare_raster(
    input: &str,
    fragment: &str,
    page: &PageSpec,
    key: &[u8],
    target: &Target,
) -> Result<Offsets> {
    target.validate_size()?;
    let (samples, profile) = decode(BufReader::new(File::open(input)?))?;
    samples.write(fragment, page, key, target, profile.as_deref())
}

#[cfg(test)]
mod tests {
    use super::*;
    use image::{codecs::png::PngEncoder, ImageEncoder};
    use std::io::Cursor;
    use tiff::encoder::{colortype, TiffEncoder};

    fn target(width: u32, height: u32) -> Target {
        Target {
            width,
            height,
            quality: 1,
        }
    }

    #[test]
    fn horizontal_prediction_preserves_each_scanline_and_channel() {
        fn check<const CHANNELS: usize>() {
            let width = 257;
            let row_len = width * CHANNELS;
            let mut random = 75486132u32;
            let source: Vec<_> = (0..row_len * 530)
                .map(|i| {
                    random = random.wrapping_mul(1664525).wrapping_add(1013904223);
                    ((i / CHANNELS) * (1 + i % CHANNELS)
                        + i / row_len * 67
                        + i % CHANNELS * 43
                        + (random >> 28) as usize) as u8
                })
                .collect();
            let mut data = source.clone();
            assert_ne!(
                predict_horizontal::<CHANNELS>(&mut data, width as u32).unwrap(),
                Prediction::None
            );
            for row in data.chunks_exact_mut(row_len) {
                for i in CHANNELS..row.len() {
                    row[i] = row[i].wrapping_add(row[i - CHANNELS]);
                }
            }
            assert_eq!(data, source);
            let mut solid = vec![243; source.len()];
            assert_eq!(
                predict_horizontal::<CHANNELS>(&mut solid, width as u32).unwrap(),
                Prediction::None
            );
            assert!(solid.iter().all(|&v| v == 243));
            let ramp: Vec<_> = (0..source.len()).map(|i| (i / CHANNELS) as u8).collect();
            let mut repeated = ramp.clone();
            assert_eq!(
                predict_horizontal::<CHANNELS>(&mut repeated, width as u32).unwrap(),
                Prediction::None
            );
            assert_eq!(repeated, ramp);
        }
        check::<1>();
        check::<3>();
        check::<4>();
    }

    #[test]
    fn correlated_rgb_differences_round_trip_through_the_selected_flate_stream() {
        use std::io::Read;
        let width = 347;
        let mut random = 98324u32;
        let mut original = Vec::new();
        for y in 0..220 {
            for x in 0..width {
                random = random.wrapping_mul(1664525).wrapping_add(1013904223);
                let tone = (x / 4 + y + (random >> 27)) as u8;
                let red = tone.wrapping_add((x / 24 + y / 3) as u8);
                let blue = tone.wrapping_sub((x / 33 + y / 2) as u8);
                original.extend([red, tone, blue]);
            }
        }
        let mut predicted = original.clone();
        assert_eq!(
            predict_horizontal::<3>(&mut predicted, width).unwrap(),
            Prediction::RgbTriplets
        );
        let mut encoded = Vec::new();
        RgbFlate::new(&predicted)
            .unwrap()
            .read_to_end(&mut encoded)
            .unwrap();
        let mut pixels = Vec::new();
        flate2::read::ZlibDecoder::new(&encoded[..])
            .read_to_end(&mut pixels)
            .unwrap();
        for row in pixels.chunks_exact_mut(width as usize * 3) {
            for i in 3..row.len() {
                row[i] = row[i].wrapping_add(row[i - 3]);
            }
        }
        assert_eq!(pixels, original);
    }

    const ROTATE_90: &[u8] = b"II\x2a\0\x08\0\0\0\x01\0\x12\x01\x03\0\x01\0\0\0\x06\0\0\0\0\0\0\0";

    #[test]
    fn streamed_jpeg_matches_reference_pixels_orientation_and_icc() {
        use jpeg_encoder::ColorType;
        let profile: Vec<u8> = (0..193).map(|i| (i * 7) as u8).collect();
        for (layout, channels) in [(ColorType::Luma, 1), (ColorType::Rgb, 3)] {
            for progressive in [false, true] {
                let data: Vec<u8> = (0..37 * 49 * channels).map(|i| (i * 13) as u8).collect();
                let mut jpeg = Vec::new();
                let mut encoder =
                    jpeg::encoder(&mut jpeg, 91, Some(ROTATE_90), Some(&profile)).unwrap();
                encoder.set_progressive(progressive);
                encoder.encode(&data, 37, 49, layout).unwrap();
                let mut reference = raster_decoder(Cursor::new(&jpeg)).unwrap();
                let orientation = reference.orientation().unwrap();
                let mut expected = DynamicImage::from_decoder(reference).unwrap();
                expected.apply_orientation(orientation);

                jpeg.resize(jpeg.len() + 128 * 1024, 0);
                let mut reader = BufReader::with_capacity(4096, Cursor::new(jpeg));
                let (actual, icc) = decode(&mut reader).unwrap();
                assert_eq!(icc.as_deref(), Some(profile.as_slice()));
                assert_eq!((actual.width, actual.height), (49, 37));
                assert_eq!(actual.color, expected.color().into());
                assert_eq!(actual.bytes.as_ref(), expected.as_bytes());
                assert!(reader.get_ref().position() < 32 * 1024);
            }
        }
    }

    #[test]
    fn streamed_jpeg_rejects_oversized_declared_raster_before_allocating() {
        let mut jpg = Vec::new();
        jpeg::encoder(&mut jpg, 80, None, None)
            .unwrap()
            .encode(&[10; 3 * 4 * 4], 4, 4, jpeg_encoder::ColorType::Rgb)
            .unwrap();
        let sof = jpg.windows(2).position(|v| v == [0xff, 0xc0]).unwrap();
        jpg[sof + 5..sof + 9].copy_from_slice(&[0xf0, 0, 0xf0, 0]);
        let error = decode(Cursor::new(jpg))
            .err()
            .expect("oversized JPEG accepted");
        assert!(matches!(
            error.downcast_ref::<image::ImageError>(),
            Some(image::ImageError::Limits(_))
        ));
    }

    #[test]
    fn png_orientation_preserves_native_depth_and_hidden_colors() {
        for color in [
            ExtendedColorType::La16,
            ExtendedColorType::Rgb16,
            ExtendedColorType::Rgba16,
        ] {
            let channels = usize::from(color.channel_count());
            let mut pixels: Vec<_> = (0..6 * channels).map(|i| (i * 1303 + 27) as u16).collect();
            pixels[channels - 1] = 0;
            let native: Vec<_> = pixels.iter().flat_map(|s| s.to_ne_bytes()).collect();
            let mut png = Vec::new();
            let mut encoder = PngEncoder::new(&mut png);
            encoder.set_exif_metadata(ROTATE_90.to_vec()).unwrap();
            encoder.write_image(&native, 2, 3, color).unwrap();
            let (samples, _) = decode(Cursor::new(png)).unwrap();
            let actual = samples.into_pdf_samples(&target(3, 2)).unwrap();
            let expected: Vec<_> = [4, 2, 0, 5, 3, 1]
                .into_iter()
                .flat_map(|i| {
                    pixels[i * channels..][..channels]
                        .iter()
                        .flat_map(|s| s.to_ne_bytes())
                })
                .collect();
            assert_eq!((actual.width, actual.height, actual.color), (3, 2, color));
            assert_eq!(actual.bytes, expected);
        }
    }

    #[test]
    fn borrowed_rgba_safety_resize_weights_colors_by_alpha() {
        let mut bytes = vec![0];
        let rgba = [65535u16, 0, 0, 0, 0, 0, 65535, 65535];
        bytes.extend(rgba.iter().flat_map(|s| s.to_ne_bytes()));
        let input = || Samples {
            bytes: Cow::Borrowed(&bytes[1..]),
            width: 2,
            height: 1,
            color: ExtendedColorType::Rgba16,
        };
        let original = input().into_pdf_samples(&target(2, 1)).unwrap();
        assert!(matches!(original.bytes, Cow::Borrowed(_)));
        assert_eq!(original.bytes.as_ref(), &bytes[1..]);
        let resized = input().into_pdf_samples(&target(1, 1)).unwrap();
        let actual: Vec<_> = resized
            .bytes
            .as_chunks::<2>()
            .0
            .iter()
            .map(|s| u16::from_ne_bytes(*s))
            .collect();
        assert_eq!(actual, [0, 0, 65535, 32768]);
        assert!(input().into_pdf_samples(&target(3, 1)).is_err());
        assert!(input().into_pdf_samples(&target(0, 1)).is_err());
        let short = Samples {
            bytes: Cow::Borrowed(&bytes[1..8]),
            ..input()
        };
        assert!(short.into_pdf_samples(&target(2, 1)).is_err());
    }

    #[test]
    fn oversized_cmyk_and_ycck_keep_four_inks_profile_and_orientation() {
        use jpeg_encoder::ColorType::{Cmyk, CmykAsYcck};
        let mut profile = [0; 128];
        profile[16..20].copy_from_slice(b"CMYK");
        let mut swatches = Vec::new();
        for _ in 0..8 {
            for x in 0..16 {
                swatches.extend(if x < 8 {
                    [12, 55, 218, 27]
                } else {
                    [190, 139, 58, 166]
                });
            }
        }
        for (mode, markerless) in [(Cmyk, false), (Cmyk, true), (CmykAsYcck, false)] {
            let mut source = Vec::new();
            jpeg::encoder(&mut source, 100, Some(ROTATE_90), Some(&profile))
                .unwrap()
                .encode(&swatches, 16, 8, mode)
                .unwrap();
            if markerless {
                let at = source
                    .windows(2)
                    .position(|marker| marker == [0xff, 0xee])
                    .unwrap();
                let len = u16::from_be_bytes([source[at + 2], source[at + 3]]);
                source.drain(at..at + 2 + usize::from(len));
            }
            // Cross the byte limit with a valid small JPEG and trailing data;
            // its safety target keeps every decoded pixel.
            source.resize(16 * 1024 * 1024 + 1, 0);
            let (samples, icc) = decode(Cursor::new(source)).unwrap();
            assert_eq!(icc.as_deref(), Some(profile.as_slice()));
            assert_eq!(
                (samples.width, samples.height, samples.color),
                (8, 16, ExtendedColorType::Cmyk8)
            );
            let samples = samples.into_pdf_samples(&target(8, 16)).unwrap();
            for (i, inks) in samples.bytes.as_chunks::<4>().0.iter().enumerate() {
                let start = ((7 - i % 8) * 16 + i / 8) * 4;
                for (actual, expected) in inks.iter().zip(&swatches[start..start + 4]) {
                    assert!(
                        actual.abs_diff(*expected) <= 2,
                        "{mode:?} ink {actual}, expected {expected}"
                    );
                }
            }
        }
    }

    #[test]
    fn tiff_keeps_ink_plates_and_unassociates_only_declared_alpha() {
        let inks = [0x0123u16, 0x3456, 0x789a, 0xffff, 4, 3, 2, 1];
        let mut file = Cursor::new(Vec::new());
        let mut encoder = TiffEncoder::new(&mut file).unwrap();
        let mut image = encoder.new_image::<colortype::CMYK16>(2, 1).unwrap();
        image.encoder().write_tag(Tag::Orientation, 2u16).unwrap();
        image.write_data(&inks).unwrap();
        let (samples, _) = decode(Cursor::new(file.into_inner())).unwrap();
        let samples = samples.into_pdf_samples(&target(2, 1)).unwrap();
        assert_eq!(samples.color, ExtendedColorType::Cmyk16);
        let expected: Vec<_> = inks
            .as_chunks::<4>()
            .0
            .iter()
            .rev()
            .flatten()
            .flat_map(|s| s.to_ne_bytes())
            .collect();
        assert_eq!(samples.bytes, expected);

        for (kind, expected) in [(1, [64, 128, 255, 128]), (2, [32, 64, 128, 128])] {
            let mut file = Cursor::new(Vec::new());
            let mut encoder = TiffEncoder::new(&mut file).unwrap();
            let mut image = encoder.new_image::<colortype::RGBA8>(1, 1).unwrap();
            image
                .encoder()
                .write_tag(Tag::ExtraSamples, kind as u16)
                .unwrap();
            image.write_data(&[32, 64, 128, 128]).unwrap();
            let (samples, _) = decode(Cursor::new(file.into_inner())).unwrap();
            assert_eq!(&*samples.bytes, &expected);
        }
    }

    #[test]
    fn float_tiff_uses_sixteen_bit_pdf_samples() {
        let mut file = Cursor::new(Vec::new());
        TiffEncoder::new(&mut file)
            .unwrap()
            .write_image::<colortype::RGBA32Float>(1, 1, &[0.5, 1., -0.1, 0x1234 as f32 / 65535.])
            .unwrap();
        let (samples, _) = decode(Cursor::new(file.into_inner())).unwrap();
        let samples = samples.into_pdf_samples(&target(1, 1)).unwrap();
        assert_eq!(samples.color, ExtendedColorType::Rgba16);
        let expected: Vec<_> = [0x8000u16, 0xffff, 0, 0x1234]
            .into_iter()
            .flat_map(u16::to_ne_bytes)
            .collect();
        assert_eq!(samples.bytes, expected);
    }
}
