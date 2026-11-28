use std::fs::{self, File};
use std::io::{self, BufWriter, Read, Seek, Write};
use std::path::{Path, PathBuf};

const CHUNK: usize = 1024 * 1024;
const STREAM_CHUNK: usize = 256 * 1024;
const ZIP32_MAX: u64 = u32::MAX as u64;

fn cancelled(marker: Option<&Path>) -> io::Result<()> {
    if let Some(path) = marker {
        match fs::symlink_metadata(path) {
            Ok(_) => {
                return Err(io::Error::new(
                    io::ErrorKind::Interrupted,
                    "CBZ export cancelled",
                ))
            }
            Err(e) if e.kind() == io::ErrorKind::NotFound => {}
            Err(e) => return Err(e),
        }
    }
    Ok(())
}

fn changed() -> io::Error {
    io::Error::new(
        io::ErrorKind::InvalidData,
        "CBZ input changed while reading",
    )
}

fn add_offset(a: u64, b: u64) -> io::Result<u64> {
    a.checked_add(b)
        .ok_or_else(|| io::Error::other("ZIP archive offset overflow"))
}

fn transfer(
    input: &mut impl Read,
    output: &mut impl Write,
    buffer: &mut [u8],
    mut remaining: u64,
    marker: Option<&Path>,
) -> io::Result<u32> {
    let mut crc = crc32fast::Hasher::new();
    while remaining != 0 {
        cancelled(marker)?;
        let len = remaining.min(buffer.len() as u64) as usize;
        let chunk = &mut buffer[..len];
        input.read_exact(chunk).map_err(|e| {
            if e.kind() == io::ErrorKind::UnexpectedEof {
                changed()
            } else {
                e
            }
        })?;
        crc.update(chunk);
        output.write_all(chunk)?;
        remaining -= len as u64;
    }
    // Both passes must end at the length used in the local and central headers.
    match input.read_exact(&mut [0]) {
        Err(e) if e.kind() == io::ErrorKind::UnexpectedEof => Ok(crc.finalize()),
        Err(e) => Err(e),
        Ok(()) => Err(changed()),
    }
}

trait LittleEndian: Write {
    fn le16(&mut self, n: u16) -> io::Result<()> {
        self.write_all(&n.to_le_bytes())
    }
    fn le32(&mut self, n: u32) -> io::Result<()> {
        self.write_all(&n.to_le_bytes())
    }
    fn le64(&mut self, n: u64) -> io::Result<()> {
        self.write_all(&n.to_le_bytes())
    }
}
impl<W: Write> LittleEndian for W {}

struct Entry<'a> {
    name: &'a str,
    size: u64,
    offset: u64,
    crc: u32,
    datetime: u32,
}

impl Entry<'_> {
    fn header(&self, out: &mut impl Write, central: bool) -> io::Result<u64> {
        let large_size = self.size >= ZIP32_MAX;
        let large_offset = central && self.offset >= ZIP32_MAX;
        // ZIP64 extra values follow the sentinel fields in specification order.
        let values = 16 * u16::from(large_size) + 8 * u16::from(large_offset);
        let extra = if values == 0 { 0 } else { 4 + values };
        let version = if extra == 0 { 20 } else { 45 };
        if central {
            out.le32(0x0201_4b50)?;
            out.le16(version)?; // DOS creator, same mode bits as the Dart encoder
        } else {
            out.le32(0x0403_4b50)?;
        }
        out.le16(version)?;
        out.le16(1 << 11)?; // UTF-8 names
        out.le16(0)?; // STORE
        out.le32(self.datetime)?;
        out.le32(self.crc)?;
        let size = u32::try_from(self.size).unwrap_or(u32::MAX);
        out.le32(size)?;
        out.le32(size)?;
        out.le16(u16::try_from(self.name.len()).map_err(io::Error::other)?)?;
        out.le16(extra)?;
        if central {
            out.le16(0)?; // comment length
            out.le16(0)?; // starting disk
            out.le16(0)?; // internal file attributes
            out.le32(0o644 << 16)?;
            out.le32(u32::try_from(self.offset).unwrap_or(u32::MAX))?;
        }
        out.write_all(self.name.as_bytes())?;
        if extra > 0 {
            out.le16(1)?; // ZIP64 extended information
            out.le16(values)?;
            if large_size {
                out.le64(self.size)?;
                out.le64(self.size)?;
            }
            if large_offset {
                out.le64(self.offset)?;
            }
        }
        let fixed = if central { 46 } else { 30 };
        Ok(fixed + self.name.len() as u64 + u64::from(extra))
    }
}

fn end_directory(out: &mut impl Write, count: u64, offset: u64, size: u64) -> io::Result<()> {
    let end = add_offset(offset, size)?;
    if count >= u64::from(u16::MAX) || offset >= ZIP32_MAX || size >= ZIP32_MAX {
        out.le32(0x0606_4b50)?;
        out.le64(44)?; // bytes following the size field
        out.le16(45)?;
        out.le16(45)?;
        out.le32(0)?;
        out.le32(0)?;
        out.le64(count)?;
        out.le64(count)?;
        out.le64(size)?;
        out.le64(offset)?;
        out.le32(0x0706_4b50)?; // ZIP64 locator
        out.le32(0)?;
        out.le64(end)?;
        out.le32(1)?;
    }
    out.le32(0x0605_4b50)?;
    out.le16(0)?;
    out.le16(0)?;
    let entries = u16::try_from(count).unwrap_or(u16::MAX);
    out.le16(entries)?;
    out.le16(entries)?;
    out.le32(u32::try_from(size).unwrap_or(u32::MAX))?;
    out.le32(u32::try_from(offset).unwrap_or(u32::MAX))?;
    out.le16(0)
}

pub(crate) struct CbzArchive {
    out: BufWriter<File>,
    directory: Vec<u8>,
    buffer: Vec<u8>,
    offset: u64,
    count: u64,
    datetime: u32,
    marker: Option<PathBuf>,
    failed: bool,
}

impl CbzArchive {
    pub(crate) fn new(
        staged: &Path,
        dos_datetime: u32,
        cancel_marker: Option<&Path>,
    ) -> io::Result<Self> {
        cancelled(cancel_marker)?;
        Ok(Self {
            // Buffer short headers and tiny entries; larger pages already live
            // in the transfer buffer and can go straight to the file.
            out: BufWriter::with_capacity(8 * 1024, File::create_new(staged)?),
            directory: Vec::new(),
            buffer: Vec::new(),
            offset: 0,
            count: 0,
            datetime: dos_datetime,
            marker: cancel_marker.map(Path::to_path_buf),
            failed: false,
        })
    }

    fn begin_entry(&mut self, name: &str) -> io::Result<()> {
        self.healthy()?;
        // Once an entry fails, finish must never approve an incomplete archive.
        self.failed = true;
        cancelled(self.marker.as_deref())?;
        let bytes = name.as_bytes();
        if matches!(name, "" | "." | "..")
            || bytes.len() > usize::from(u16::MAX)
            || name.contains(['\0', '/', '\\'])
            || (bytes.len() >= 2 && bytes[0].is_ascii_alphabetic() && bytes[1] == b':')
        {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "invalid CBZ entry name",
            ));
        }
        Ok(())
    }

    fn healthy(&self) -> io::Result<()> {
        if self.failed {
            Err(io::Error::other("incomplete CBZ entry"))
        } else {
            Ok(())
        }
    }

    fn headers(&mut self, name: &str, size: u64, crc: u32) -> io::Result<()> {
        let entry = Entry {
            name,
            size,
            offset: self.offset,
            crc,
            datetime: self.datetime,
        };
        self.directory
            .try_reserve(46 + name.len() + 28)
            .map_err(io::Error::other)?;
        entry.header(&mut self.directory, true)?;
        let header_size = entry.header(&mut self.out, false)?;
        self.offset = add_offset(add_offset(self.offset, header_size)?, size)?;
        self.count = add_offset(self.count, 1)?;
        Ok(())
    }

    pub(crate) fn add_bytes(&mut self, name: &str, bytes: &[u8]) -> io::Result<()> {
        self.begin_entry(name)?;
        let mut crc = crc32fast::Hasher::new();
        for chunk in bytes.chunks(CHUNK) {
            cancelled(self.marker.as_deref())?;
            crc.update(chunk);
        }
        self.headers(name, bytes.len() as u64, crc.finalize())?;
        for chunk in bytes.chunks(CHUNK) {
            cancelled(self.marker.as_deref())?;
            self.out.write_all(chunk)?;
        }
        self.failed = false;
        Ok(())
    }

    pub(crate) fn add_path(&mut self, name: &str, path: &Path) -> io::Result<()> {
        self.begin_entry(name)?;
        let at_page = |e: io::Error| {
            io::Error::new(
                e.kind(),
                format!("packing CBZ page {}: {e}", path.display()),
            )
        };
        let mut options = File::options();
        options.read(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.custom_flags(libc::O_NONBLOCK);
        }
        let mut input = options.open(path).map_err(at_page)?;
        let metadata = input.metadata().map_err(at_page)?;
        if !metadata.is_file() {
            return Err(at_page(io::Error::new(
                io::ErrorKind::InvalidInput,
                "CBZ input is not a regular file",
            )));
        }
        let size = metadata.len();
        // Keep a small page for its one-pass write. On larger pages both
        // passes can reuse a smaller, cache-friendly read window.
        let keep_page = size <= CHUNK as u64;
        let needed = if keep_page {
            size as usize
        } else {
            STREAM_CHUNK
        };
        if self.buffer.len() < needed {
            let capacity = needed.next_power_of_two();
            self.buffer
                .try_reserve_exact(capacity - self.buffer.len())
                .map_err(io::Error::other)?;
            // Reserve geometrically, but only touch the pages this read needs.
            self.buffer.resize(needed, 0);
        }
        let crc = transfer(
            &mut input,
            &mut io::sink(),
            &mut self.buffer[..needed],
            size,
            self.marker.as_deref(),
        )
        .map_err(at_page)?;
        cancelled(self.marker.as_deref())?;
        self.headers(name, size, crc)?;
        if keep_page {
            self.out.write_all(&self.buffer[..needed])?;
        } else {
            input.rewind().map_err(at_page)?;
            let copied = transfer(
                &mut input,
                &mut self.out,
                &mut self.buffer[..needed],
                size,
                self.marker.as_deref(),
            )
            .map_err(at_page)?;
            if copied != crc {
                return Err(at_page(changed()));
            }
        }
        self.failed = false;
        Ok(())
    }

    pub(crate) fn finish(mut self) -> io::Result<()> {
        self.healthy()?;
        cancelled(self.marker.as_deref())?;
        for chunk in self.directory.chunks(CHUNK) {
            cancelled(self.marker.as_deref())?;
            self.out.write_all(chunk)?;
        }
        end_directory(
            &mut self.out,
            self.count,
            self.offset,
            self.directory.len() as u64,
        )?;
        self.out.flush()?;
        cancelled(self.marker.as_deref())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};

    struct Temp(PathBuf);

    impl Temp {
        fn new() -> Self {
            static NEXT: AtomicUsize = AtomicUsize::new(0);
            loop {
                let id = NEXT.fetch_add(1, Ordering::Relaxed);
                let path = std::env::temp_dir()
                    .join(format!("eh2pdf-cbz-rust-{}-{id}", std::process::id()));
                match fs::create_dir(&path) {
                    Ok(()) => return Self(path),
                    Err(e) if e.kind() == io::ErrorKind::AlreadyExists => continue,
                    Err(e) => panic!("{e}"),
                }
            }
        }
    }

    impl Drop for Temp {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn u16_at(bytes: &[u8], at: usize) -> u16 {
        u16::from_le_bytes(bytes[at..at + 2].try_into().unwrap())
    }

    fn u32_at(bytes: &[u8], at: usize) -> u32 {
        u32::from_le_bytes(bytes[at..at + 4].try_into().unwrap())
    }

    fn u64_at(bytes: &[u8], at: usize) -> u64 {
        u64::from_le_bytes(bytes[at..at + 8].try_into().unwrap())
    }

    #[test]
    fn file_scratch_only_initializes_the_snapshot_or_streaming_window() {
        let dir = Temp::new();
        let page = dir.0.join("page");
        let mut archive = CbzArchive::new(&dir.0.join("out"), 0, None).unwrap();
        for (size, expected) in [
            (17_306, 17_306),
            (2 * CHUNK + 17, STREAM_CHUNK),
            (CHUNK - 1, CHUNK - 1),
            (3 * CHUNK, CHUNK - 1),
        ] {
            File::create(&page).unwrap().set_len(size as u64).unwrap();
            archive.add_path(&format!("{size}.bin"), &page).unwrap();
            assert_eq!(archive.buffer.len(), expected);
        }
        archive.finish().unwrap();
    }

    #[test]
    fn local_and_central_zip64_fields_follow_their_sentinels() {
        let max = ZIP32_MAX;
        for (size, offset, local_values, central_values) in [
            (max - 1, max - 1, vec![], vec![]),
            (max, 8, vec![max, max], vec![max, max]),
            (9, max, vec![], vec![max]),
            (
                max + 1,
                max + 2,
                vec![max + 1, max + 1],
                vec![max + 1, max + 1, max + 2],
            ),
        ] {
            let entry = Entry {
                name: "画.jpg",
                size,
                offset,
                crc: 0x12345678,
                datetime: 0x12345678,
            };
            for (central, values) in [(false, local_values), (true, central_values)] {
                let mut bytes = Vec::new();
                let len = entry.header(&mut bytes, central).unwrap();
                assert_eq!(len, bytes.len() as u64);
                let fixed = if central { 46 } else { 30 };
                let prefix = if central { 2 } else { 0 };
                assert_eq!(
                    u16_at(&bytes, 4 + prefix),
                    if values.is_empty() { 20 } else { 45 }
                );
                assert_eq!(u16_at(&bytes, 6 + prefix), 1 << 11);
                assert_eq!(u16_at(&bytes, 8 + prefix), 0);
                assert_eq!(u32_at(&bytes, 10 + prefix), entry.datetime);
                assert_eq!(u32_at(&bytes, 14 + prefix), entry.crc);
                assert_eq!(u32_at(&bytes, 18 + prefix) as u64, size.min(max));
                assert_eq!(u32_at(&bytes, 22 + prefix) as u64, size.min(max));
                if central {
                    assert_eq!(u32_at(&bytes, 42) as u64, offset.min(max));
                }
                let end = fixed + entry.name.len();
                assert_eq!(&bytes[fixed..end], entry.name.as_bytes());
                let extra = &bytes[end..];
                assert_eq!(u16_at(&bytes, 28 + prefix) as usize, extra.len());
                if values.is_empty() {
                    assert!(extra.is_empty());
                } else {
                    assert_eq!(u16_at(extra, 0), 1);
                    assert_eq!(u16_at(extra, 2) as usize, values.len() * 8);
                    for (i, value) in values.iter().enumerate() {
                        assert_eq!(u64_at(extra, 4 + 8 * i), *value);
                    }
                }
            }
        }
    }

    #[test]
    fn end_records_cover_zip64_count_directory_size_and_offset() {
        let mut bytes = Vec::new();
        end_directory(&mut bytes, 65534, 42, 57).unwrap();
        assert_eq!(bytes.len(), 22);
        assert_eq!(u32_at(&bytes, 0), 0x0605_4b50);
        for (count, offset, size) in [
            (65535, 42, 57),
            (65536, 0, 0),
            (2, ZIP32_MAX, 7),
            (23, 100, ZIP32_MAX),
        ] {
            bytes.clear();
            end_directory(&mut bytes, count, offset, size).unwrap();
            assert_eq!(bytes.len(), 98);
            assert_eq!(u32_at(&bytes, 0), 0x0606_4b50);
            assert_eq!(u64_at(&bytes, 24), count);
            assert_eq!(u64_at(&bytes, 32), count);
            assert_eq!(u64_at(&bytes, 40), size);
            assert_eq!(u64_at(&bytes, 48), offset);
            assert_eq!(u32_at(&bytes, 56), 0x0706_4b50);
            assert_eq!(u64_at(&bytes, 64), offset + size);
            assert_eq!(u32_at(&bytes, 76), 0x0605_4b50);
            assert_eq!(u16_at(&bytes, 86) as u64, count.min(65535));
            assert_eq!(u32_at(&bytes, 88) as u64, size.min(ZIP32_MAX));
            assert_eq!(u32_at(&bytes, 92) as u64, offset.min(ZIP32_MAX));
        }
        assert!(end_directory(&mut bytes, 1, u64::MAX, 5).is_err());
    }

    struct ShortReads<'a>(&'a [u8]);

    impl Read for ShortReads<'_> {
        fn read(&mut self, bytes: &mut [u8]) -> io::Result<usize> {
            let n = bytes.len().min(2);
            self.0.read(&mut bytes[..n])
        }
    }

    #[test]
    fn transfer_fills_short_reads_and_rejects_size_changes() {
        let data = b"123456789";
        let mut bytes = Vec::new();
        let crc = transfer(&mut ShortReads(data), &mut bytes, &mut [0; 4], 9, None).unwrap();
        assert_eq!(crc, 0xcbf43926);
        assert_eq!(&bytes, data);
        for expected in [8, 10] {
            let err = transfer(
                &mut ShortReads(data),
                &mut io::sink(),
                &mut [0; 4],
                expected,
                None,
            )
            .unwrap_err();
            assert_eq!(err.kind(), io::ErrorKind::InvalidData);
        }
    }

    struct CancelOnWrite<'a> {
        marker: &'a Path,
        written: usize,
    }

    impl Write for CancelOnWrite<'_> {
        fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
            fs::write(self.marker, b"")?;
            self.written += bytes.len();
            Ok(bytes.len())
        }
        fn flush(&mut self) -> io::Result<()> {
            Ok(())
        }
    }

    #[test]
    fn cancellation_is_checked_between_chunks_and_before_finishing() {
        let dir = Temp::new();
        let marker = dir.0.join("cancel");
        let output = dir.0.join("out");
        let archive = CbzArchive::new(&output, 0, Some(&marker)).unwrap();
        let mut writer = CancelOnWrite {
            marker: &marker,
            written: 0,
        };
        let err = transfer(
            &mut &b"123456789"[..],
            &mut writer,
            &mut [0; 4],
            9,
            Some(&marker),
        )
        .unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::Interrupted);
        assert_eq!(writer.written, 4);
        assert_eq!(
            archive.finish().unwrap_err().kind(),
            io::ErrorKind::Interrupted
        );
        let invalid = marker.join("child");
        let kind = fs::symlink_metadata(&invalid).unwrap_err().kind();
        assert_eq!(
            cancelled(Some(&invalid)).err().map(|e| e.kind()),
            (kind != io::ErrorKind::NotFound).then_some(kind),
        );
    }

    #[test]
    fn failed_entry_cannot_be_finished_or_replace_existing_output() {
        let dir = Temp::new();
        let stage = dir.0.join("out");
        fs::write(&stage, b"previous").unwrap();
        assert!(CbzArchive::new(&stage, 0, None).is_err());
        assert_eq!(fs::read(&stage).unwrap(), b"previous");
        let long = "画".repeat(21846);
        for name in ["", ".", "..", "a/b", "a\\b", "D:page", "a\0b", &long] {
            let mut archive = CbzArchive::new(&dir.0.join("new"), 0, None).unwrap();
            assert_eq!(
                archive.add_bytes(name, b"a").unwrap_err().kind(),
                io::ErrorKind::InvalidInput
            );
            assert!(archive.finish().is_err());
            fs::remove_file(dir.0.join("new")).unwrap();
        }
        let mut archive = CbzArchive::new(&dir.0.join("new"), 0, None).unwrap();
        let missing = dir.0.join("missing.png");
        let error = archive.add_path("file.png", &missing).unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::NotFound);
        assert!(error.to_string().contains("missing.png"));
        assert!(archive.finish().is_err());
    }
}
