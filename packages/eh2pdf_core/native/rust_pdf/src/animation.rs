use image::ImageFormat;
use safer_ffi::prelude::*;
use std::fs::File;
use std::io::{BufRead, BufReader, Read, Seek, SeekFrom};

use crate::Result;

#[derive_ReprC]
#[repr(u8)]
#[derive(Clone, Copy)]
pub enum ArchiveAnimation {
    Static,
    Gif,
    Png,
    Webp,
    Avif,
    Heic,
    Tiff,
}

// Seek past media payloads. An image sequence uses a movie box, including
// when a still-image brand is listed first in the file type box.
fn has_movie(mut reader: impl Read + Seek, bytes: u64) -> Result<bool> {
    let mut offset = 0;
    while offset < bytes {
        reader.seek(SeekFrom::Start(offset))?;
        let mut header = [0; 8];
        reader.read_exact(&mut header)?;
        let short_size = u32::from_be_bytes(header[..4].try_into()?);
        let (size, min_size) = match short_size {
            0 => (bytes - offset, 8),
            1 => {
                let mut extended = [0; 8];
                reader.read_exact(&mut extended)?;
                (u64::from_be_bytes(extended), 16)
            }
            length => (u64::from(length), 8),
        };
        if size < min_size || size > bytes - offset {
            return Err("invalid image sequence box length".into());
        }
        if &header[4..] == b"moov" {
            return Ok(true);
        }
        offset += size;
    }
    Ok(false)
}

// acTL precedes the first IDAT. Jump over the payload of each intervening
// chunk without inflating large text or color profiles to count frames.
fn has_png_animation(mut input: impl Read + Seek) -> Result<bool> {
    input.seek(SeekFrom::Start(8))?;
    loop {
        let mut header = [0; 8];
        input.read_exact(&mut header)?;
        match &header[4..] {
            b"acTL" => return Ok(true),
            b"IDAT" | b"IEND" => return Ok(false),
            _ => {
                let length = u32::from_be_bytes(header[..4].try_into()?);
                input.seek_relative(i64::from(length) + 4)?;
            }
        }
    }
}

pub(crate) fn archive_animation(path: &str) -> Result<ArchiveAnimation> {
    let mut input = BufReader::new(File::open(path)?);
    let prefix = input.fill_buf()?;
    let (kind, animated) = if prefix.get(4..8) == Some(b"ftyp") {
        let kind = match prefix.get(8..12) {
            Some(b"avis") => return Ok(ArchiveAnimation::Avif),
            Some(b"avif") => ArchiveAnimation::Avif,
            Some(b"heic" | b"heix") => ArchiveAnimation::Heic,
            _ => return Ok(ArchiveAnimation::Static),
        };
        let bytes = input.get_ref().metadata()?.len();
        (kind, has_movie(input, bytes).unwrap_or(true))
    } else {
        match image::guess_format(prefix).ok() {
            Some(ImageFormat::Gif) => {
                // Skip LZW payloads between the two frame descriptors.
                let mut options = gif::DecodeOptions::new();
                options.skip_frame_decoding(true);
                let animated = options
                    .read_info(input)
                    .and_then(|mut gif| {
                        if gif.next_frame_info()?.is_none() {
                            return Ok(false);
                        }
                        Ok(gif.next_frame_info()?.is_some())
                    })
                    .unwrap_or(true);
                (ArchiveAnimation::Gif, animated)
            }
            Some(ImageFormat::Png) => (
                ArchiveAnimation::Png,
                has_png_animation(input).unwrap_or(true),
            ),
            Some(ImageFormat::WebP) => (
                ArchiveAnimation::Webp,
                match prefix.get(12..16) {
                    Some(b"VP8 " | b"VP8L") => false,
                    Some(b"VP8X") => prefix.get(20).is_none_or(|flags| flags & 0x02 != 0),
                    _ => true,
                },
            ),
            Some(ImageFormat::Tiff) => (
                ArchiveAnimation::Tiff,
                tiff::decoder::Decoder::new(input)
                    .map(|tiff| tiff.more_images())
                    .unwrap_or(true),
            ),
            _ => return Ok(ArchiveAnimation::Static),
        }
    };
    // If a header variant has no multi-frame probe, preserving it in the
    // CBZ lets independent readers retain any frames the PDF does not use.
    Ok(if animated {
        kind
    } else {
        ArchiveAnimation::Static
    })
}
