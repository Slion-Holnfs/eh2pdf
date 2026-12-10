use std::cell::RefCell;
use std::fs::{File, OpenOptions};
use std::io::{self, BufRead, BufReader, BufWriter, Read, Seek, SeekFrom, Write};
use std::ops::Range;

use flate2::{bufread, write::ZlibEncoder, Compression};

mod png_predictor;
use png_predictor::PngPredictor;

use crate::{
    cipher,
    ffi::{Offsets, PageSpec},
    jpeg::{self, Jpeg},
    png::{IdatReader, PngColor, PngPassthrough},
    Result,
};

const END_STREAM: &[u8] = b"\nendstream\nendobj\n";

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) enum Prediction {
    None,
    Png,
}

pub(crate) struct LosslessImage<'a> {
    pub width: u32,
    pub height: u32,
    pub components: u8,
    pub bits: u8,
    pub has_alpha: bool,
    pub prediction: Prediction,
    // Packed native-endian color samples (or 8-bit horizontal differences),
    // followed by straight alpha if present.
    pub samples: &'a [u8],
    pub icc: Option<&'a [u8]>,
}

fn open_at_end(path: &str) -> Result<(File, u64)> {
    let mut file = OpenOptions::new().write(true).open(path)?;
    let offset = file.seek(SeekFrom::End(0))?;
    Ok((file, offset))
}

pub(crate) fn append_fragment(input: &str, output: &str) -> Result<u64> {
    let (mut output, offset) = open_at_end(output)?;
    let mut fragment = File::open(input)?;
    // File-to-file copy allows the OS to transfer the ordered fragment
    // without routing its JPEG through either language's managed heap.
    io::copy(&mut fragment, &mut output)?;
    Ok(offset)
}

pub(crate) fn append_jpeg(
    input: &str,
    output: &str,
    page: &PageSpec,
    key: &[u8],
) -> Result<Offsets> {
    let mut input = BufReader::new(File::open(input)?);
    let size = input.get_ref().metadata()?.len();
    let image = jpeg::read_header(&mut input)?;
    if !image.can_embed() {
        return Err("JPEG must be transcoded before embedding".into());
    }
    input.rewind()?;
    let (file, start) = open_at_end(output)?;
    write_jpeg_page(file, start, page, key, &image, input, size)
}

fn stored_length(plain: u64, key: &[u8]) -> u64 {
    if key.is_empty() {
        plain
    } else {
        16 + plain - plain % 16 + 16
    }
}

// Known-size streams (including passthrough JPEGs) stop at their declared
// length. A Flate stream produces its final length only after the last sample.
fn write_stream(
    source: impl Read,
    length: Option<u64>,
    dest: &mut impl Write,
    key: &[u8],
) -> Result<u64> {
    let limit = length.unwrap_or(u64::MAX);
    let mut source = source.take(limit);
    let count = if key.is_empty() {
        io::copy(&mut source, dest)?
    } else {
        write_encrypted_stream(&mut source, limit, dest, key)?
    };
    if length.is_some_and(|expected| count != expected) {
        return Err("image changed while writing PDF".into());
    }
    Ok(stored_length(count, key))
}

fn write_encrypted_stream(
    source: &mut impl Read,
    limit: u64,
    dest: &mut impl Write,
    key: &[u8],
) -> Result<u64> {
    let mut iv = [0; 16];
    getrandom::getrandom(&mut iv)?;
    dest.write_all(&iv)?;
    // Reuse one block-aligned chunk. The final chunk always receives PKCS#7
    // padding, even when the stream ended on an exact chunk boundary.
    let chunk = (limit.min(64 * 1024) as usize / 16 * 16 + 16).min(64 * 1024);
    let mut buffer = Vec::with_capacity(chunk + 16);
    let mut count = 0;
    loop {
        buffer.clear();
        let n = source.take(chunk as u64).read_to_end(&mut buffer)?;
        count += n as u64;
        if n < chunk {
            let pad = 16 - n % 16;
            buffer.resize(n + pad, pad as u8);
        }
        cipher::encrypt_pdf_cbc(key, &iv, &mut buffer)?;
        dest.write_all(&buffer)?;
        if n < chunk {
            return Ok(count);
        }
        iv.copy_from_slice(&buffer[chunk - 16..]);
    }
}

fn compress_drawing(commands: Vec<u8>) -> io::Result<Vec<u8>> {
    // Page resource names are local. Consecutive normalized pages can reuse
    // the same compressed drawing bytes while keeping separate image objects.
    thread_local! {
        static LAST: RefCell<(Vec<u8>, Vec<u8>)> = const { RefCell::new((Vec::new(), Vec::new())) };
    }
    LAST.with_borrow_mut(|(previous, encoded)| {
        if *previous != commands {
            let mut encoder = ZlibEncoder::new(Vec::new(), Compression::fast());
            encoder.write_all(&commands)?;
            *encoded = encoder.finish()?;
            *previous = commands;
        }
        Ok(encoded.clone())
    })
}

fn validate_page(page: &PageSpec, key: &[u8]) -> Result<()> {
    if !page.width.is_finite()
        || !page.height.is_finite()
        || page.width <= 0.0
        || page.height <= 0.0
    {
        return Err("invalid PDF page dimensions".into());
    }
    if !key.is_empty() && key.len() != 32 {
        return Err("invalid AESV3 file key".into());
    }
    Ok(())
}

fn color_space(components: u8) -> Result<(&'static str, &'static [u8; 4])> {
    match components {
        1 => Ok(("DeviceGray", b"GRAY")),
        3 => Ok(("DeviceRGB", b"RGB ")),
        4 => Ok(("DeviceCMYK", b"CMYK")),
        _ => Err("unsupported PDF image component count".into()),
    }
}

fn write_jpeg_page(
    file: File,
    start: u64,
    page: &PageSpec,
    key: &[u8],
    image: &Jpeg,
    jpeg: impl Read,
    size: u64,
) -> Result<Offsets> {
    validate_page(page, key)?;
    let (space, _) = color_space(image.components)?;
    let mut out = BufWriter::with_capacity(32 * 1024, file);
    let decode = if image.inverted_cmyk() {
        "/Decode[1 0 1 0 1 0 1 0]"
    } else {
        ""
    };
    let info = format!(
        "{} 0 obj\n<</Type/XObject/Subtype/Image/Width {}/Height {}/BitsPerComponent {}/ColorSpace/{}{} /Filter/DCTDecode/Length {}>>\nstream\n",
        page.image, image.width, image.height, image.bits, space, decode, stored_length(size, key)
    );
    out.write_all(info.as_bytes())?;
    let length = write_stream(jpeg, Some(size), &mut out, key)?;
    out.write_all(END_STREAM)?;
    let contents = start + info.len() as u64 + length + END_STREAM.len() as u64;
    finish_page(
        out,
        page,
        key,
        image.orientation,
        Offsets {
            image: start,
            contents,
            ..Offsets::default()
        },
    )
}

// Split straight color/alpha and convert native u16 samples to PDF byte order
// in small whole-pixel groups. Even a borrowed AVIF frame needs no full copy.
struct PixelPlane<'a> {
    groups: std::slice::Chunks<'a, u8>,
    stride: usize,
    channels: Range<usize>,
    swap_u16: bool,
    buffer: Vec<u8>,
    consumed: usize,
}

impl<'a> PixelPlane<'a> {
    fn new(samples: &'a [u8], stride: usize, channels: Range<usize>, swap_u16: bool) -> Self {
        let pixels_per_group = 32 * 1024 / stride;
        Self {
            groups: samples.chunks(pixels_per_group * stride),
            stride,
            buffer: Vec::with_capacity(pixels_per_group * channels.len()),
            consumed: 0,
            channels,
            swap_u16,
        }
    }

    fn copy_channels<const PIXEL: usize, const PLANE: usize>(&mut self, group: &[u8]) {
        let (pixels, _) = group.as_chunks::<PIXEL>();
        self.buffer.resize(pixels.len() * PLANE, 0);
        for (pixel, out) in pixels.iter().zip(self.buffer.as_chunks_mut::<PLANE>().0) {
            out.copy_from_slice(&pixel[self.channels.clone()]);
        }
    }
}

impl BufRead for PixelPlane<'_> {
    fn fill_buf(&mut self) -> io::Result<&[u8]> {
        if self.consumed == self.buffer.len() {
            let Some(group) = self.groups.next() else {
                return Ok(&[]);
            };
            self.consumed = 0;
            if self.channels.len() == self.stride {
                self.buffer.clear();
                self.buffer.extend_from_slice(group);
            } else {
                // Fixed-width source and destination groups let the compiler
                // deinterleave whole vectors without a bounds check per pixel.
                match (self.stride, self.channels.len()) {
                    (2, 1) => self.copy_channels::<2, 1>(group),
                    (4, 1) => self.copy_channels::<4, 1>(group),
                    (4, 2) => self.copy_channels::<4, 2>(group),
                    (4, 3) => self.copy_channels::<4, 3>(group),
                    (8, 2) => self.copy_channels::<8, 2>(group),
                    (8, 6) => self.copy_channels::<8, 6>(group),
                    _ => {
                        self.buffer.clear();
                        for pixel in group.chunks_exact(self.stride) {
                            self.buffer.extend_from_slice(&pixel[self.channels.clone()]);
                        }
                    }
                }
            }
            if self.swap_u16 {
                for sample in self.buffer.as_chunks_mut::<2>().0 {
                    sample.swap(0, 1);
                }
            }
        }
        Ok(&self.buffer[self.consumed..])
    }

    fn consume(&mut self, count: usize) {
        self.consumed += count;
    }
}

impl Read for PixelPlane<'_> {
    fn read(&mut self, dest: &mut [u8]) -> io::Result<usize> {
        let count = self.fill_buf()?.read(dest)?;
        self.consume(count);
        Ok(count)
    }
}

fn encode_pdf_hex_string(bytes: &[u8], key: &[u8]) -> Result<String> {
    let encoded: std::borrow::Cow<'_, [u8]> = if key.is_empty() {
        std::borrow::Cow::Borrowed(bytes)
    } else {
        let mut encrypted = Vec::with_capacity(stored_length(bytes.len() as u64, key) as usize);
        let mut slice = bytes;
        write_encrypted_stream(&mut slice, bytes.len() as u64, &mut encrypted, key)?;
        std::borrow::Cow::Owned(encrypted)
    };
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(encoded.len() * 2);
    for &byte in encoded.as_ref() {
        out.push(HEX[usize::from(byte >> 4)] as char);
        out.push(HEX[usize::from(byte & 0x0f)] as char);
    }
    Ok(out)
}

fn standard_flate(source: impl BufRead) -> impl Read {
    bufread::ZlibEncoder::new(source, Compression::default())
}

pub(crate) fn write_png_passthrough_fragment(
    fragment: &str,
    page: &PageSpec,
    key: &[u8],
    png: &PngPassthrough,
    file: &mut File,
) -> Result<Offsets> {
    validate_page(page, key)?;
    let (base_device, signature) = png.color.base_device();
    let profile = png
        .icc
        .as_deref()
        .filter(|icc| icc.get(16..20) == Some(signature));
    if profile.is_some() && page.profile == 0 {
        return Err("missing PDF image resource object number".into());
    }
    let base_space = if profile.is_some() {
        format!("[/ICCBased {} 0 R]", page.profile)
    } else {
        format!("/{base_device}")
    };
    let space = if png.color == PngColor::Indexed {
        let palette = png.palette.as_deref().ok_or("missing PNG palette")?;
        let hival = palette.len() / 3 - 1;
        let hex = encode_pdf_hex_string(palette, key)?;
        format!("[/Indexed {base_space} {hival} <{hex}>]")
    } else {
        base_space
    };
    let colors = png.color.stream_colors();
    let info = format!(
        "{} 0 obj\n<</Type/XObject/Subtype/Image/Width {}/Height {}/BitsPerComponent {}/ColorSpace{space}/DecodeParms<</Predictor 15/Colors {colors}/BitsPerComponent {}/Columns {}>>/Filter/FlateDecode/Length {}>>\nstream\n",
        page.image,
        png.width,
        png.height,
        png.bits,
        png.bits,
        png.width,
        stored_length(png.zlib_len, key),
    );
    let mut out = BufWriter::with_capacity(32 * 1024, File::create_new(fragment)?);
    let mut offsets = Offsets::default();
    out.write_all(info.as_bytes())?;
    let idat = IdatReader::new(file, &png.idat_ranges, png.zlib_len);
    let length = write_stream(idat, Some(png.zlib_len), &mut out, key)?;
    out.write_all(END_STREAM)?;
    let mut next = info.len() as u64 + length + END_STREAM.len() as u64;
    if let Some(icc) = profile {
        offsets.profile = next;
        let dictionary = format!(
            "/N {}/Alternate/{base_device}",
            png.color.icc_components()
        );
        next = write_flate_stream(
            &mut out,
            next,
            page.profile,
            &dictionary,
            standard_flate(icc),
            key,
        )?;
    }
    offsets.contents = next;
    finish_page(out, page, key, 1, offsets)
}

fn write_flate_stream(
    out: &mut BufWriter<File>,
    offset: u64,
    object: u32,
    dictionary: &str,
    stream: impl Read,
    key: &[u8],
) -> Result<u64> {
    let header = format!("{object} 0 obj\n<<{dictionary}/Filter/FlateDecode/Length ");
    out.write_all(header.as_bytes())?;
    // Reserve enough decimal digits for a u64. Patching the seekable fragment
    // lets Flate and AES write directly to disk without buffering a whole page.
    const STREAM_START: &[u8] = b"                    >>\nstream\n";
    out.write_all(STREAM_START)?;
    let length = write_stream(stream, None, out, key)?;
    out.write_all(END_STREAM)?;
    let slot = offset + header.len() as u64;
    let end = slot + STREAM_START.len() as u64 + length + END_STREAM.len() as u64;
    out.seek(SeekFrom::Start(slot))?;
    write!(out, "{length}")?;
    out.seek(SeekFrom::Start(end))?;
    Ok(end)
}

pub(crate) fn write_lossless_fragment(
    fragment: &str,
    page: &PageSpec,
    key: &[u8],
    image: &LosslessImage<'_>,
) -> Result<Offsets> {
    validate_page(page, key)?;
    let (device, signature) = color_space(image.components)?;
    let pixels = u64::from(image.width) * u64::from(image.height);
    let sample_bytes = usize::from(image.bits / 8);
    let color_bytes = usize::from(image.components) * sample_bytes;
    let stride = color_bytes + usize::from(image.has_alpha) * sample_bytes;
    if pixels == 0
        || !matches!(image.bits, 8 | 16)
        || pixels.checked_mul(stride as u64) != Some(image.samples.len() as u64)
    {
        return Err("invalid lossless PDF sample buffer".into());
    }
    // A missing soft mask means fully opaque. Both bytes of an opaque 16-bit
    // alpha sample are 0xff, independent of the color component values.
    let has_transparency = image.has_alpha
        && image
            .samples
            .chunks_exact(stride)
            .any(|pixel| pixel[color_bytes..].iter().any(|&byte| byte != 0xff));
    // Some decoders convert a source profile's color space (e.g. CMYK TIFF
    // into RGB samples). Only reference a profile that describes these samples.
    let profile = image.icc.filter(|icc| icc.get(16..20) == Some(signature));
    if (has_transparency && page.mask == 0) || (profile.is_some() && page.profile == 0) {
        return Err("missing PDF image resource object number".into());
    }
    let space = if profile.is_some() {
        format!("[/ICCBased {} 0 R]", page.profile)
    } else {
        format!("/{device}")
    };
    let geometry = format!(
        "/Type/XObject/Subtype/Image/Width {}/Height {}/BitsPerComponent {}",
        image.width, image.height, image.bits
    );
    let mut color = format!("{geometry}/ColorSpace{space}");
    if image.prediction == Prediction::Png {
        color.push_str(&format!(
            "/DecodeParms<</Predictor 15/Colors {}/BitsPerComponent {}/Columns {}>>",
            image.components, image.bits, image.width
        ));
    }
    if has_transparency {
        color.push_str(&format!("/SMask {} 0 R", page.mask));
    }
    let mut out = BufWriter::with_capacity(32 * 1024, File::create_new(fragment)?);
    let mut offsets = Offsets::default();
    let swap_u16 = cfg!(target_endian = "little") && image.bits == 16;
    let plane = |channels| PixelPlane::new(image.samples, stride, channels, swap_u16);
    let mut next = match (image.prediction, image.has_alpha || swap_u16) {
        (Prediction::Png, true) => write_flate_stream(
            &mut out,
            0,
            page.image,
            &color,
            standard_flate(PngPredictor::new(
                plane(0..color_bytes),
                image.width,
                image.components,
                image.bits,
            )),
            key,
        )?,
        (Prediction::Png, false) => write_flate_stream(
            &mut out,
            0,
            page.image,
            &color,
            standard_flate(PngPredictor::new(
                image.samples,
                image.width,
                image.components,
                image.bits,
            )),
            key,
        )?,
        (Prediction::None, true) => write_flate_stream(
            &mut out,
            0,
            page.image,
            &color,
            standard_flate(plane(0..color_bytes)),
            key,
        )?,
        (Prediction::None, false) => write_flate_stream(
            &mut out,
            0,
            page.image,
            &color,
            standard_flate(image.samples),
            key,
        )?,
    };
    if has_transparency {
        offsets.mask = next;
        let predict_mask =
            image.prediction == Prediction::Png && pixels.saturating_mul(sample_bytes as u64) >= 4096;
        let mut mask_dict = format!("{geometry}/ColorSpace/DeviceGray");
        if predict_mask {
            mask_dict.push_str(&format!(
                "/DecodeParms<</Predictor 15/Colors 1/BitsPerComponent {}/Columns {}>>",
                image.bits, image.width
            ));
            next = write_flate_stream(
                &mut out,
                next,
                page.mask,
                &mask_dict,
                standard_flate(PngPredictor::new(
                    plane(color_bytes..stride),
                    image.width,
                    1,
                    image.bits,
                )),
                key,
            )?;
        } else {
            next = write_flate_stream(
                &mut out,
                next,
                page.mask,
                &mask_dict,
                standard_flate(plane(color_bytes..stride)),
                key,
            )?;
        }
    }
    if let Some(icc) = profile {
        offsets.profile = next;
        let dictionary = format!("/N {}/Alternate/{device}", image.components);
        next = write_flate_stream(
            &mut out,
            next,
            page.profile,
            &dictionary,
            standard_flate(icc),
            key,
        )?;
    }
    offsets.contents = next;
    finish_page(out, page, key, 1, offsets)
}

fn finish_page(
    mut out: BufWriter<File>,
    page: &PageSpec,
    key: &[u8],
    orientation: u8,
    mut offsets: Offsets,
) -> Result<Offsets> {
    let w = page.width;
    let h = page.height;
    let matrix = match orientation {
        2 => [-w, 0., 0., h, w, 0.],
        3 => [-w, 0., 0., -h, w, h],
        4 => [w, 0., 0., -h, 0., h],
        5 => [0., -h, -w, 0., w, h],
        6 => [0., -h, w, 0., 0., h],
        7 => [0., h, w, 0., 0., 0.],
        8 => [0., h, -w, 0., w, 0.],
        _ => [w, 0., 0., h, 0., 0.],
    };
    let [a, b, c, d, e, f] = matrix;
    let mut commands =
        format!("q {a:.5} {b:.5} {c:.5} {d:.5} {e:.5} {f:.5} cm /I0 Do Q").into_bytes();
    let mut filter = "";
    if page.compress {
        commands = compress_drawing(commands)?;
        filter = "/Filter/FlateDecode";
    }
    let count = commands.len() as u64;
    let info = format!(
        "{} 0 obj\n<<{filter}/Length {}>>\nstream\n",
        page.contents,
        stored_length(count, key)
    );
    out.write_all(info.as_bytes())?;
    let length = write_stream(commands.as_slice(), Some(count), &mut out, key)?;
    out.write_all(END_STREAM)?;
    offsets.page = offsets.contents + info.len() as u64 + length + END_STREAM.len() as u64;
    writeln!(out, "{} 0 obj\n<</Type/Page/Parent {} 0 R/MediaBox[0 0 {w:.5} {h:.5}]/Resources<</XObject<</I0 {} 0 R>>>>/Contents {} 0 R>>\nendobj",
        page.page, page.parent, page.image, page.contents)?;
    out.flush()?;
    Ok(offsets)
}

#[cfg(test)]
mod tests {
    use super::{compress_drawing, stored_length, write_stream, PixelPlane};
    use aes::cipher::{block_padding::Pkcs7, BlockDecryptMut, KeyIvInit};
    use aes::Aes256;
    use cbc::Decryptor;
    use flate2::read::ZlibDecoder;
    use std::io::Read;

    #[test]
    fn encrypted_stream_padding_across_chunk_boundaries() {
        let key = [0x31; 32];
        for length in [
            0, 1, 15, 16, 17, 63, 65519, 65520, 65535, 65536, 65537, 131072,
        ] {
            let input: Vec<_> = (0..length).map(|n| (n % 251) as u8).collect();
            for declared in [Some(length as u64), None] {
                let mut stream = Vec::new();
                let length = write_stream(input.as_slice(), declared, &mut stream, &key).unwrap();
                assert_eq!(length, stream.len() as u64);
                assert_eq!(length, stored_length(input.len() as u64, &key));
                let (iv, encrypted) = stream.split_at_mut(16);
                let actual = Decryptor::<Aes256>::new_from_slices(&key, iv)
                    .unwrap()
                    .decrypt_padded_mut::<Pkcs7>(encrypted)
                    .unwrap();
                assert_eq!(actual, input);
            }
        }
    }

    #[test]
    fn color_and_alpha_planes_preserve_partial_16_bit_pixels() {
        let words = 0..32_812u16;
        let native: Vec<u8> = words.clone().flat_map(u16::to_ne_bytes).collect();
        let big_endian: Vec<u8> = words.flat_map(u16::to_be_bytes).collect();
        for channels in [0..6, 6..8, 0..8] {
            let expected: Vec<u8> = big_endian
                .as_chunks::<8>()
                .0
                .iter()
                .flat_map(|pixel| &pixel[channels.clone()])
                .copied()
                .collect();
            for size in [1, 7, 32771] {
                let mut reader =
                    PixelPlane::new(&native, 8, channels.clone(), cfg!(target_endian = "little"));
                let mut actual = Vec::new();
                let mut buffer = vec![0; size];
                loop {
                    let count = reader.read(&mut buffer).unwrap();
                    if count == 0 {
                        break;
                    }
                    actual.extend_from_slice(&buffer[..count]);
                }
                assert_eq!(actual, expected);
            }
        }
    }

    #[test]
    fn repeated_and_changing_page_drawings_decode_independently() {
        for drawing in [
            "q 50 0 0 75 0 0 cm /I0 Do Q",
            "q 50 0 0 75 0 0 cm /I0 Do Q",
            "q 0 75 -50 0 50 0 cm /I0 Do Q",
        ] {
            let stream = compress_drawing(drawing.as_bytes().to_vec()).unwrap();
            let mut decoded = String::new();
            ZlibDecoder::new(stream.as_slice())
                .read_to_string(&mut decoded)
                .unwrap();
            assert_eq!(decoded, drawing);
        }
    }
}
