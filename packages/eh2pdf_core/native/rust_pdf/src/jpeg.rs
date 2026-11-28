use std::io::{Read, Seek};

use image::metadata::Orientation;

use crate::Result;

pub(crate) struct Jpeg {
    pub width: u32,
    pub height: u32,
    pub components: u8,
    pub bits: u8,
    pub orientation: u8,
    pub inverted_cmyk: bool,
    dct: bool,
}

impl Jpeg {
    pub fn rgb(width: u32, height: u32) -> Self {
        Self {
            width,
            height,
            components: 3,
            bits: 8,
            orientation: 1,
            inverted_cmyk: false,
            dct: true,
        }
    }

    pub fn can_embed(&self) -> bool {
        self.dct && self.bits == 8 && matches!(self.components, 1 | 3 | 4)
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
            0xe1 | 0xee => {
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
                } else if data.starts_with(b"Adobe") {
                    adobe = data.get(11).copied();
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
        inverted_cmyk: components == 4 && adobe != Some(0),
    })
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
            (ColorType::Cmyk, 4, false),
            (ColorType::CmykAsYcck, 4, true),
        ] {
            let mut bytes = Vec::new();
            Encoder::new(&mut bytes, 90)
                .encode(&vec![64; 8 * 6 * count], 8, 6, color)
                .unwrap();
            let jpeg = read_header(&mut Cursor::new(bytes)).unwrap();
            assert_eq!((jpeg.width, jpeg.height), (8, 6));
            assert_eq!(usize::from(jpeg.components), count);
            assert_eq!(jpeg.inverted_cmyk, inverted);
        }
    }
}
