use crate::{cipher, page, raster, Result};
use safer_ffi::prelude::*;
use std::panic::{catch_unwind, UnwindSafe};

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
pub struct Offsets {
    pub image: u64,
    pub contents: u64,
    pub page: u64,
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
        Err(_) => (-1, "panic while processing PDF page".to_owned()),
    };
    let error = error.as_slice();
    if !error.is_empty() {
        let n = message.len().min(error.len() - 1);
        error[..n].copy_from_slice(&message.as_bytes()[..n]);
        error[n] = 0;
    }
    code
}

#[ffi_export]
fn engine_crc32(previous: u32, bytes: c_slice::Ref<'_, u8>) -> u32 {
    let mut hash = crc32fast::Hasher::new_with_initial(previous);
    hash.update(bytes.as_slice());
    hash.finalize()
}

#[ffi_export]
fn engine_probe_image(
    path: char_p::Ref<'_>,
    out: &mut ImageInfo,
    error: c_slice::Mut<'_, u8>,
) -> i32 {
    report(out, error, || raster::probe_image(path.to_str()))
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
fn engine_append_jpeg(
    input: char_p::Ref<'_>,
    output: char_p::Ref<'_>,
    page: &PageSpec,
    key: c_slice::Ref<'_, u8>,
    out: &mut Offsets,
    error: c_slice::Mut<'_, u8>,
) -> i32 {
    report(out, error, || {
        page::append_jpeg(input.to_str(), output.to_str(), page, key.as_slice())
    })
}

#[ffi_export]
fn engine_prepare_raster(
    input: char_p::Ref<'_>,
    fragment: char_p::Ref<'_>,
    page: &PageSpec,
    key: c_slice::Ref<'_, u8>,
    target: &Target,
    out: &mut Offsets,
    error: c_slice::Mut<'_, u8>,
) -> i32 {
    report(out, error, || {
        raster::prepare_raster(
            input.to_str(),
            fragment.to_str(),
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
    fragment: char_p::Ref<'_>,
    page: &PageSpec,
    key: c_slice::Ref<'_, u8>,
    target: &Target,
    out: &mut Offsets,
    error: c_slice::Mut<'_, u8>,
) -> i32 {
    report(out, error, || {
        raster::prepare_pixels(
            rgba.as_slice(),
            width,
            height,
            fragment.to_str(),
            page,
            key.as_slice(),
            target,
        )
    })
}

#[ffi_export]
fn engine_append_fragment(
    input: char_p::Ref<'_>,
    output: char_p::Ref<'_>,
    base: &mut u64,
    error: c_slice::Mut<'_, u8>,
) -> i32 {
    report(base, error, || {
        page::append_fragment(input.to_str(), output.to_str())
    })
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
