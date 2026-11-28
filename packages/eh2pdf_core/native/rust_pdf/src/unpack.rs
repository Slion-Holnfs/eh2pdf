use crate::Result;
use std::borrow::Cow;
use std::cmp::Ordering;
use std::collections::HashMap;
use std::fs::{self, File};
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::path::Path;
use zip::read::{Config, ZipFileEntry};
use zip::unstable::read::ZipIterable;
use zip::{HasZipMetadata, ZipReadOptions};

const CHUNK: usize = 256 * 1024;
const MAGIC_LEN: usize = 12;

#[derive(Clone, Copy)]
struct DirectoryLimits {
    entries: usize,
    bytes: u64,
}

// Empty members consume index memory without using the output-byte budget.
// Allow four times the ZIP32 entry count and bound names, comments and extras.
const DIRECTORY_LIMITS: DirectoryLimits = DirectoryLimits {
    entries: 262_144,
    bytes: 64 << 20,
};

// ZipIterable also reads the ZIP64 extensible data sector while locating the
// directory. Only expose its bounded tail until the locator has validated the
// end records. A long member's local header can then be read anywhere.
struct DirectoryReader<'a, R> {
    input: &'a mut R,
    earliest: u64,
    before_tail: bool,
}

impl<R: Seek> Seek for DirectoryReader<'_, R> {
    fn seek(&mut self, position: SeekFrom) -> io::Result<u64> {
        let at = self.input.seek(position)?;
        self.before_tail = at < self.earliest;
        Ok(at)
    }
}

impl<R: Read> Read for DirectoryReader<'_, R> {
    fn read(&mut self, bytes: &mut [u8]) -> io::Result<usize> {
        if self.before_tail {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "ZIP directory metadata exceeds its size limit",
            ));
        }
        self.input.read(bytes)
    }
}

pub(crate) fn open(path: &Path) -> io::Result<File> {
    let mut options = File::options();
    options.read(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.custom_flags(libc::O_NONBLOCK);
    }
    let file = options.open(path)?;
    if !file.metadata()?.is_file() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "ZIP input is not a regular file",
        ));
    }
    Ok(file)
}

fn check_cancel(marker: Option<&Path>) -> io::Result<()> {
    if let Some(path) = marker {
        match fs::symlink_metadata(path) {
            Ok(_) => {
                return Err(io::Error::new(
                    io::ErrorKind::Interrupted,
                    "archive extraction cancelled",
                ))
            }
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            Err(error) => return Err(error),
        }
    }
    Ok(())
}

fn add_size(total: u64, amount: u64, limit: u64, message: &str) -> Result<u64> {
    total
        .checked_add(amount)
        .filter(|&n| n <= limit)
        .ok_or_else(|| format!("{message}({}GB)", limit >> 30).into())
}

// archive 4.x tried UTF-8, then used the individual bytes as code points.
fn entry_name(raw: &[u8]) -> Cow<'_, str> {
    match std::str::from_utf8(raw) {
        Ok(name) => Cow::Borrowed(name.strip_prefix('\u{feff}').unwrap_or(name)),
        Err(_) => Cow::Owned(raw.iter().copied().map(char::from).collect()),
    }
}

// A descriptor can omit its signature. Writers may also use a 64-bit
// descriptor for small files when the sizes were unknown during compression.
fn descriptor_len(data: &[u8], crc: u32, compressed: u64, size: u64) -> Option<usize> {
    let signature = 0x0807_4b50u32.to_le_bytes();
    for prefix in [4, 0] {
        if prefix == 4 && !data.starts_with(&signature) {
            continue;
        }
        let Some(sizes) = data[prefix..].strip_prefix(&crc.to_le_bytes()[..]) else {
            continue;
        };
        if sizes.starts_with(&compressed.to_le_bytes())
            && sizes[8..].starts_with(&size.to_le_bytes())
        {
            return Some(prefix + 20);
        }
        if let (Ok(compressed), Ok(size)) = (u32::try_from(compressed), u32::try_from(size)) {
            if sizes.starts_with(&compressed.to_le_bytes())
                && sizes[4..].starts_with(&size.to_le_bytes())
            {
                return Some(prefix + 12);
            }
        }
    }
    None
}

fn entry_end<R: Read + Seek>(
    reader: &mut R,
    file: &ZipFileEntry<'_>,
    central_start: u64,
) -> Result<u64> {
    let start = file.get_metadata().data_start(reader)?;
    let end = start
        .checked_add(file.compressed_size())
        .filter(|&end| end <= central_start)
        .ok_or("ZIP entry extends into the central directory")?;
    if !file.flags().is_using_data_descriptor() {
        return Ok(end);
    }
    reader.seek(SeekFrom::Start(end))?;
    let mut bytes = [0; 24];
    let length = (central_start - end).min(bytes.len() as u64) as usize;
    let data = &mut bytes[..length];
    reader.read_exact(data)?;
    let n = descriptor_len(data, file.crc32(), file.compressed_size(), file.size()).ok_or_else(
        || {
            format!(
                "ZIP data descriptor CRC-32 or size mismatch: {}",
                entry_name(file.name_raw())
            )
        },
    )?;
    Ok(end + n as u64)
}

// Read metadata one verified header at a time. ZipIterable bounds the count
// by the physical bytes before the EOCD and never reserves from that count.
fn scan<R: Read + Seek>(
    input: &mut R,
    limit: u64,
    marker: Option<&Path>,
    limits: DirectoryLimits,
) -> Result<Vec<(ZipFileEntry<'static>, bool)>> {
    check_cancel(marker)?;
    let end = input.seek(SeekFrom::End(0))?;
    // Fixed ZIP64 end record, locator, ZIP32 end, maximum ZIP comment.
    let trailer = 56 + 20 + 22 + u64::from(u16::MAX);
    let reader = DirectoryReader {
        input,
        earliest: end.saturating_sub(limits.bytes.saturating_add(trailer)),
        before_tail: false,
    };
    let mut archive =
        ZipIterable::try_new(reader, Config::default())?.enforce_header_consistency(true);
    if archive.len() > limits.entries {
        return Err("ZIP central directory entry limit exceeded".into());
    }
    let files = archive.files()?;
    // files() has positioned the reader at the central directory. All source
    // data is needed from here on for local-header and descriptor checks.
    if files.reader_mut().before_tail {
        return Err("ZIP central directory exceeds its size limit".into());
    }
    files.reader_mut().earliest = 0;
    let mut entries = Vec::new();
    let mut ranges = Vec::new();
    let mut central_start = None;
    let mut central_end = None;
    let mut total = 0;
    while let Some(file) = files.next() {
        check_cancel(marker)?;
        let file = file?;
        let directory = *central_start.get_or_insert(file.central_header_start());
        let reader = files.reader_mut();
        let position = reader.stream_position()?;
        if position
            .checked_sub(directory)
            .is_none_or(|size| size > limits.bytes)
        {
            return Err("ZIP central directory size limit exceeded".into());
        }
        central_end = Some(position);
        let end = entry_end(reader, &file, directory)?;
        ranges.push((file.header_start(), end));
        total = add_size(total, file.size(), limit, "归档解压后超出安全上限")?;
        entries.push((file, true));
    }
    if let Some(end) = central_end {
        let reader = files.reader_mut();
        reader.seek(SeekFrom::Start(end))?;
        let mut signature = [0; 4];
        reader.read_exact(&mut signature)?;
        if u32::from_le_bytes(signature) == 0x0201_4b50 {
            return Err("ZIP central directory contains more entries than declared".into());
        }
    }
    ranges.sort_unstable();
    if ranges
        .windows(2)
        .any(|pair| pair[0] != pair[1] && pair[0].1 > pair[1].0)
    {
        return Err("overlapping ZIP entries".into());
    }
    // archive 4.x retained the first file for a duplicate name. Verify and
    // charge each member, including repeats that reference the same bytes.
    let mut names = HashMap::new();
    for (file, first) in &mut entries {
        let identity = (file.size(), file.crc32(), file.is_file());
        if let Some(previous) = names.insert(entry_name(file.name_raw()), identity) {
            if previous != identity {
                return Err(format!(
                    "conflicting duplicate ZIP entry: {}",
                    entry_name(file.name_raw())
                )
                .into());
            }
            *first = false;
        }
    }
    Ok(entries)
}

pub(crate) fn validate<R: Read + Seek>(mut input: R) -> Result<()> {
    if !scan(&mut input, u64::MAX, None, DIRECTORY_LIMITS)?
        .iter()
        .any(|(file, _)| !file.is_dir())
    {
        return Err("归档内没有文件".into());
    }
    Ok(())
}

// Keep the public Dart parsePageNumber ordering, including gallery-ID prefixes
// and the signed decimal range accepted by int.tryParse.
fn page_number(stem: &str, gallery: Option<i64>, expected: Option<i64>) -> Option<i64> {
    let mut numbers = stem
        .split(|c: char| !c.is_ascii_digit())
        .filter(|s| !s.is_empty())
        .map(|s| s.parse::<i64>().ok())
        .peekable();
    let first = numbers.next()?;
    let page_like = |n: &i64| *n > 0 && expected.is_none_or(|max| *n <= max);
    if numbers.peek().is_none() {
        return first.filter(page_like);
    }
    if stem.as_bytes()[0].is_ascii_digit()
        && first != gallery
        && first.is_some_and(|n| page_like(&n))
    {
        return first;
    }
    if gallery.is_some() && first == gallery {
        return numbers.flatten().find(page_like);
    }
    std::iter::once(first)
        .chain(numbers)
        .flatten()
        .rfind(|n| page_like(n) && Some(*n) != gallery)
}

fn image_name(path: &Path) -> bool {
    path.extension()
        .and_then(|s| s.to_str())
        .is_some_and(|ext| {
            [
                "jpg", "jpeg", "png", "gif", "webp", "avif", "bmp", "tif", "tiff",
            ]
            .iter()
            .any(|s| ext.eq_ignore_ascii_case(s))
        })
}

// Mirrors lib/magic.dart, including the short signatures accepted from EH.
fn image_ext(bytes: &[u8]) -> Option<&'static str> {
    match bytes {
        [0xff, 0xd8, _, ..] => Some("jpg"),
        [0x89, b'P', _, _, ..] => Some("png"),
        [b'G', b'I', b'F', _, ..] => Some("gif"),
        [b'R', b'I', b'F', b'F', _, _, _, _, b'W', b'E', b'B', b'P', ..] => Some("webp"),
        [_, _, _, _, b'f', b't', b'y', b'p', brand @ ..]
            if matches!(brand.get(..4), Some(b"avif" | b"avis" | b"heic" | b"heix")) =>
        {
            Some("avif")
        }
        [b'B', b'M', _, ..] => Some("bmp"),
        [b'I', b'I', 42, 0, _, ..] | [b'M', b'M', 0, 42, _, ..] => Some("tiff"),
        _ => None,
    }
}

struct Entry {
    file: ZipFileEntry<'static>,
    name: String,
    page: Option<i64>,
    image: bool,
    index: usize,
}

pub(crate) fn extract<R: Read + Seek>(
    mut input: R,
    staging: &Path,
    gallery: Option<i64>,
    expected: Option<i64>,
    limit: u64,
    marker: Option<&Path>,
) -> Result<usize> {
    let mut entries: Vec<_> = scan(&mut input, limit, marker, DIRECTORY_LIMITS)?
        .into_iter()
        .enumerate()
        .map(|(index, (file, first))| {
            let name = entry_name(file.name_raw()).into_owned();
            let path = Path::new(&name);
            let page = path
                .file_stem()
                .and_then(|s| s.to_str())
                .and_then(|s| page_number(s, gallery, expected));
            let image = first && file.is_file() && image_name(path);
            Entry {
                file,
                name,
                page,
                image,
                index,
            }
        })
        .collect();
    // Resolve ties in central-directory order without a second metadata array.
    entries.sort_unstable_by(|a, b| {
        match (a.page, b.page) {
            (Some(x), Some(y)) => x.cmp(&y),
            (Some(_), None) => Ordering::Less,
            (None, Some(_)) => Ordering::Greater,
            (None, None) => a.name.encode_utf16().cmp(b.name.encode_utf16()),
        }
        .then_with(|| a.index.cmp(&b.index))
    });
    let mut buffer = vec![0; CHUNK];
    let mut count = 0usize;
    let mut total = 0;
    for Entry {
        file, name, image, ..
    } in entries
    {
        check_cancel(marker)?;
        let size = file.size();
        let mut member = file.with_reader(&mut input, ZipReadOptions::default())?;
        let read_error = |error: io::Error| {
            if error.kind() == io::ErrorKind::InvalidData && error.to_string() == "Invalid checksum"
            {
                return io::Error::new(error.kind(), format!("归档校验失败：{name} CRC-32 不一致"));
            }
            io::Error::new(error.kind(), format!("{name}: {error}"))
        };
        let mut n = member.read(&mut buffer).map_err(read_error)?;
        let mut out = None;
        if image {
            // A reader may return less than one complete signature on its first
            // read. Normally the first chunk is ready to write in a single call.
            let prefix = size.min(MAGIC_LEN as u64) as usize;
            if n < prefix {
                member
                    .read_exact(&mut buffer[n..prefix])
                    .map_err(read_error)?;
                n = prefix;
            }
            if let Some(ext) = image_ext(&buffer[..n]) {
                count += 1;
                let generated = if gallery.is_some() {
                    format!("{count:03}.{ext}")
                } else {
                    format!("archive-{count:06}.{ext}")
                };
                out = Some(File::create_new(staging.join(generated))?);
            }
        }
        // Drain even skipped files to EOF: zip-rs verifies the CRC there and
        // rejects excess output during each bounded read.
        let mut actual = 0;
        while n != 0 {
            total = add_size(total, n as u64, limit, "归档实际解压内容超出安全上限")?;
            actual += n as u64;
            if let Some(output) = &mut out {
                output.write_all(&buffer[..n])?;
            }
            check_cancel(marker)?;
            n = member.read(&mut buffer).map_err(read_error)?;
        }
        if actual != size {
            return Err(format!("ZIP uncompressed size mismatch: {name}").into());
        }
    }
    check_cancel(marker)?;
    if count == 0 {
        return Err("归档内没有图片".into());
    }
    Ok(count)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;
    use std::path::PathBuf;
    use zip::write::SimpleFileOptions;
    use zip::{CompressionMethod, ZipArchive, ZipWriter};

    struct Stage(PathBuf);

    impl Stage {
        fn new() -> Self {
            let mut id = [0; 16];
            getrandom::getrandom(&mut id).unwrap();
            let path = std::env::temp_dir()
                .join(format!("eh2pdf-unpack-{:032x}", u128::from_le_bytes(id)));
            fs::create_dir(&path).unwrap();
            Self(path)
        }

        fn run(&self, bytes: &[u8], limit: u64) -> Result<usize> {
            extract(Cursor::new(bytes), &self.0, None, None, limit, None)
        }
    }

    impl Drop for Stage {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn zip(files: &[(&str, &[u8], CompressionMethod)]) -> Vec<u8> {
        let mut writer = ZipWriter::new(Cursor::new(Vec::new()));
        for &(name, body, method) in files {
            let options = SimpleFileOptions::default().compression_method(method);
            writer.start_file(name, options).unwrap();
            writer.write_all(body).unwrap();
        }
        writer.finish().unwrap().into_inner()
    }

    fn offsets(bytes: &[u8], index: usize) -> (usize, usize) {
        let archive = ZipArchive::new(Cursor::new(bytes)).unwrap();
        let entry = archive.by_index_data(index).unwrap();
        (
            entry.header_start() as usize,
            entry.central_header_start() as usize,
        )
    }

    #[test]
    fn codecs_and_order_match_gallery_and_source_archives() {
        use CompressionMethod::{Bzip2, Deflated, Stored};
        let mut page = vec![0x35; CHUNK + 23];
        page[..12].copy_from_slice(b"RIFF....WEBP");
        let bytes = zip(&[
            ("gallery/42-2-page.JPEG", &page, Bzip2),
            ("gallery/42-1-first.tiff", b"GIF8", Stored),
            ("gallery/42-1-second.gif", b"BMx", Deflated),
            ("ignored.jpg", b"html", Deflated),
            ("notes.txt", b"GIF8", Stored),
            ("\u{e000}.bmp", b"II*\0x", Deflated),
            ("😀.jpg", b"\x89PNG", Deflated),
        ]);
        let stage = Stage::new();
        validate(Cursor::new(&bytes)).unwrap();
        assert_eq!(
            extract(
                Cursor::new(&bytes),
                &stage.0,
                Some(42),
                Some(5),
                u64::MAX,
                None
            )
            .unwrap(),
            5
        );
        for (name, body) in [
            ("001.gif", &b"GIF8"[..]),
            ("002.bmp", b"BMx"),
            ("003.webp", &page),
            ("004.png", b"\x89PNG"),
            ("005.tiff", b"II*\0x"),
        ] {
            assert_eq!(fs::read(stage.0.join(name)).unwrap(), body);
        }
        let stage = Stage::new();
        assert_eq!(stage.run(&bytes, u64::MAX).unwrap(), 5);
        assert!(stage.0.join("archive-000001.webp").is_file());
    }

    #[test]
    fn signatures_and_ambiguous_numbers_follow_the_dart_contract() {
        for (stem, page) in [
            ("0042", Some(42)),
            ("42-2-5", Some(2)),
            ("42-12345-11", Some(11)),
            ("img2-3", Some(3)),
            ("2_9-3", Some(2)),
            ("99999999999999999999-7", Some(7)),
            ("img3-42", Some(3)),
            ("0", None),
            ("page", None),
        ] {
            assert_eq!(page_number(stem, Some(42), Some(100)), page);
        }
        for &brand in &[b"avif", b"avis", b"heic", b"heix"] {
            let mut header = *b"....ftyp....";
            header[8..].copy_from_slice(brand);
            assert_eq!(image_ext(&header), Some("avif"));
        }
        assert_eq!(image_ext(&[0xff, 0xd8, 0]), Some("jpg"));
        assert_eq!(image_ext(b"MM\0*x"), Some("tiff"));
        for bytes in [
            &[0xff, 0xd8][..],
            b"BM",
            b"GIF",
            b"II*\0",
            b"RIFF....WEB",
            b"....ftyphevc",
        ] {
            assert_eq!(image_ext(bytes), None);
        }
        assert_eq!(entry_name(b"\xf1.jpg"), "ñ.jpg");
        assert!(!image_name(Path::new(".jpg")));
    }

    #[test]
    fn structure_is_lazy_and_every_payload_is_crc_checked() {
        let mut bytes = zip(&[
            ("01.jpg", b"GIF8", CompressionMethod::Stored),
            ("notes.txt", b"document", CompressionMethod::Stored),
        ]);
        let at = bytes.windows(8).position(|s| s == b"document").unwrap();
        bytes[at] ^= 1;
        validate(Cursor::new(&bytes)).unwrap();
        let error = Stage::new().run(&bytes, u64::MAX).unwrap_err().to_string();
        assert!(
            error.contains("notes.txt") && error.contains("CRC-32"),
            "{error}"
        );
    }

    #[test]
    fn uncompressed_limits_apply_to_metadata_and_to_streamed_bytes() {
        let original = zip(&[("readme.txt", b"summary", CompressionMethod::Deflated)]);
        let (local, central) = offsets(&original, 0);
        let stage = Stage::new();
        assert!(stage
            .run(&original, 6)
            .unwrap_err()
            .to_string()
            .contains("安全上限"));
        for declared in [1u32, 9] {
            let mut bytes = original.clone();
            bytes[local + 22..local + 26].copy_from_slice(&declared.to_le_bytes());
            bytes[central + 24..central + 28].copy_from_slice(&declared.to_le_bytes());
            validate(Cursor::new(&bytes)).unwrap();
            let error = stage
                .run(&bytes, u64::from(declared))
                .unwrap_err()
                .to_string();
            assert!(
                error.contains("size") && error.contains("readme.txt"),
                "{error}"
            );
        }
        assert!(add_size(u64::MAX, 1, u64::MAX, "size").is_err());
        assert_eq!(fs::read_dir(&stage.0).unwrap().count(), 0);
    }

    #[test]
    fn accepts_signed_and_unsigned_descriptors_for_zip32_and_zip64_entries() {
        for large in [false, true] {
            let mut writer = ZipWriter::new_stream(Vec::new());
            let options = SimpleFileOptions::default()
                .compression_method(CompressionMethod::Deflated)
                .large_file(large);
            writer.start_file("stream.jpg", options).unwrap();
            writer.write_all(b"GIF8").unwrap();
            let bytes = writer.finish().unwrap().into_inner();
            let dd = bytes.windows(4).position(|s| s == b"PK\x07\x08").unwrap();
            let (_, central) = offsets(&bytes, 0);
            for signed in [true, false] {
                let mut bytes = bytes.clone();
                if !signed {
                    bytes.drain(dd..dd + 4);
                    let end = bytes.len() - 22;
                    bytes[end + 16..end + 20]
                        .copy_from_slice(&((central - 4) as u32).to_le_bytes());
                }
                let stage = Stage::new();
                assert_eq!(stage.run(&bytes, 4).unwrap(), 1);
                assert_eq!(
                    fs::read(stage.0.join("archive-000001.gif")).unwrap(),
                    b"GIF8"
                );
                bytes[dd + if signed { 4 } else { 0 }] ^= 1;
                assert!(validate(Cursor::new(&bytes)).is_err());
            }
        }
        // A CRC can equal the optional signature even in an unsigned descriptor.
        let mut descriptor = vec![];
        for value in [0x0807_4b50u32, 7, 12] {
            descriptor.extend_from_slice(&value.to_le_bytes());
        }
        assert_eq!(descriptor_len(&descriptor, 0x0807_4b50, 7, 12), Some(12));
    }

    #[test]
    fn rejects_inconsistent_counts_names_and_occupied_destinations() {
        let original = zip(&[
            ("1.jpg", b"GIF8", CompressionMethod::Stored),
            ("2.jpg", b"BMx", CompressionMethod::Stored),
        ]);
        let end = original.len() - 22;
        for count in [1u16, 65000] {
            let mut bytes = original.clone();
            bytes[end + 8..end + 10].copy_from_slice(&count.to_le_bytes());
            bytes[end + 10..end + 12].copy_from_slice(&count.to_le_bytes());
            assert!(validate(Cursor::new(bytes)).is_err());
        }
        let mut duplicate = original.clone();
        let (local, central) = offsets(&duplicate, 1);
        duplicate[local + 30] = b'1';
        duplicate[central + 46] = b'1';
        assert!(validate(Cursor::new(duplicate))
            .unwrap_err()
            .to_string()
            .contains("duplicate"));

        let stage = Stage::new();
        let old = stage.0.join("archive-000001.gif");
        fs::write(&old, b"old").unwrap();
        assert!(stage.run(&original, u64::MAX).is_err());
        assert_eq!(fs::read(old).unwrap(), b"old");
    }

    #[test]
    fn identical_duplicate_pages_are_verified_and_charged_but_only_written_once() {
        let mut bytes = zip(&[
            ("a.jpg", b"GIF8", CompressionMethod::Deflated),
            ("b.jpg", b"GIF8", CompressionMethod::Stored),
        ]);
        let (local, central) = offsets(&bytes, 1);
        bytes[local + 30] = b'a';
        bytes[central + 46] = b'a';
        validate(Cursor::new(&bytes)).unwrap();
        assert!(Stage::new()
            .run(&bytes, 4)
            .unwrap_err()
            .to_string()
            .contains("安全上限"));
        let stage = Stage::new();
        assert_eq!(stage.run(&bytes, 8).unwrap(), 1);
        assert_eq!(fs::read_dir(&stage.0).unwrap().count(), 1);
        assert_eq!(
            fs::read(stage.0.join("archive-000001.gif")).unwrap(),
            b"GIF8"
        );
        let payload = bytes[local..central]
            .windows(4)
            .position(|s| s == b"GIF8")
            .unwrap();
        bytes[local + payload] ^= 1;
        let error = Stage::new().run(&bytes, 8).unwrap_err().to_string();
        assert!(error.contains("CRC-32"), "{error}");
    }

    #[test]
    fn directory_limits_apply_even_when_all_payloads_are_empty() {
        let bytes = zip(&[
            ("a", b"", CompressionMethod::Stored),
            ("another-name", b"", CompressionMethod::Stored),
        ]);
        let (_, start) = offsets(&bytes, 0);
        let size = (bytes.len() - 22 - start) as u64;
        let index = |entries, bytes_limit| {
            scan(
                &mut Cursor::new(&bytes),
                0,
                None,
                DirectoryLimits {
                    entries,
                    bytes: bytes_limit,
                },
            )
        };
        assert_eq!(index(2, size).unwrap().len(), 2);
        assert!(index(1, size)
            .unwrap_err()
            .to_string()
            .contains("entry limit"));
        assert!(index(2, size - 1)
            .unwrap_err()
            .to_string()
            .contains("size limit"));
    }

    #[test]
    fn zip64_footer_metadata_is_bounded_before_the_zip_reader_allocates_it() {
        let mut bytes = zip(&[("a.jpg", b"GIF8", CompressionMethod::Stored)]);
        let (_, central) = offsets(&bytes, 0);
        let zip32 = bytes.split_off(bytes.len() - 22);
        let end64 = bytes.len() as u64;
        let directory_size = end64 - central as u64;
        let extra = 80 * 1024;
        bytes.extend_from_slice(b"PK\x06\x06");
        bytes.extend_from_slice(&(44u64 + extra as u64).to_le_bytes());
        bytes.extend_from_slice(&[45, 0, 45, 0, 0, 0, 0, 0, 0, 0, 0, 0]);
        for field in [1, 1, directory_size, central as u64] {
            bytes.extend_from_slice(&field.to_le_bytes());
        }
        bytes.resize(bytes.len() + extra, 0);
        bytes.extend_from_slice(b"PK\x06\x07\0\0\0\0");
        bytes.extend_from_slice(&end64.to_le_bytes());
        bytes.extend_from_slice(&1u32.to_le_bytes());
        bytes.extend_from_slice(&zip32);
        validate(Cursor::new(&bytes)).unwrap();
        assert!(scan(
            &mut Cursor::new(&bytes),
            4,
            None,
            DirectoryLimits {
                entries: 1,
                bytes: 100
            }
        )
        .is_err());
    }

    #[test]
    fn cancellation_is_observed_during_an_entry() {
        struct MarkOnRead<'a> {
            input: Cursor<Vec<u8>>,
            marker: &'a Path,
        }
        impl Read for MarkOnRead<'_> {
            fn read(&mut self, bytes: &mut [u8]) -> io::Result<usize> {
                if bytes.len() == CHUNK {
                    fs::write(self.marker, b"")?;
                }
                self.input.read(bytes)
            }
        }
        impl Seek for MarkOnRead<'_> {
            fn seek(&mut self, position: SeekFrom) -> io::Result<u64> {
                self.input.seek(position)
            }
        }
        let stage = Stage::new();
        let marker = stage.0.join("cancel");
        let mut body = vec![0u8; CHUNK * 3];
        body[..4].copy_from_slice(b"GIF8");
        let input = MarkOnRead {
            input: Cursor::new(zip(&[("1.jpg", &body, CompressionMethod::Stored)])),
            marker: &marker,
        };
        let err = extract(input, &stage.0, None, None, u64::MAX, Some(&marker)).unwrap_err();
        assert_eq!(
            err.downcast_ref::<io::Error>().unwrap().kind(),
            io::ErrorKind::Interrupted
        );
        assert!(stage.0.join("archive-000001.gif").metadata().unwrap().len() < body.len() as u64);
    }
}
