use fast_image_resize::{
    images::{Image, ImageRef},
    MulDiv, PixelType, ResizeOptions, Resizer,
};

use crate::{ffi::Target, Result};

const STRIP_BYTES: usize = 4 * 1024 * 1024;

struct Strips {
    pixel_type: PixelType,
    resizer: Resizer,
    scratch: Vec<u8>,
    options: ResizeOptions,
}

impl Strips {
    fn filter(
        &mut self,
        input: ImageRef<'_>,
        width: u32,
        height: u32,
        options: ResizeOptions,
    ) -> Result<&[u8]> {
        let len = width as usize * height as usize * self.pixel_type.size();
        self.scratch
            .try_reserve_exact(len.saturating_sub(self.scratch.len()))?;
        self.scratch.resize(len, 0);
        let mut output = Image::from_slice_u8(width, height, &mut self.scratch, self.pixel_type)?;
        self.resizer.resize(&input, &mut output, &options)?;
        Ok(&self.scratch)
    }

    // Each strip spans the whole filtered axis, so the library computes the
    // same coefficients and rounding even on fractional Box boundaries.
    fn height(&mut self, data: &mut Vec<u8>, width: u32, height: u32, dest: u32) -> Result<()> {
        if height == dest {
            return Ok(());
        }
        let size = self.pixel_type.size();
        let stride = width as usize * size;
        let columns = (STRIP_BYTES / (dest as usize * size)).max(1);
        for x in (0..width).step_by(columns) {
            let count = (width - x).min(columns as u32);
            let input = ImageRef::new(width, height, data, self.pixel_type)?;
            let options = self.options.crop(x.into(), 0., count.into(), height.into());
            let strip = self.filter(input, count, dest, options)?;
            let bytes = count as usize * size;
            let offset = x as usize * size;
            // Other columns still contain the original, full-height image.
            for (row, result) in data.chunks_exact_mut(stride).zip(strip.chunks_exact(bytes)) {
                row[offset..offset + bytes].copy_from_slice(result);
            }
        }
        data.truncate(dest as usize * stride);
        Ok(())
    }

    fn width(&mut self, data: &mut Vec<u8>, width: u32, height: u32, dest: u32) -> Result<()> {
        if width == dest {
            return Ok(());
        }
        let size = self.pixel_type.size();
        let src_stride = width as usize * size;
        let dst_stride = dest as usize * size;
        let rows = (STRIP_BYTES / dst_stride).max(1);
        for y in (0..height).step_by(rows) {
            let count = (height - y).min(rows as u32);
            let src = y as usize * src_stride;
            let dst = y as usize * dst_stride;
            let end = src + count as usize * src_stride;
            let input = ImageRef::new(width, count, &data[src..end], self.pixel_type)?;
            let strip = self.filter(input, dest, count, self.options)?;
            // Shorter rows end before the first unread strip.
            data[dst..dst + strip.len()].copy_from_slice(strip);
        }
        data.truncate(height as usize * dst_stride);
        Ok(())
    }
}

pub(super) fn resize(
    mut data: Vec<u8>,
    width: u32,
    height: u32,
    pixel_type: PixelType,
    target: &Target,
    options: ResizeOptions,
) -> Result<Vec<u8>> {
    target.validate_size()?;
    let source_len = (width as usize)
        .checked_mul(height as usize)
        .and_then(|pixels| pixels.checked_mul(pixel_type.size()));
    if source_len != Some(data.len()) || target.width > width || target.height > height {
        return Err("invalid source dimensions for PDF raster shrink".into());
    }
    // Every subsequent strip, stride and offset fits this source allocation,
    // including on 32-bit targets. Each positive row/column step is <= STRIP_BYTES.
    if (width, height) == (target.width, target.height) {
        return Ok(data);
    }
    let alpha = MulDiv::new();
    let use_alpha = options.mul_div_alpha && alpha.is_supported(pixel_type);
    if use_alpha {
        let mut source = Image::from_slice_u8(width, height, &mut data, pixel_type)?;
        alpha.multiply_alpha_inplace(&mut source)?;
    }
    let mut strips = Strips {
        pixel_type,
        resizer: Resizer::new(),
        scratch: Vec::new(),
        options: options.use_alpha(false),
    };
    // fast_image_resize rounds after each separable pass. Its byte kernels
    // run vertically first, while high-depth kernels run horizontally first.
    if matches!(
        pixel_type,
        PixelType::U8 | PixelType::U8x2 | PixelType::U8x3 | PixelType::U8x4
    ) {
        strips.height(&mut data, width, height, target.height)?;
        strips.width(&mut data, width, target.height, target.width)?;
    } else {
        strips.width(&mut data, width, height, target.width)?;
        strips.height(&mut data, target.width, height, target.height)?;
    }
    if use_alpha {
        let mut result = Image::from_slice_u8(target.width, target.height, &mut data, pixel_type)?;
        alpha.divide_alpha_inplace(&mut result)?;
    }
    Ok(data)
}

#[cfg(test)]
mod tests {
    use super::*;
    use fast_image_resize::{FilterType, ResizeAlg};

    fn compare(pixel_type: PixelType, has_alpha: bool, dims: (u32, u32, u32, u32)) {
        let (width, height, dw, dh) = dims;
        let len = width as usize * height as usize * pixel_type.size();
        let mut rng = 11u32;
        let mut random = || {
            rng = rng.wrapping_mul(1664525).wrapping_add(1013904223);
            (rng >> 24) as u8
        };
        let data: Vec<_> = if matches!(pixel_type, PixelType::F32x3 | PixelType::F32x4) {
            (0..len / 4)
                .flat_map(|_| (f32::from(random()) / 255.).to_ne_bytes())
                .collect()
        } else {
            (0..len).map(|_| random()).collect()
        };
        let options = ResizeOptions::new()
            .resize_alg(ResizeAlg::Convolution(FilterType::Box))
            .use_alpha(has_alpha);
        let mut expected = Image::new(dw, dh, pixel_type);
        let input = ImageRef::new(width, height, &data, pixel_type).unwrap();
        Resizer::new()
            .resize(&input, &mut expected, &options)
            .unwrap();
        let target = Target {
            width: dw,
            height: dh,
            quality: 95,
        };
        let result = resize(data, width, height, pixel_type, &target, options).unwrap();
        assert_eq!(result.len(), expected.buffer().len());
        assert_eq!(
            result
                .iter()
                .zip(expected.buffer())
                .position(|(a, b)| a != b),
            None,
            "{pixel_type:?}, alpha={has_alpha}, {dims:?}"
        );
    }

    #[test]
    fn matches_whole_frame_for_pdf_sample_types_and_box_boundaries() {
        use PixelType::*;
        for (pixel_type, alpha) in [
            (U8, false),
            (U8x2, true),
            (U8x3, false),
            (U8x4, false),
            (U8x4, true),
            (U16, false),
            (U16x2, true),
            (U16x3, false),
            (U16x4, false),
            (U16x4, true),
            (F32x3, false),
            (F32x4, true),
        ] {
            for dims in [
                (11, 9, 11, 9),
                (18, 29, 9, 29),
                (25, 17, 25, 2),
                (79, 71, 53, 44),
                (17, 39, 1, 1),
            ] {
                compare(pixel_type, alpha, dims);
            }
        }
    }

    #[test]
    fn matches_whole_frame_across_strips_with_partial_alpha() {
        compare(PixelType::U8x4, true, (1201, 1321, 1103, 1279));
        compare(PixelType::U16x4, true, (853, 769, 803, 727));
        compare(PixelType::F32x4, true, (607, 569, 563, 509));
    }

    #[test]
    fn invalid_layouts_are_rejected_before_strip_arithmetic() {
        for (width, height, dw, dh, bytes) in [
            (u32::MAX, u32::MAX, 1, 1, 16),
            (1, 1, 0, 1, 16),
            (1, 1, 2, 1, 16),
            (1, 1, 1, 1, 3),
        ] {
            let target = Target {
                width: dw,
                height: dh,
                quality: 95,
            };
            assert!(resize(
                vec![0; bytes],
                width,
                height,
                PixelType::F32x4,
                &target,
                ResizeOptions::new()
            )
            .is_err());
        }
    }
}
