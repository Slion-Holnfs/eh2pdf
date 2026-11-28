use crate::{cbz::CbzArchive, cipher, lossless, page, raster, Result};
use safer_ffi::prelude::*;
use std::panic::{catch_unwind, UnwindSafe};
use zeroize::Zeroize;

mod archive;

#[derive_ReprC]
#[repr(u8)]
#[derive(Clone, Copy)]
pub enum ImageKind {
    Raster,
    Jpeg,
    Avif,
    Other,
}

#[derive_ReprC]
#[repr(C)]
pub struct ImageInfo {
    pub bytes: u64,
    pub width: u32,
    pub height: u32,
    pub kind: ImageKind,
}

#[derive_ReprC]
#[repr(C)]
pub struct PageSpec {
    pub width: f64,
    pub height: f64,
    pub parent: u32,
    pub page: u32,
    pub image: u32,
    pub contents: u32,
    pub mask: u32,
    pub profile: u32,
    pub compress: bool,
}

#[derive_ReprC]
#[repr(C)]
pub struct Target {
    pub width: u32,
    pub height: u32,
    pub quality: u8,
}

#[derive_ReprC]
#[repr(C)]
#[derive(Default)]
pub struct Offsets {
    pub image: u64,
    pub contents: u64,
    pub page: u64,
    pub mask: u64,
    pub profile: u64,
}

// Borrowed inputs and caller-owned outputs never outlive the call. A decoder
// error (including an unexpected codec panic) rolls back the staged archive.
fn report<T>(
    out: &mut T,
    error: c_slice::Mut<'_, u8>,
    operation: impl FnOnce() -> Result<T> + UnwindSafe,
) -> i32 {
    let (code, message) = match catch_unwind(operation) {
        Ok(Ok(value)) => {
            *out = value;
            return 0;
        }
        Ok(Err(err)) => {
            // Keep formats/variants previously decoded by the Dart image
            // package available. Memory and dimension limits are terminal.
            let code = if matches!(
                err.downcast_ref::<image::ImageError>(),
                Some(image::ImageError::Unsupported(_))
            ) {
                -2
            } else {
                -1
            };
            (code, err.to_string())
        }
        Err(_) => (-1, "native processing failed unexpectedly".to_owned()),
    };
    let error = error.as_slice();
    if !error.is_empty() {
        let n = message.len().min(error.len() - 1);
        error[..n].copy_from_slice(&message.as_bytes()[..n]);
        error[n] = 0;
    }
    code
}

fn path_bytes(bytes: &[u8]) -> Result<&str> {
    let path = std::str::from_utf8(bytes)?;
    if path.is_empty() || path.as_bytes().contains(&0) {
        return Err("invalid empty or NUL-containing path".into());
    }
    Ok(path)
}

#[ffi_export]
fn engine_crc32(previous: u32, bytes: c_slice::Ref<'_, u8>) -> u32 {
    let mut hash = crc32fast::Hasher::new_with_initial(previous);
    hash.update(bytes.as_slice());
    hash.finalize()
}

#[ffi_export]
fn engine_write_cbz(
    output: c_slice::Ref<'_, u8>,
    manifest: c_slice::Ref<'_, u8>,
    count: usize,
    xml: c_slice::Ref<'_, u8>,
    cancel_marker: c_slice::Ref<'_, u8>,
    dos_datetime: u32,
    error: c_slice::Mut<'_, u8>,
) -> i32 {
    use std::path::Path;

    report(&mut (), error, || {
        let output = Path::new(path_bytes(output.as_slice())?);
        let marker = cancel_marker.as_slice();
        let marker = if marker.is_empty() {
            None
        } else {
            Some(Path::new(path_bytes(marker)?))
        };
        let bytes = manifest.as_slice();
        // Each page has two nonempty, NUL-terminated UTF-8 strings. No Dart
        // pointers or page data are held outside this call.
        if count > bytes.len() / 4 || (!bytes.is_empty() && bytes.last() != Some(&0)) {
            return Err("invalid CBZ entry list".into());
        }
        let mut fields = std::str::from_utf8(bytes)?.split_terminator('\0');
        let mut archive = CbzArchive::new(output, dos_datetime, marker)?;
        if !xml.as_slice().is_empty() {
            archive.add_bytes("ComicInfo.xml", xml.as_slice())?;
        }
        for _ in 0..count {
            let path = fields
                .next()
                .filter(|s| !s.is_empty())
                .ok_or("missing CBZ page path")?;
            let name = fields.next().ok_or("missing CBZ entry name")?;
            archive.add_path(name, Path::new(path))?;
        }
        if fields.next().is_some() {
            return Err("unexpected CBZ entry".into());
        }
        archive.finish()?;
        Ok(())
    })
}

#[ffi_export]
fn engine_probe_image(
    path: c_slice::Ref<'_, u8>,
    out: &mut ImageInfo,
    error: c_slice::Mut<'_, u8>,
) -> i32 {
    report(out, error, || {
        raster::probe_image(path_bytes(path.as_slice())?)
    })
}

#[ffi_export]
fn engine_probe_bytes(
    bytes: c_slice::Ref<'_, u8>,
    out: &mut ImageInfo,
    error: c_slice::Mut<'_, u8>,
) -> i32 {
    report(out, error, || raster::probe_bytes(bytes.as_slice()))
}

#[ffi_export]
fn engine_archive_animation(
    path: c_slice::Ref<'_, u8>,
    out: &mut crate::animation::ArchiveAnimation,
    error: c_slice::Mut<'_, u8>,
) -> i32 {
    report(out, error, || {
        crate::animation::archive_animation(path_bytes(path.as_slice())?)
    })
}

#[ffi_export]
fn engine_append_jpeg(
    input: c_slice::Ref<'_, u8>,
    output: c_slice::Ref<'_, u8>,
    page: &PageSpec,
    key: c_slice::Ref<'_, u8>,
    out: &mut Offsets,
    error: c_slice::Mut<'_, u8>,
) -> i32 {
    report(out, error, || {
        page::append_jpeg(
            path_bytes(input.as_slice())?,
            path_bytes(output.as_slice())?,
            page,
            key.as_slice(),
        )
    })
}

#[ffi_export]
fn engine_prepare_raster(
    input: c_slice::Ref<'_, u8>,
    fragment: c_slice::Ref<'_, u8>,
    page: &PageSpec,
    key: c_slice::Ref<'_, u8>,
    target: &Target,
    out: &mut Offsets,
    error: c_slice::Mut<'_, u8>,
) -> i32 {
    report(out, error, || {
        lossless::prepare_raster(
            path_bytes(input.as_slice())?,
            path_bytes(fragment.as_slice())?,
            page,
            key.as_slice(),
            target,
        )
    })
}

#[ffi_export]
fn engine_prepare_pixels(
    rgba: c_slice::Ref<'_, u8>,
    width: u32,
    height: u32,
    bits: u8,
    icc: c_slice::Ref<'_, u8>,
    fragment: c_slice::Ref<'_, u8>,
    page: &PageSpec,
    key: c_slice::Ref<'_, u8>,
    target: &Target,
    out: &mut Offsets,
    error: c_slice::Mut<'_, u8>,
) -> i32 {
    report(out, error, || {
        lossless::Samples::rgba(rgba.as_slice(), width, height, bits)?.write(
            path_bytes(fragment.as_slice())?,
            page,
            key.as_slice(),
            target,
            Some(icc.as_slice()),
        )
    })
}

#[ffi_export]
fn engine_encode_file(
    input: c_slice::Ref<'_, u8>,
    output: c_slice::Ref<'_, u8>,
    target: &Target,
    can_keep_original: bool,
    kept: &mut u8,
    error: c_slice::Mut<'_, u8>,
) -> i32 {
    report(kept, error, || {
        raster::encode_file(
            path_bytes(input.as_slice())?,
            path_bytes(output.as_slice())?,
            target,
            can_keep_original,
        )
        .map(u8::from)
    })
}

#[ffi_export]
fn engine_encode_pixels(
    rgba: c_slice::Ref<'_, u8>,
    width: u32,
    height: u32,
    output: c_slice::Ref<'_, u8>,
    target: &Target,
    error: c_slice::Mut<'_, u8>,
) -> i32 {
    report(&mut (), error, || {
        raster::encode_pixels(
            rgba.as_slice(),
            width,
            height,
            path_bytes(output.as_slice())?,
            target,
        )
    })
}

#[ffi_export]
fn engine_append_fragment(
    input: c_slice::Ref<'_, u8>,
    output: c_slice::Ref<'_, u8>,
    base: &mut u64,
    error: c_slice::Mut<'_, u8>,
) -> i32 {
    report(base, error, || {
        page::append_fragment(
            path_bytes(input.as_slice())?,
            path_bytes(output.as_slice())?,
        )
    })
}

#[ffi_export]
fn engine_password_hash_r6(
    password: c_slice::Mut<'_, u8>,
    salt: c_slice::Ref<'_, u8>,
    user_value: c_slice::Ref<'_, u8>,
    result: c_slice::Mut<'_, u8>,
) -> i32 {
    let password = password.as_slice();
    let status = cipher::password_hash_r6(
        password,
        salt.as_slice(),
        user_value.as_slice(),
        result.as_slice(),
    );
    // This is the native by-value copy of the caller's password.
    password.zeroize();
    match status {
        Ok(()) => 0,
        Err(_) => -1,
    }
}

#[ffi_export]
fn engine_encrypt_pdf_cbc(
    key: c_slice::Ref<'_, u8>,
    iv: c_slice::Ref<'_, u8>,
    data: c_slice::Mut<'_, u8>,
) -> i32 {
    match cipher::encrypt_pdf_cbc(key.as_slice(), iv.as_slice(), data.as_slice()) {
        Ok(()) => 0,
        Err(_) => -1,
    }
}

#[cfg(all(test, feature = "headers"))]
#[test]
#[ignore = "explicitly regenerate the checked-in cross-compilation header"]
fn generate_header() {
    safer_ffi::headers::builder()
        .with_guard("EH2PDF_ENGINE_H")
        .to_file("eh2pdf_engine.h")
        .unwrap()
        .generate()
        .unwrap();
}

#[cfg(test)]
#[test]
fn allocation_limits_do_not_trigger_another_decoder() {
    use image::error::{LimitError, LimitErrorKind};
    for cause in [
        LimitErrorKind::DimensionError,
        LimitErrorKind::InsufficientMemory,
    ] {
        let mut error = [0u8; 128];
        let status = report(&mut 0u32, error.as_mut_slice().into(), || {
            Err(image::ImageError::Limits(LimitError::from_kind(cause)).into())
        });
        assert_eq!(status, -1);
    }
}

#[cfg(test)]
#[test]
fn file_paths_are_length_bounded_utf8() {
    assert_eq!(path_bytes("本.pdf".as_bytes()).unwrap(), "本.pdf");
    for invalid in [&b""[..], b"partial\0suffix", &[0xff]] {
        assert!(path_bytes(invalid).is_err());
    }
}
