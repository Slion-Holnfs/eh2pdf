#![forbid(unsafe_code)]

mod animation;
mod cbz;
mod cipher;
mod ffi;
mod jpeg;
mod lossless;
mod page;
mod png;
mod raster;
mod unpack;
mod vault;

type Error = Box<dyn std::error::Error>;
type Result<T> = std::result::Result<T, Error>;
