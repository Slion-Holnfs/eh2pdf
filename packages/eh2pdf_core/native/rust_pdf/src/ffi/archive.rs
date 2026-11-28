use super::{path_bytes, report};
use crate::{unpack, Result};
use safer_ffi::prelude::*;
use std::fs::OpenOptions;
use std::io::{self, BufReader, Cursor, Read, Seek};
use std::path::Path;

trait ArchiveInput: Read + Seek {}
impl<T: Read + Seek> ArchiveInput for T {}

fn input(bytes: &[u8], is_path: bool) -> Result<Box<dyn ArchiveInput + '_>> {
    Ok(if is_path {
        Box::new(BufReader::new(unpack::open(Path::new(path_bytes(bytes)?))?))
    } else {
        Box::new(Cursor::new(bytes))
    })
}

#[ffi_export]
fn engine_validate_zip(
    source: c_slice::Ref<'_, u8>,
    is_path: bool,
    error: c_slice::Mut<'_, u8>,
) -> i32 {
    report(&mut (), error, || {
        unpack::validate(input(source.as_slice(), is_path)?)
    })
}

#[ffi_export]
fn engine_extract_zip(
    source: c_slice::Ref<'_, u8>,
    flags: u8,
    staging: c_slice::Ref<'_, u8>,
    gallery_id: i64,
    expected: i64,
    limit: u64,
    marker: c_slice::Ref<'_, u8>,
    count: &mut usize,
    error: c_slice::Mut<'_, u8>,
) -> i32 {
    report(count, error, || {
        if flags & !7 != 0 {
            return Err("invalid ZIP options".into());
        }
        let marker = marker.as_slice();
        let cancel = if marker.is_empty() {
            None
        } else {
            Some(Path::new(path_bytes(marker)?))
        };
        unpack::extract(
            input(source.as_slice(), flags & 1 != 0)?,
            Path::new(path_bytes(staging.as_slice())?),
            (flags & 2 != 0).then_some(gallery_id),
            (flags & 4 != 0).then_some(expected),
            limit,
            cancel,
        )
    })
}

#[ffi_export]
fn engine_extract_gzip(
    source: c_slice::Ref<'_, u8>,
    is_path: bool,
    output: c_slice::Ref<'_, u8>,
    limit: u64,
    error: c_slice::Mut<'_, u8>,
) -> i32 {
    report(&mut (), error, || {
        let mut decoder = flate2::read::MultiGzDecoder::new(input(source.as_slice(), is_path)?);
        let mut file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(path_bytes(output.as_slice())?)?;
        // Read through the trailer of every member, including when the output
        // ends exactly at the limit. The caller owns the private staging file.
        io::copy(&mut decoder.by_ref().take(limit), &mut file)?;
        if decoder.read(&mut [0])? != 0 {
            return Err("gzip output exceeds size limit".into());
        }
        file.sync_data()?;
        Ok(())
    })
}
