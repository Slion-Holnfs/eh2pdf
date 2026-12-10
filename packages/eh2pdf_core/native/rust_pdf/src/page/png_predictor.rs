use std::io::{self, BufRead, Read};

/// Streams raw big-endian raster scanlines wrapped with adaptive PNG filter
/// bytes (ISO 32000-1 `/Predictor 15`), choosing the lowest-energy filter
/// (`None`, `Up`, `Sub`, `Average`, or `Paeth`) per scanline in O(row_bytes) RAM.
pub(crate) struct PngPredictor<R> {
    source: R,
    bpp: usize,
    row_bytes: usize,
    prev: Vec<u8>,
    curr: Vec<u8>,
    best: Vec<u8>,
    trial: Vec<u8>,
    pos: usize,
    eof: bool,
}

impl<R: Read> PngPredictor<R> {
    pub(crate) fn new(source: R, width: u32, components: u8, bits: u8) -> Self {
        let bpp = usize::from(components) * usize::from(bits / 8);
        let row_bytes = width as usize * bpp;
        Self {
            source,
            bpp,
            row_bytes,
            prev: vec![0; row_bytes],
            curr: vec![0; row_bytes],
            best: vec![0; row_bytes + 1],
            trial: vec![0; row_bytes],
            pos: row_bytes + 1,
            eof: false,
        }
    }

    fn read_row(&mut self) -> io::Result<bool> {
        let mut filled = 0;
        while filled < self.row_bytes {
            let n = self.source.read(&mut self.curr[filled..])?;
            if n == 0 {
                if filled == 0 {
                    self.eof = true;
                    return Ok(false);
                }
                return Err(io::Error::new(
                    io::ErrorKind::UnexpectedEof,
                    "truncated scanline in PNG predictor",
                ));
            }
            filled += n;
        }
        Ok(true)
    }

    fn filter_row(&mut self) {
        let bpp = self.bpp;
        let curr = &self.curr;
        let prev = &self.prev;

        // Filter 0: None.
        self.best[0] = 0;
        self.best[1..].copy_from_slice(curr);
        let mut best_score: usize = curr.iter().map(|&b| usize::from((b as i8).unsigned_abs())).sum();
        if best_score == 0 {
            return;
        }

        // Filter 2: Up (checked early so identical scanlines exit at score 0).
        let mut score = 0usize;
        for (out, (&c, &u)) in self.trial.iter_mut().zip(curr.iter().zip(prev.iter())) {
            let d = c.wrapping_sub(u);
            *out = d;
            score += usize::from((d as i8).unsigned_abs());
            if score >= best_score {
                break;
            }
        }
        if score < best_score {
            best_score = score;
            self.best[0] = 2;
            self.best[1..].copy_from_slice(&self.trial);
            if best_score == 0 {
                return;
            }
        }

        // Filter 1: Sub.
        score = 0;
        for i in 0..bpp {
            let d = curr[i];
            self.trial[i] = d;
            score += usize::from((d as i8).unsigned_abs());
        }
        if score < best_score {
            for (out, (&c, &left)) in self.trial[bpp..]
                .iter_mut()
                .zip(curr[bpp..].iter().zip(curr.iter()))
            {
                let d = c.wrapping_sub(left);
                *out = d;
                score += usize::from((d as i8).unsigned_abs());
                if score >= best_score {
                    break;
                }
            }
        }
        if score < best_score {
            best_score = score;
            self.best[0] = 1;
            self.best[1..].copy_from_slice(&self.trial);
            if best_score == 0 {
                return;
            }
        }

        // Filter 3: Average.
        score = 0;
        for i in 0..bpp {
            let d = curr[i].wrapping_sub(prev[i] >> 1);
            self.trial[i] = d;
            score += usize::from((d as i8).unsigned_abs());
        }
        if score < best_score {
            for i in bpp..self.row_bytes {
                let pred = ((u16::from(curr[i - bpp]) + u16::from(prev[i])) >> 1) as u8;
                let d = curr[i].wrapping_sub(pred);
                self.trial[i] = d;
                score += usize::from((d as i8).unsigned_abs());
                if score >= best_score {
                    break;
                }
            }
        }
        if score < best_score {
            best_score = score;
            self.best[0] = 3;
            self.best[1..].copy_from_slice(&self.trial);
            if best_score == 0 {
                return;
            }
        }

        // Filter 4: Paeth.
        score = 0;
        for i in 0..bpp {
            let d = curr[i].wrapping_sub(prev[i]);
            self.trial[i] = d;
            score += usize::from((d as i8).unsigned_abs());
        }
        if score < best_score {
            for i in bpp..self.row_bytes {
                let pred = paeth(curr[i - bpp], prev[i], prev[i - bpp]);
                let d = curr[i].wrapping_sub(pred);
                self.trial[i] = d;
                score += usize::from((d as i8).unsigned_abs());
                if score >= best_score {
                    break;
                }
            }
        }
        if score < best_score {
            self.best[0] = 4;
            self.best[1..].copy_from_slice(&self.trial);
        }
    }
}

#[inline]
fn paeth(a: u8, b: u8, c: u8) -> u8 {
    let a = i32::from(a);
    let b = i32::from(b);
    let c = i32::from(c);
    let p = a + b - c;
    let pa = (p - a).abs();
    let pb = (p - b).abs();
    let pc = (p - c).abs();
    if pa <= pb && pa <= pc {
        a as u8
    } else if pb <= pc {
        b as u8
    } else {
        c as u8
    }
}

impl<R: Read> BufRead for PngPredictor<R> {
    fn fill_buf(&mut self) -> io::Result<&[u8]> {
        if self.pos == self.best.len() {
            if self.eof || !self.read_row()? {
                return Ok(&[]);
            }
            self.filter_row();
            std::mem::swap(&mut self.prev, &mut self.curr);
            self.pos = 0;
        }
        Ok(&self.best[self.pos..])
    }

    fn consume(&mut self, amt: usize) {
        self.pos += amt;
    }
}

impl<R: Read> Read for PngPredictor<R> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let count = self.fill_buf()?.read(buf)?;
        self.consume(count);
        Ok(count)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn unfilter(filtered: &[u8], width: usize, height: usize, bpp: usize) -> Vec<u8> {
        let row_bytes = width * bpp;
        let stride = row_bytes + 1;
        assert_eq!(filtered.len(), height * stride);
        let mut out = Vec::with_capacity(height * row_bytes);
        let mut prev = vec![0u8; row_bytes];
        let mut curr = vec![0u8; row_bytes];
        for row in filtered.chunks_exact(stride) {
            let filter = row[0];
            let src = &row[1..];
            match filter {
                0 => curr.copy_from_slice(src),
                1 => {
                    for i in 0..row_bytes {
                        let left = if i < bpp { 0 } else { curr[i - bpp] };
                        curr[i] = src[i].wrapping_add(left);
                    }
                }
                2 => {
                    for i in 0..row_bytes {
                        curr[i] = src[i].wrapping_add(prev[i]);
                    }
                }
                3 => {
                    for i in 0..row_bytes {
                        let left = if i < bpp { 0 } else { curr[i - bpp] };
                        let avg = ((u16::from(left) + u16::from(prev[i])) >> 1) as u8;
                        curr[i] = src[i].wrapping_add(avg);
                    }
                }
                4 => {
                    for i in 0..row_bytes {
                        let left = if i < bpp { 0 } else { curr[i - bpp] };
                        let up_left = if i < bpp { 0 } else { prev[i - bpp] };
                        curr[i] = src[i].wrapping_add(paeth(left, prev[i], up_left));
                    }
                }
                other => panic!("unexpected PNG filter {other}"),
            }
            out.extend_from_slice(&curr);
            prev.copy_from_slice(&curr);
        }
        out
    }

    #[test]
    fn adaptive_png_predictor_round_trips_all_channel_and_depth_layouts() {
        for (components, bits) in [(1, 8), (3, 8), (4, 8), (1, 16), (3, 16), (4, 16)] {
            let bpp = usize::from(components) * usize::from(bits / 8);
            let (width, height) = (37usize, 29usize);
            let mut source = Vec::with_capacity(width * height * bpp);
            let mut state = 1234567u32;
            for y in 0..height {
                for x in 0..width {
                    for c in 0..bpp {
                        let val = match y % 5 {
                            0 => 0,
                            1 => (x * 3 + c * 17) as u8,
                            2 => ((x * 3 + c * 17) as u8).wrapping_add(1),
                            3 => ((x + y * 5 + c * 11) / 2) as u8,
                            _ => {
                                state = state.wrapping_mul(1664525).wrapping_add(1013904223);
                                ((x * 2 + y * 3 + c * 7) as u8).wrapping_add((state >> 29) as u8)
                            }
                        };
                        source.push(val);
                    }
                }
            }
            let mut reader = PngPredictor::new(source.as_slice(), width as u32, components, bits);
            let mut encoded = Vec::new();
            let mut buf = [0u8; 17];
            loop {
                let n = reader.read(&mut buf).unwrap();
                if n == 0 {
                    break;
                }
                encoded.extend_from_slice(&buf[..n]);
            }
            let recovered = unfilter(&encoded, width, height, bpp);
            assert_eq!(recovered, source, "failed for {components}ch {bits}bit");
        }
    }
}
