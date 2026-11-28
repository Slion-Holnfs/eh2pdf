use std::fs::{File, OpenOptions};
use std::io::{self, BufReader, BufWriter, Read, Seek, SeekFrom, Write};

use flate2::{write::ZlibEncoder, Compression};

use crate::{
    cipher,
    ffi::{Offsets, PageSpec},
    jpeg::{self, Jpeg},
    Result,
};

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
    write_page(file, start, page, key, &image, input, size)
}

pub(crate) fn write_fragment(
    fragment: &str,
    page: &PageSpec,
    key: &[u8],
    jpeg: &[u8],
    image: &Jpeg,
) -> Result<Offsets> {
    let file = File::create_new(fragment)?;
    write_page(file, 0, page, key, image, jpeg, jpeg.len() as u64)
}

fn stored_length(plain: u64, key: &[u8]) -> u64 {
    if key.is_empty() {
        plain
    } else {
        16 + plain - plain % 16 + 16
    }
}

// AESV3 gives each stream a fresh random IV and PKCS#7 padding. The fixed
// buffer keeps passthrough memory bounded even when an input is a large JPEG.
fn write_stream(
    mut source: impl Read,
    length: u64,
    dest: &mut impl Write,
    key: &[u8],
) -> Result<()> {
    if key.is_empty() {
        if io::copy(&mut source.take(length), dest)? != length {
            return Err("image changed while writing PDF".into());
        }
        return Ok(());
    }
    let mut iv = [0; 16];
    getrandom::getrandom(&mut iv)?;
    dest.write_all(&iv)?;
    let mut buffer = vec![0; 64 * 1024];
    let mut left = length;
    while left >= buffer.len() as u64 {
        source.read_exact(&mut buffer)?;
        cipher::encrypt_pdf_cbc(key, &iv, &mut buffer)?;
        dest.write_all(&buffer)?;
        iv.copy_from_slice(&buffer[buffer.len() - 16..]);
        left -= buffer.len() as u64;
    }
    let tail = left as usize;
    source.read_exact(&mut buffer[..tail])?;
    let pad = 16 - tail % 16;
    buffer[tail..tail + pad].fill(pad as u8);
    cipher::encrypt_pdf_cbc(key, &iv, &mut buffer[..tail + pad])?;
    dest.write_all(&buffer[..tail + pad])?;
    Ok(())
}

fn write_page(
    file: File,
    start: u64,
    page: &PageSpec,
    key: &[u8],
    image: &Jpeg,
    jpeg: impl Read,
    size: u64,
) -> Result<Offsets> {
    if !key.is_empty() && key.len() != 32 {
        return Err("invalid AESV3 file key".into());
    }
    let space = match image.components {
        1 => "DeviceGray",
        3 => "DeviceRGB",
        4 => "DeviceCMYK",
        _ => return Err("unsupported JPEG component count".into()),
    };
    let mut out = BufWriter::with_capacity(32 * 1024, file);
    let decode = if image.inverted_cmyk {
        "/Decode[1 0 1 0 1 0 1 0]"
    } else {
        ""
    };
    let info = format!(
        "{} 0 obj\n<</Type/XObject/Subtype/Image/Width {}/Height {}/BitsPerComponent {}/ColorSpace/{}{} /Filter/DCTDecode/Length {}>>\nstream\n",
        page.image, image.width, image.height, image.bits, space, decode, stored_length(size, key)
    );
    out.write_all(info.as_bytes())?;
    write_stream(jpeg, size, &mut out, key)?;
    const END: &[u8] = b"\nendstream\nendobj\n";
    out.write_all(END)?;
    let contents = start + info.len() as u64 + stored_length(size, key) + END.len() as u64;

    let w = page.width;
    let h = page.height;
    let matrix = match image.orientation {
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
    let mut commands = format!(
        "q {a:.5} {b:.5} {c:.5} {d:.5} {e:.5} {f:.5} cm /I{} Do Q",
        page.image
    )
    .into_bytes();
    let mut filter = "";
    if page.compress {
        let mut encoder = ZlibEncoder::new(Vec::new(), Compression::fast());
        encoder.write_all(&commands)?;
        commands = encoder.finish()?;
        filter = "/Filter/FlateDecode";
    }
    let count = commands.len() as u64;
    let info = format!(
        "{} 0 obj\n<<{filter}/Length {}>>\nstream\n",
        page.contents,
        stored_length(count, key)
    );
    out.write_all(info.as_bytes())?;
    write_stream(commands.as_slice(), count, &mut out, key)?;
    out.write_all(END)?;
    let page_offset = contents + info.len() as u64 + stored_length(count, key) + END.len() as u64;
    writeln!(out, "{} 0 obj\n<</Type/Page/Parent {} 0 R/MediaBox[0 0 {w:.5} {h:.5}]/Resources<</XObject<</I{} {} 0 R>>>>/Contents {} 0 R>>\nendobj",
        page.page, page.parent, page.image, page.image, page.contents)?;
    out.flush()?;
    Ok(Offsets {
        image: start,
        contents,
        page: page_offset,
    })
}
