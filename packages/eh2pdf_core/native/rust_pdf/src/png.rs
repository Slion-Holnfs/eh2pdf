use std::fs::File;
use std::io::{self, BufReader, Read, Seek, SeekFrom};

use crc32fast::Hasher as Crc32;
use flate2::read::ZlibDecoder;
use image::{metadata::Orientation, Limits};

use crate::{ffi::Target, Result};

const PNG_SIGNATURE: &[u8; 8] = b"\x89PNG\r\n\x1a\n";
const MAX_EXIF_BYTES: u64 = 1024 * 1024;
const MAX_ICCP_CHUNK_BYTES: u64 = 4 * 1024 * 1024;
const MAX_ICCP_DECOMPRESSED_BYTES: u64 = 16 * 1024 * 1024;
const MIN_UNCOMPRESSED_FALLBACK_BYTES: u64 = 64 * 1024;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) enum PngColor {
    Gray,
    Rgb,
    Indexed,
}

impl PngColor {
    pub(crate) fn stream_colors(self) -> u8 {
        match self {
            Self::Gray | Self::Indexed => 1,
            Self::Rgb => 3,
        }
    }

    pub(crate) fn icc_components(self) -> u8 {
        match self {
            Self::Gray => 1,
            Self::Rgb | Self::Indexed => 3,
        }
    }

    pub(crate) fn base_device(self) -> (&'static str, &'static [u8; 4]) {
        match self {
            Self::Gray => ("DeviceGray", b"GRAY"),
            Self::Rgb | Self::Indexed => ("DeviceRGB", b"RGB "),
        }
    }
}

pub(crate) struct PngPassthrough {
    pub width: u32,
    pub height: u32,
    pub color: PngColor,
    pub bits: u8,
    pub palette: Option<Vec<u8>>,
    pub icc: Option<Vec<u8>>,
    pub idat_ranges: Vec<(u64, u64)>,
    pub zlib_len: u64,
}

pub(crate) struct IdatReader<'a, R> {
    reader: R,
    ranges: &'a [(u64, u64)],
    index: usize,
    remaining_in_chunk: u64,
    total_remaining: u64,
}

impl<'a, R: Read + Seek> IdatReader<'a, R> {
    pub(crate) fn new(reader: R, ranges: &'a [(u64, u64)], limit: u64) -> Self {
        Self {
            reader,
            ranges,
            index: 0,
            remaining_in_chunk: 0,
            total_remaining: limit,
        }
    }
}

impl<R: Read + Seek> Read for IdatReader<'_, R> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        if buf.is_empty() || self.total_remaining == 0 {
            return Ok(0);
        }
        while self.remaining_in_chunk == 0 {
            let Some(&(offset, length)) = self.ranges.get(self.index) else {
                return Ok(0);
            };
            self.index += 1;
            if length == 0 {
                continue;
            }
            self.remaining_in_chunk = length;
            self.reader.seek(SeekFrom::Start(offset))?;
        }
        let max = (buf.len() as u64)
            .min(self.remaining_in_chunk)
            .min(self.total_remaining) as usize;
        let n = self.reader.read(&mut buf[..max])?;
        if n == 0 {
            return Err(io::Error::new(
                io::ErrorKind::UnexpectedEof,
                "PNG IDAT truncated while reading",
            ));
        }
        self.remaining_in_chunk -= n as u64;
        self.total_remaining -= n as u64;
        Ok(n)
    }
}

#[inline]
fn paeth(a: u8, b: u8, c: u8) -> u8 {
    let a = i32::from(a);
    let b = i32::from(b);
    let c = i32::from(c);
    let p = a + b - c;
    let pa = (p - a).abs();
    let pb = (p - b).abs();
    let pc = (p - c).abs();
    if pa <= pb && pa <= pc {
        a as u8
    } else if pb <= pc {
        b as u8
    } else {
        c as u8
    }
}

fn unfilter_indexed_row(filter: u8, src: &[u8], prev: &[u8], dst: &mut [u8]) -> bool {
    match filter {
        0 => dst.copy_from_slice(src),
        1 => {
            let mut left = 0u8;
            for (d, &s) in dst.iter_mut().zip(src) {
                left = s.wrapping_add(left);
                *d = left;
            }
        }
        2 => {
            for ((d, &s), &u) in dst.iter_mut().zip(src).zip(prev) {
                *d = s.wrapping_add(u);
            }
        }
        3 => {
            let mut left = 0u8;
            for ((d, &s), &u) in dst.iter_mut().zip(src).zip(prev) {
                let avg = ((u16::from(left) + u16::from(u)) >> 1) as u8;
                left = s.wrapping_add(avg);
                *d = left;
            }
        }
        4 => {
            let mut left = 0u8;
            let mut up_left = 0u8;
            for ((d, &s), &u) in dst.iter_mut().zip(src).zip(prev) {
                left = s.wrapping_add(paeth(left, u, up_left));
                *d = left;
                up_left = u;
            }
        }
        _ => return false,
    }
    true
}

fn check_palette_indices(row: &[u8], width: u32, bits: u8, entries: usize) -> bool {
    let limit = entries as u8;
    let width = width as usize;
    match bits {
        8 => row[..width].iter().all(|&index| index < limit),
        4 => {
            let full = width / 2;
            for &byte in &row[..full] {
                if (byte >> 4) >= limit || (byte & 0x0f) >= limit {
                    return false;
                }
            }
            width.is_multiple_of(2) || (row[full] >> 4) < limit
        }
        2 => {
            for x in 0..width {
                let shift = 6 - (x & 3) * 2;
                if ((row[x >> 2] >> shift) & 0x03) >= limit {
                    return false;
                }
            }
            true
        }
        1 => {
            for x in 0..width {
                let shift = 7 - (x & 7);
                if ((row[x >> 3] >> shift) & 0x01) >= limit {
                    return false;
                }
            }
            true
        }
        _ => false,
    }
}

fn stream_chunk_crc(
    reader: &mut impl Read,
    ctype: [u8; 4],
    mut remaining: u64,
    scratch: &mut [u8],
) -> io::Result<bool> {
    let mut crc = Crc32::new();
    crc.update(&ctype);
    while remaining > 0 {
        let take = (scratch.len() as u64).min(remaining) as usize;
        reader.read_exact(&mut scratch[..take])?;
        crc.update(&scratch[..take]);
        remaining -= take as u64;
    }
    let mut expected = [0u8; 4];
    reader.read_exact(&mut expected)?;
    Ok(crc.finalize() == u32::from_be_bytes(expected))
}

fn read_chunk_verified(
    reader: &mut impl Read,
    ctype: [u8; 4],
    length: usize,
) -> io::Result<Option<Vec<u8>>> {
    let mut data = vec![0u8; length];
    reader.read_exact(&mut data)?;
    let mut expected = [0u8; 4];
    reader.read_exact(&mut expected)?;
    let mut crc = Crc32::new();
    crc.update(&ctype);
    crc.update(&data);
    if crc.finalize() != u32::from_be_bytes(expected) {
        return Ok(None);
    }
    Ok(Some(data))
}

fn decode_iccp(data: &[u8]) -> Option<Vec<u8>> {
    let nul = data.iter().take(80).position(|&b| b == 0)?;
    if nul == 0 || data.get(nul + 1) != Some(&0) {
        return None;
    }
    let compressed = &data[nul + 2..];
    let mut decoder = ZlibDecoder::new(compressed).take(MAX_ICCP_DECOMPRESSED_BYTES + 1);
    let mut out = Vec::new();
    decoder.read_to_end(&mut out).ok()?;
    if out.len() as u64 > MAX_ICCP_DECOMPRESSED_BYTES {
        return None;
    }
    Some(out)
}

/// Inspect a PNG file on disk and determine whether its concatenated `IDAT`
/// zlib stream can be embedded directly into a PDF with PNG Predictor 15.
/// Any unsupported variant, malformed chunk, or invalid stream returns
/// `Ok(None)` so the caller falls back to the standard decoder.
pub(crate) fn inspect_passthrough(file: &mut File, target: &Target) -> Result<Option<PngPassthrough>> {
    let file_len = file.metadata()?.len();
    if file_len < 33 {
        return Ok(None);
    }
    file.seek(SeekFrom::Start(0))?;
    let mut ihdr: Option<(u32, u32, PngColor, u8)> = None;
    let mut palette: Option<Vec<u8>> = None;
    let mut icc: Option<Vec<u8>> = None;
    let mut seen_trns = false;
    let mut seen_idat = false;
    let mut seen_idat_end = false;
    let mut idat_ranges: Vec<(u64, u64)> = Vec::new();
    let mut total_idat_len: u64 = 0;

    {
        let mut reader = BufReader::with_capacity(64 * 1024, &mut *file);
        let mut signature = [0u8; 8];
        if reader.read_exact(&mut signature).is_err() || &signature != PNG_SIGNATURE {
            return Ok(None);
        }
        let mut offset = 8u64;
        let mut scratch = [0u8; 32 * 1024];

        loop {
            let mut header = [0u8; 8];
            if reader.read_exact(&mut header).is_err() {
                return Ok(None);
            }
            let length = u32::from_be_bytes([header[0], header[1], header[2], header[3]]) as u64;
            let ctype = [header[4], header[5], header[6], header[7]];
            let data_offset = offset + 8;
            let Some(next_offset) = data_offset
                .checked_add(length)
                .and_then(|end| end.checked_add(4))
            else {
                return Ok(None);
            };
            if length > 0x7fff_ffff || next_offset > file_len {
                return Ok(None);
            }

            if ihdr.is_none() && ctype != *b"IHDR" {
                return Ok(None);
            }

            match &ctype {
                b"IHDR" => {
                    if ihdr.is_some() || length != 13 {
                        return Ok(None);
                    }
                    let Some(data) = read_chunk_verified(&mut reader, ctype, 13).ok().flatten()
                    else {
                        return Ok(None);
                    };
                    let width = u32::from_be_bytes([data[0], data[1], data[2], data[3]]);
                    let height = u32::from_be_bytes([data[4], data[5], data[6], data[7]]);
                    let bits = data[8];
                    let color_type = data[9];
                    let compression = data[10];
                    let filter = data[11];
                    let interlace = data[12];
                    if (width, height) != (target.width, target.height)
                        || compression != 0
                        || filter != 0
                        || interlace != 0
                    {
                        return Ok(None);
                    }
                    let color = match (color_type, bits) {
                        (0, 1 | 2 | 4 | 8 | 16) => PngColor::Gray,
                        (2, 8 | 16) => PngColor::Rgb,
                        (3, 1 | 2 | 4 | 8) => PngColor::Indexed,
                        _ => return Ok(None),
                    };
                    ihdr = Some((width, height, color, bits));
                }
                b"PLTE" => {
                    let (_, _, color, bits) = ihdr.unwrap();
                    if seen_idat || palette.is_some() || color == PngColor::Gray {
                        return Ok(None);
                    }
                    if length < 3 || length > 768 || !length.is_multiple_of(3) {
                        return Ok(None);
                    }
                    let Some(data) =
                        read_chunk_verified(&mut reader, ctype, length as usize).ok().flatten()
                    else {
                        return Ok(None);
                    };
                    if color == PngColor::Indexed {
                        let max_entries = 1usize << bits;
                        if data.len() / 3 > max_entries {
                            return Ok(None);
                        }
                        palette = Some(data);
                    }
                }
                b"tRNS" => {
                    let (_, _, color, _) = ihdr.unwrap();
                    if seen_idat || seen_trns || color != PngColor::Indexed {
                        return Ok(None);
                    }
                    let Some(pal) = palette.as_ref() else {
                        return Ok(None);
                    };
                    if length > (pal.len() / 3) as u64 {
                        return Ok(None);
                    }
                    let Some(data) =
                        read_chunk_verified(&mut reader, ctype, length as usize).ok().flatten()
                    else {
                        return Ok(None);
                    };
                    if data.iter().any(|&alpha| alpha != 0xff) {
                        return Ok(None);
                    }
                    seen_trns = true;
                }
                b"iCCP" => {
                    if seen_idat || palette.is_some() || icc.is_some() || length > MAX_ICCP_CHUNK_BYTES
                    {
                        return Ok(None);
                    }
                    let Some(data) =
                        read_chunk_verified(&mut reader, ctype, length as usize).ok().flatten()
                    else {
                        return Ok(None);
                    };
                    let Some(decoded) = decode_iccp(&data) else {
                        return Ok(None);
                    };
                    icc = Some(decoded);
                }
                b"eXIf" => {
                    if length > MAX_EXIF_BYTES {
                        return Ok(None);
                    }
                    let Some(data) =
                        read_chunk_verified(&mut reader, ctype, length as usize).ok().flatten()
                    else {
                        return Ok(None);
                    };
                    if matches!(
                        Orientation::from_exif_chunk(&data),
                        Some(orientation) if orientation != Orientation::NoTransforms
                    ) {
                        return Ok(None);
                    }
                }
                b"IDAT" => {
                    let (_, _, color, _) = ihdr.unwrap();
                    if seen_idat_end || (color == PngColor::Indexed && palette.is_none()) {
                        return Ok(None);
                    }
                    if !stream_chunk_crc(&mut reader, ctype, length, &mut scratch)
                        .unwrap_or(false)
                    {
                        return Ok(None);
                    }
                    seen_idat = true;
                    if length > 0 {
                        idat_ranges.push((data_offset, length));
                        total_idat_len = total_idat_len.saturating_add(length);
                    }
                }
                b"IEND" => {
                    if length != 0 {
                        return Ok(None);
                    }
                    if read_chunk_verified(&mut reader, ctype, 0).ok().flatten().is_none() {
                        return Ok(None);
                    }
                    break;
                }
                b"acTL" => {
                    // Animated PNG: let the decoder extract frame 0 with full APNG semantics.
                    return Ok(None);
                }
                _ => {
                    if ctype[0].is_ascii_uppercase() {
                        // Unknown critical chunk.
                        return Ok(None);
                    }
                    if seen_idat {
                        seen_idat_end = true;
                    }
                    if !stream_chunk_crc(&mut reader, ctype, length, &mut scratch)
                        .unwrap_or(false)
                    {
                        return Ok(None);
                    }
                }
            }
            offset = next_offset;
        }
    }

    if idat_ranges.is_empty() {
        return Ok(None);
    }
    let (width, height, color, bits) = ihdr.unwrap();
    if color == PngColor::Indexed && palette.is_none() {
        return Ok(None);
    }

    let channels = u64::from(color.stream_colors());
    let row_bytes = (u64::from(width) * channels * u64::from(bits)).div_ceil(8);
    let Some(stride) = row_bytes.checked_add(1) else {
        return Ok(None);
    };
    let Some(expected_len) = u64::from(height).checked_mul(stride) else {
        return Ok(None);
    };
    if expected_len >= MIN_UNCOMPRESSED_FALLBACK_BYTES && total_idat_len >= expected_len {
        // Uncompressed or poorly stored large PNG: re-encoding with Predictor 15
        // + deflate will shrink it smaller than the source file.
        return Ok(None);
    }

    let stride_usize = usize::try_from(stride).ok();
    let row_usize = usize::try_from(row_bytes).ok();
    let (Some(stride_usize), Some(row_usize)) = (stride_usize, row_usize) else {
        return Ok(None);
    };
    if Limits::default()
        .reserve_usize(stride_usize.saturating_mul(3))
        .is_err()
    {
        return Ok(None);
    }

    let check_palette_entries = match (color, palette.as_ref()) {
        (PngColor::Indexed, Some(pal)) => {
            let entries = pal.len() / 3;
            (entries < (1usize << bits)).then_some(entries)
        }
        _ => None,
    };

    // Validate the zlib stream, Adler-32 checksum, exact inflated byte count,
    // PNG filter tags, and (when sparse) palette index bounds in O(row_bytes) RAM.
    let zlib_len = {
        let idat = IdatReader::new(&mut *file, &idat_ranges, total_idat_len);
        let mut decoder = ZlibDecoder::new(idat);
        let mut scanline = vec![0u8; stride_usize];
        let mut prev = if check_palette_entries.is_some() {
            vec![0u8; row_usize]
        } else {
            Vec::new()
        };
        let mut curr = if check_palette_entries.is_some() {
            vec![0u8; row_usize]
        } else {
            Vec::new()
        };
        for _ in 0..height {
            if decoder.read_exact(&mut scanline).is_err() {
                return Ok(None);
            }
            let filter = scanline[0];
            if filter > 4 {
                return Ok(None);
            }
            if let Some(entries) = check_palette_entries {
                if !unfilter_indexed_row(filter, &scanline[1..], &prev, &mut curr)
                    || !check_palette_indices(&curr, width, bits, entries)
                {
                    return Ok(None);
                }
                std::mem::swap(&mut prev, &mut curr);
            }
        }
        let mut extra = [0u8; 1];
        if !matches!(decoder.read(&mut extra), Ok(0)) {
            return Ok(None);
        }
        decoder.total_in()
    };

    if zlib_len == 0 || zlib_len > total_idat_len {
        return Ok(None);
    }

    Ok(Some(PngPassthrough {
        width,
        height,
        color,
        bits,
        palette,
        icc,
        idat_ranges,
        zlib_len,
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use flate2::{write::ZlibEncoder, Compression};
    use std::io::Write;
    use std::path::PathBuf;

    fn temp_file(name: &str, bytes: &[u8]) -> PathBuf {
        let path = std::env::temp_dir().join(format!(
            "eh2pdf-png-test-{}-{name}.png",
            std::process::id()
        ));
        std::fs::write(&path, bytes).unwrap();
        path
    }

    fn png_chunk(ctype: &[u8; 4], data: &[u8]) -> Vec<u8> {
        let mut out = Vec::with_capacity(12 + data.len());
        out.extend_from_slice(&(data.len() as u32).to_be_bytes());
        out.extend_from_slice(ctype);
        out.extend_from_slice(data);
        let mut crc = Crc32::new();
        crc.update(ctype);
        crc.update(data);
        out.extend_from_slice(&crc.finalize().to_be_bytes());
        out
    }

    fn build_png(
        width: u32,
        height: u32,
        bits: u8,
        color_type: u8,
        interlace: u8,
        extra_before_idat: &[(&[u8; 4], &[u8])],
        raw_scanlines: &[u8],
        idat_split: usize,
        trailing_idat_bytes: &[u8],
    ) -> Vec<u8> {
        let mut png = PNG_SIGNATURE.to_vec();
        let mut ihdr = Vec::with_capacity(13);
        ihdr.extend_from_slice(&width.to_be_bytes());
        ihdr.extend_from_slice(&height.to_be_bytes());
        ihdr.extend_from_slice(&[bits, color_type, 0, 0, interlace]);
        png.extend_from_slice(&png_chunk(b"IHDR", &ihdr));
        for (ctype, data) in extra_before_idat {
            png.extend_from_slice(&png_chunk(ctype, data));
        }
        let mut encoder = ZlibEncoder::new(Vec::new(), Compression::default());
        encoder.write_all(raw_scanlines).unwrap();
        let mut compressed = encoder.finish().unwrap();
        compressed.extend_from_slice(trailing_idat_bytes);
        let step = idat_split.max(1);
        for chunk in compressed.chunks(step) {
            png.extend_from_slice(&png_chunk(b"IDAT", chunk));
        }
        png.extend_from_slice(&png_chunk(b"IEND", &[]));
        png
    }

    fn target(width: u32, height: u32) -> Target {
        Target {
            width,
            height,
            quality: 80,
        }
    }

    #[test]
    fn multi_idat_rgb_and_trailing_zlib_padding_trim_to_exact_stream() {
        let raw = [
            0, 10, 20, 30, 40, 50, 60, // row 0 (None)
            2, 5, 5, 5, 1, 2, 3, // row 1 (Up)
        ];
        let bytes = build_png(2, 2, 8, 2, 0, &[], &raw, 5, &[0xde, 0xad, 0xbe]);
        let path = temp_file("multi-idat", &bytes);
        let mut file = File::open(&path).unwrap();
        let info = inspect_passthrough(&mut file, &target(2, 2))
            .unwrap()
            .expect("valid PNG should passthrough");
        assert_eq!(info.color, PngColor::Rgb);
        assert_eq!(info.bits, 8);
        assert!(info.idat_ranges.len() >= 2);
        let total_idat: u64 = info.idat_ranges.iter().map(|(_, l)| *l).sum();
        assert_eq!(info.zlib_len + 3, total_idat);

        let mut extracted = Vec::new();
        IdatReader::new(&mut file, &info.idat_ranges, info.zlib_len)
            .read_to_end(&mut extracted)
            .unwrap();
        let mut inflated = Vec::new();
        ZlibDecoder::new(extracted.as_slice())
            .read_to_end(&mut inflated)
            .unwrap();
        assert_eq!(inflated, raw);
        let _ = std::fs::remove_file(path);
    }

    #[test]
    fn sparse_palette_rejects_out_of_range_indices_and_accepts_opaque_trns() {
        let palette = [10, 20, 30, 40, 50, 60, 70, 80, 90]; // 3 entries (0..=2)
        let valid_raw = [0, 0, 1, 1, 2, 0]; // row 0: [0,1], row 1 (Sub): [2, 2]
        let opaque_trns = [0xff, 0xff, 0xff];
        let ok_png = build_png(
            2,
            2,
            8,
            3,
            0,
            &[(b"PLTE", &palette), (b"tRNS", &opaque_trns)],
            &valid_raw,
            64,
            &[],
        );
        let path = temp_file("palette-ok", &ok_png);
        let mut file = File::open(&path).unwrap();
        let info = inspect_passthrough(&mut file, &target(2, 2))
            .unwrap()
            .expect("opaque indexed PNG should passthrough");
        assert_eq!(info.color, PngColor::Indexed);
        assert_eq!(info.palette.as_deref(), Some(&palette[..]));
        let _ = std::fs::remove_file(path);

        // Translucent tRNS must fall back so an SMask is generated.
        let translucent = build_png(
            2,
            2,
            8,
            3,
            0,
            &[(b"PLTE", &palette), (b"tRNS", &[0xff, 0x80, 0xff])],
            &valid_raw,
            64,
            &[],
        );
        let path = temp_file("palette-trns", &translucent);
        let mut file = File::open(&path).unwrap();
        assert!(inspect_passthrough(&mut file, &target(2, 2))
            .unwrap()
            .is_none());
        let _ = std::fs::remove_file(path);

        // Index 3 is outside 3-entry PLTE.
        let invalid_raw = [0, 0, 3, 0, 0, 0];
        let bad_png = build_png(2, 2, 8, 3, 0, &[(b"PLTE", &palette)], &invalid_raw, 64, &[]);
        let path = temp_file("palette-bad", &bad_png);
        let mut file = File::open(&path).unwrap();
        assert!(inspect_passthrough(&mut file, &target(2, 2))
            .unwrap()
            .is_none());
        let _ = std::fs::remove_file(path);
    }

    #[test]
    fn rejects_interlaced_rotated_apng_and_bad_filter() {
        let raw = [0, 1, 2, 3, 0, 4, 5, 6];
        let interlaced = build_png(1, 2, 8, 2, 1, &[], &raw, 64, &[]);
        let path = temp_file("interlaced", &interlaced);
        let mut file = File::open(&path).unwrap();
        assert!(inspect_passthrough(&mut file, &target(1, 2))
            .unwrap()
            .is_none());
        let _ = std::fs::remove_file(path);

        const ROTATE_90: &[u8] =
            b"II\x2a\0\x08\0\0\0\x01\0\x12\x01\x03\0\x01\0\0\0\x06\0\0\0\0\0\0\0";
        let rotated = build_png(1, 2, 8, 2, 0, &[(b"eXIf", ROTATE_90)], &raw, 64, &[]);
        let path = temp_file("rotated", &rotated);
        let mut file = File::open(&path).unwrap();
        assert!(inspect_passthrough(&mut file, &target(1, 2))
            .unwrap()
            .is_none());
        let _ = std::fs::remove_file(path);

        let apng = build_png(1, 2, 8, 2, 0, &[(b"acTL", &[0; 8])], &raw, 64, &[]);
        let path = temp_file("apng", &apng);
        let mut file = File::open(&path).unwrap();
        assert!(inspect_passthrough(&mut file, &target(1, 2))
            .unwrap()
            .is_none());
        let _ = std::fs::remove_file(path);

        let bad_filter = build_png(1, 2, 8, 2, 0, &[], &[5, 1, 2, 3, 0, 4, 5, 6], 64, &[]);
        let path = temp_file("bad-filter", &bad_filter);
        let mut file = File::open(&path).unwrap();
        assert!(inspect_passthrough(&mut file, &target(1, 2))
            .unwrap()
            .is_none());
        let _ = std::fs::remove_file(path);
    }
}
