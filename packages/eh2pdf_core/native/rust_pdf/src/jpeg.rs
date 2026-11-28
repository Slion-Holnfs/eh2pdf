use std::io::{self, Cursor, Read, Seek, Write};
use std::ops::Range;

use image::metadata::Orientation;
use jpeg_encoder::{ColorType, Encoder, EncodingError, ImageBuffer, JpegColorType, SamplingFactor};
use zune_core::{bytestream::ZCursor, colorspace::ColorSpace, options::DecoderOptions};
use zune_jpeg::JpegDecoder;

use crate::{ffi::Target, raster::resize_cmyk, Result};

pub(crate) struct Jpeg {
    pub width: u32,
    pub height: u32,
    pub components: u8,
    pub bits: u8,
    pub orientation: u8,
    adobe: Option<u8>,
    dct: bool,
}

impl Jpeg {
    pub fn can_embed(&self) -> bool {
        self.dct && self.bits == 8 && matches!(self.components, 1 | 3 | 4)
    }

    pub fn inverted_cmyk(&self) -> bool {
        // The Adobe transform distinguishes CMYK from YCCK. Both store
        // inverted ink values, including CMYK transform 0. PDF DeviceCMYK
        // needs the reverse Decode array to display zero ink as white.
        self.components == 4
    }

    pub fn display_size(&self) -> (u32, u32) {
        if self.orientation >= 5 {
            (self.height, self.width)
        } else {
            (self.width, self.height)
        }
    }
}

/// Read only the marker segments preceding the first scan, including long
/// EXIF/ICC headers. The entropy-coded image stays on disk for passthrough.
pub(crate) fn read_header(input: &mut (impl Read + Seek)) -> Result<Jpeg> {
    parse_header(input, None)
}

#[derive(Default)]
struct Markers {
    adobe: Option<Range<usize>>,
    metadata: Vec<(u8, Vec<u8>)>,
}

fn parse_header(input: &mut (impl Read + Seek), mut markers: Option<&mut Markers>) -> Result<Jpeg> {
    let mut marker = [0; 2];
    input.read_exact(&mut marker)?;
    if marker != [0xff, 0xd8] {
        return Err("invalid JPEG start marker".into());
    }
    let mut frame = None;
    let mut orientation = 1;
    let mut adobe = None;
    loop {
        input.read_exact(&mut marker)?;
        if marker[0] != 0xff {
            return Err("invalid JPEG marker".into());
        }
        while marker[1] == 0xff {
            input.read_exact(&mut marker[1..])?;
        }
        let tag = marker[1];
        match tag {
            0xd9 => return Err("JPEG ended before its first scan".into()),
            0x01 | 0xd0..=0xd7 => continue,
            _ => {}
        }
        let mut length = [0; 2];
        input.read_exact(&mut length)?;
        let size = u16::from_be_bytes(length)
            .checked_sub(2)
            .ok_or("invalid JPEG segment length")?;
        match tag {
            0xda => {
                let mut count = [0];
                input.read_exact(&mut count)?;
                if !(1..=4).contains(&count[0]) || size != 4 + 2 * u16::from(count[0]) {
                    return Err("invalid JPEG scan header length".into());
                }
                let mut scan = [0; 11];
                input.read_exact(&mut scan[..usize::from(size) - 1])?;
                break;
            }
            0xc0..=0xc3 | 0xc5..=0xc7 | 0xc9..=0xcb | 0xcd..=0xcf => {
                if size < 6 {
                    return Err("short JPEG frame header".into());
                }
                let mut start = [0; 6];
                input.read_exact(&mut start)?;
                let h = u16::from_be_bytes([start[1], start[2]]);
                let w = u16::from_be_bytes([start[3], start[4]]);
                if start[5] == 0 || size != 6 + 3 * u16::from(start[5]) {
                    return Err("invalid JPEG frame component table length".into());
                }
                if w == 0 || h == 0 {
                    return Err("invalid JPEG dimensions".into());
                }
                frame = Some((
                    u32::from(w),
                    u32::from(h),
                    start[5],
                    start[0],
                    matches!(tag, 0xc0..=0xc2),
                ));
                input.seek_relative(i64::from(size) - 6)?;
            }
            0xe1 | 0xee | 0xe2 if tag != 0xe2 || markers.is_some() => {
                // Segment lengths are unsigned 16-bit values, never pixel-sized.
                let mut data = vec![0; usize::from(size)];
                input.read_exact(&mut data)?;
                if tag == 0xe1 {
                    if let Some(value) = data
                        .strip_prefix(b"Exif\0\0")
                        .and_then(Orientation::from_exif_chunk)
                    {
                        orientation = value.to_exif();
                    }
                }
                if tag == 0xee && data.starts_with(b"Adobe") {
                    adobe = data.get(11).copied();
                    if let Some(info) = markers.as_deref_mut() {
                        let end = usize::try_from(input.stream_position()?)?;
                        info.adobe = Some(end - usize::from(size) - 4..end);
                    }
                } else if let Some(info) = markers.as_deref_mut() {
                    if (tag == 0xe1 && data.starts_with(b"Exif\0\0"))
                        || (tag == 0xe2 && data.starts_with(b"ICC_PROFILE\0"))
                    {
                        // Keep all profile chunks and the original EXIF
                        // segments, including their order and orientation.
                        info.metadata.push((tag - 0xe0, data));
                    }
                }
            }
            _ => {
                input.seek_relative(i64::from(size))?;
            }
        }
    }
    let (width, height, components, bits, dct) = frame.ok_or("missing JPEG frame header")?;
    Ok(Jpeg {
        width,
        height,
        components,
        bits,
        orientation,
        dct,
        adobe,
    })
}

pub(crate) fn encoder<'a, W: Write>(
    output: &'a mut W,
    quality: u8,
    exif: Option<&[u8]>,
    icc: Option<&[u8]>,
) -> Result<Encoder<&'a mut W>> {
    let mut encoder = Encoder::new(output, quality.clamp(1, 100));
    encoder.set_sampling_factor(SamplingFactor::R_4_4_4);
    if let Some(icc) = icc {
        encoder.add_icc_profile(icc)?;
    }
    if let Some(exif) = exif.filter(|data| data.len() <= 65527) {
        encoder.add_exif_metadata(exif)?;
    }
    Ok(encoder)
}

struct YcbcrRows<'a> {
    pixels: &'a [[u8; 3]],
    width: u16,
    height: u16,
}

impl ImageBuffer for YcbcrRows<'_> {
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
        let row = &self.pixels[start..start + width];
        // The decoder already produced Y, Cb, Cr. Copy each channel in bulk
        // so there is one capacity check per row instead of one per sample.
        buffers[0].extend(row.iter().map(|p| p[0]));
        buffers[1].extend(row.iter().map(|p| p[1]));
        buffers[2].extend(row.iter().map(|p| p[2]));
    }
}

pub(crate) struct JpegOutput {
    bytes: Vec<u8>,
    limit: usize,
}

impl JpegOutput {
    pub fn into_bytes(self) -> Vec<u8> {
        self.bytes
    }
}

impl Default for JpegOutput {
    fn default() -> Self {
        Self {
            bytes: Vec::new(),
            limit: usize::MAX,
        }
    }
}

impl Write for JpegOutput {
    fn write(&mut self, chunk: &[u8]) -> io::Result<usize> {
        self.write_all(chunk)?;
        Ok(chunk.len())
    }

    fn write_all(&mut self, chunk: &[u8]) -> io::Result<()> {
        if chunk.len() > self.limit - self.bytes.len() {
            return Err(io::ErrorKind::WriteZero.into());
        }
        self.bytes.extend_from_slice(chunk);
        Ok(())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

/// Recompress an embeddable JPEG in its source color space. Keeping the
/// profile, EXIF transform and CMYK Decode array also matters on resized
/// print pages: converting four ink plates to RGB loses their color mapping.
pub(crate) fn recompress(
    mut input: Vec<u8>,
    size: (u32, u32),
    target: &Target,
    can_keep_original: bool,
) -> Result<Option<Vec<u8>>> {
    let mut markers = Markers::default();
    let mut cursor = Cursor::new(&*input);
    let header = parse_header(&mut cursor, Some(&mut markers))?;
    if !header.can_embed() || header.display_size() != size {
        return Err("JPEG frame changed during compression".into());
    }
    if !input.ends_with(&[0xff, 0xd9]) && !has_end_marker(&input[cursor.position() as usize..]) {
        return Err("JPEG missing its end marker".into());
    }
    let adobe_rgb = header.components == 3 && header.adobe == Some(0);
    if let Some(segment) = markers.adobe.as_ref().filter(|_| adobe_rgb) {
        // zune interprets Adobe transform 0 with numeric component IDs as
        // CMYK even for a three-component frame. Request the three planes
        // verbatim, then pass them to the encoder as the original RGB.
        *input
            .get_mut(segment.start + 4 + 11)
            .ok_or("JPEG Adobe marker outside the input")? = 1;
    }
    let options = DecoderOptions::default()
        .set_strict_mode(true)
        .set_max_width(header.width as usize)
        .set_max_height(header.height as usize);
    let mut decoder = JpegDecoder::new_with_options(ZCursor::new(&*input), options);
    decoder.decode_headers()?;
    let color = decoder
        .input_colorspace()
        .ok_or("missing JPEG color space")?;
    if decoder.dimensions() != Some((header.width as usize, header.height as usize))
        || color.num_components() != usize::from(header.components)
    {
        return Err("JPEG frame differs from its header".into());
    }
    decoder.set_options(options.jpeg_set_out_colorspace(color));
    image::Limits::default().reserve_usize(
        decoder
            .output_buffer_size()
            .ok_or("JPEG raster too large")?,
    )?;
    let mut pixels = decoder.decode()?;
    drop(decoder);
    let color_type = match color {
        ColorSpace::Luma => ColorType::Luma,
        ColorSpace::RGB => ColorType::Rgb,
        ColorSpace::YCbCr if adobe_rgb => ColorType::Rgb,
        ColorSpace::YCbCr => ColorType::Ycbcr,
        ColorSpace::YCCK => ColorType::Ycck,
        ColorSpace::CMYK => {
            // The encoder accepts ink values and inverts them on output.
            // The decoder returned the already-inverted on-disk samples.
            for sample in &mut pixels {
                *sample = !*sample;
            }
            ColorType::Cmyk
        }
        _ => return Err("unsupported JPEG color space".into()),
    };
    let (width, height) = target.jpeg_size()?;
    let (width, height) = if header.orientation >= 5 {
        (height, width)
    } else {
        (width, height)
    };
    if (u32::from(width), u32::from(height)) != (header.width, header.height) {
        if header.components != 4 {
            return Err("expected four-channel JPEG for resized ink samples".into());
        }
        let stored = Target {
            width: u32::from(width),
            height: u32::from(height),
            quality: target.quality,
        };
        pixels = resize_cmyk(pixels, header.width, header.height, &stored)?;
    }
    let original_len = input.len();
    let strip_adobe = color_type == ColorType::Cmyk && header.adobe.is_none();
    // A markerless CMYK candidate becomes shorter after its APP14 is
    // removed. Compare its final size only after the removal.
    let bounded = can_keep_original && !strip_adobe;
    input.clear();
    let mut candidate = JpegOutput {
        bytes: input,
        limit: if bounded { original_len } else { usize::MAX },
    };
    let mut encoder = encoder(&mut candidate, target.quality, None, None)?;
    for (tag, data) in markers.metadata {
        encoder.add_app_segment(tag, data)?;
    }
    let result = if color_type == ColorType::Ycbcr {
        let (pixels, extra) = pixels.as_chunks::<3>();
        if !extra.is_empty() || pixels.len() != usize::from(width) * usize::from(height) {
            return Err("invalid JPEG sample dimensions".into());
        }
        encoder.encode_image(YcbcrRows {
            pixels,
            width,
            height,
        })
    } else {
        encoder.encode(&pixels, width, height, color_type)
    };
    // A WriteZero from this in-memory sink can only mean that the new
    // JPEG has grown past the fully decoded, validated original.
    if matches!(&result, Err(EncodingError::IoError(e)) if bounded && e.kind() == io::ErrorKind::WriteZero)
    {
        return Ok(None);
    }
    result?;
    let mut encoded = candidate.bytes;
    if strip_adobe {
        // jpeg-encoder always adds Adobe transform 0 for CMYK. Retain the
        // source's markerless representation for standalone JPEG readers.
        let mut out = Markers::default();
        parse_header(&mut Cursor::new(&encoded), Some(&mut out))?;
        let segment = out.adobe.ok_or("missing encoder CMYK marker")?;
        encoded.drain(segment);
    }
    Ok((!can_keep_original || encoded.len() < original_len).then_some(encoded))
}

// Some camera JPEGs have data after EOI. Skip stuffed bytes, restarts and
// length-prefixed inter-scan markers to find the terminator of the first image.
fn has_end_marker(mut scan: &[u8]) -> bool {
    while let Some(prefix) = scan.iter().position(|&byte| byte == 0xff) {
        scan = &scan[prefix + 1..];
        while let Some(rest) = scan.strip_prefix(&[0xff]) {
            scan = rest;
        }
        let Some((&marker, rest)) = scan.split_first() else {
            break;
        };
        scan = rest;
        match marker {
            0xd9 => return true,
            0x00 | 0x01 | 0xd0..=0xd7 => {}
            0xd8 => return false,
            _ => {
                let [hi, lo, ..] = *scan else { break };
                let length = usize::from(u16::from_be_bytes([hi, lo]));
                if length < 2 || length > scan.len() {
                    break;
                }
                scan = &scan[length..];
            }
        }
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;
    use jpeg_encoder::{ColorType, Encoder};
    use std::io::Cursor;

    #[test]
    fn incomplete_frame_and_scan_metadata_are_rejected() {
        let mut bytes = Vec::new();
        Encoder::new(&mut bytes, 90)
            .encode(&[20; 12], 2, 2, ColorType::Rgb)
            .unwrap();
        let frame = bytes
            .windows(2)
            .position(|tag| tag == [0xff, 0xc0])
            .unwrap();
        let scan = bytes
            .windows(2)
            .position(|tag| tag == [0xff, 0xda])
            .unwrap();
        let mut mismatch = bytes.clone();
        mismatch[frame + 9] = 4;
        assert!(read_header(&mut Cursor::new(mismatch)).is_err());
        assert!(read_header(&mut Cursor::new(&bytes[..scan + 5])).is_err());
    }

    #[test]
    fn jpeg_color_spaces_and_adobe_inversion() {
        for (color, count, inverted) in [
            (ColorType::Luma, 1, false),
            (ColorType::Rgb, 3, false),
            (ColorType::Cmyk, 4, true),
            (ColorType::CmykAsYcck, 4, true),
        ] {
            let mut bytes = Vec::new();
            Encoder::new(&mut bytes, 90)
                .encode(&vec![64; 8 * 6 * count], 8, 6, color)
                .unwrap();
            let jpeg = read_header(&mut Cursor::new(bytes)).unwrap();
            assert_eq!((jpeg.width, jpeg.height), (8, 6));
            assert_eq!(usize::from(jpeg.components), count);
            assert_eq!(jpeg.inverted_cmyk(), inverted);
        }
    }

    #[test]
    fn incomplete_entropy_cannot_reuse_a_smaller_damaged_original() {
        let target = Target {
            width: 24,
            height: 32,
            quality: 80,
        };
        let mut bytes = Vec::new();
        Encoder::new(&mut bytes, 99)
            .encode(&[64; 24 * 32 * 3], 24, 32, ColorType::Rgb)
            .unwrap();
        bytes.extend_from_slice(b"valid trailing data");
        assert!(recompress(bytes.clone(), (24, 32), &target, true).is_ok());
        let mut cursor = Cursor::new(&bytes);
        read_header(&mut cursor).unwrap();
        bytes.truncate(cursor.position() as usize + 1);
        assert!(recompress(bytes, (24, 32), &target, true).is_err());
        assert!(!has_end_marker(&[
            0xff, 0x00, 0xd9, 0xff, 0xe1, 0, 4, 0xff, 0xd9
        ]));
    }

    #[test]
    fn bounded_candidate_matches_finishing_the_whole_encode() {
        let (width, height) = (151u16, 103u16);
        let raw: Vec<_> = (0..usize::from(width) * usize::from(height) * 3)
            .map(|i| (i * 79 + i / 37) as u8)
            .collect();
        let mut kept = false;
        let mut replaced = false;
        for source_quality in [12, 100] {
            let mut source = Vec::new();
            Encoder::new(&mut source, source_quality)
                .encode(&raw, width, height, ColorType::Rgb)
                .unwrap();
            let size = (u32::from(width), u32::from(height));
            for quality in [25, 80, 97] {
                let target = Target {
                    width: size.0,
                    height: size.1,
                    quality,
                };
                let full = recompress(source.clone(), size, &target, false)
                    .unwrap()
                    .unwrap();
                let expected = (full.len() < source.len()).then_some(full);
                let candidate = recompress(source.clone(), size, &target, true).unwrap();
                kept |= candidate.is_none();
                replaced |= candidate.is_some();
                assert_eq!(candidate, expected);
            }
        }
        assert!(kept && replaced);
    }

    #[test]
    fn recompression_preserves_profiles_exif_and_cmyk_polarity() {
        const EXIF: &[u8] = b"II\x2a\0\x08\0\0\0\x01\0\x12\x01\x03\0\x01\0\0\0\x06\0\0\0\0\0\0\0";
        for (color, components, space, markerless) in [
            (ColorType::Luma, 1, b"GRAY", false),
            (ColorType::Rgb, 3, b"RGB ", false),
            (ColorType::Cmyk, 4, b"CMYK", false),
            (ColorType::Cmyk, 4, b"CMYK", true),
            (ColorType::CmykAsYcck, 4, b"CMYK", false),
        ] {
            let mut source = Vec::new();
            let mut icc = [0; 128];
            icc[16..20].copy_from_slice(space);
            // Two uniform swatches keep the sample comparisons independent
            // of the quantization and spatial filters at their boundary.
            let mut pixels = Vec::new();
            for _ in 0..16 {
                for x in 0..32 {
                    let swatch = if x < 16 {
                        [22, 75, 188, 99]
                    } else {
                        [152, 47, 113, 9]
                    };
                    pixels.extend_from_slice(&swatch[..components]);
                }
            }
            encoder(&mut source, 96, Some(EXIF), Some(&icc))
                .unwrap()
                .encode(&pixels, 32, 16, color)
                .unwrap();
            if markerless {
                let mut markers = Markers::default();
                parse_header(&mut Cursor::new(&source), Some(&mut markers)).unwrap();
                source.drain(markers.adobe.unwrap());
            }
            let header = read_header(&mut Cursor::new(&source)).unwrap();
            let expected = image::load_from_memory(&source).unwrap().to_rgb8();
            let sizes: &[(u32, u32)] = if components == 4 {
                &[(16, 32), (8, 16), (32, 64)]
            } else {
                &[(16, 32)]
            };
            for &(width, height) in sizes {
                let target = Target {
                    width,
                    height,
                    quality: 82,
                };
                let encoded = recompress(source.clone(), header.display_size(), &target, false)
                    .unwrap()
                    .unwrap();
                if (width, height) == header.display_size() {
                    let bounded =
                        recompress(source.clone(), (width, height), &target, true).unwrap();
                    assert_eq!(
                        bounded.as_deref(),
                        (encoded.len() < source.len()).then_some(encoded.as_slice())
                    );
                }
                let result = read_header(&mut Cursor::new(&encoded)).unwrap();
                assert_eq!(result.components, header.components);
                assert_eq!(result.display_size(), (width, height));
                assert_eq!(result.orientation, 6);
                assert_eq!(result.inverted_cmyk(), header.inverted_cmyk());
                let mut decoder = JpegDecoder::new(ZCursor::new(&encoded));
                decoder.decode_headers().unwrap();
                assert_eq!(decoder.icc_profile().as_deref(), Some(&icc[..]));
                assert_eq!(decoder.exif().map(Vec::as_slice), Some(EXIF));
                let actual = image::load_from_memory(&encoded).unwrap().to_rgb8();
                for x in [8, 24] {
                    for (a, b) in actual
                        .get_pixel(x * height / 32, width / 2)
                        .0
                        .into_iter()
                        .zip(expected.get_pixel(x, 8).0)
                    {
                        assert!(a.abs_diff(b) <= 8, "{color:?} at {x}: {a} vs {b}");
                    }
                }
            }
        }
    }
}
