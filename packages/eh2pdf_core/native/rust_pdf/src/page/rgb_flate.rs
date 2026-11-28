use std::io::{self, Read};

use simd_adler32::Adler32;

// After horizontal prediction, neighboring RGB pixels with the same chroma
// often produce three identical differences. RFC 1951 can represent the
// entire triplet with a length-three match to its previous occurrence.
// Other pixels remain ordinary literals. Both paths preserve every byte.
pub(crate) struct RgbFlate<'a> {
    pixels: &'a [[u8; 3]],
    position: usize,
    previous: [usize; 256],
    checksum: Option<u32>,
    bits: u64,
    bit_count: u32,
    bytes: Vec<u8>,
    consumed: usize,
}

impl<'a> RgbFlate<'a> {
    pub(crate) fn new(samples: &'a [u8]) -> io::Result<Self> {
        let (pixels, remainder) = samples.as_chunks::<3>();
        if !remainder.is_empty() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "incomplete RGB pixel",
            ));
        }
        let mut adler = Adler32::new();
        adler.write(samples);
        let mut stream = Self {
            pixels,
            position: 1, // zero denotes a difference value never seen before
            previous: [0; 256],
            checksum: Some(adler.finish()),
            bits: 0,
            bit_count: 0,
            bytes: Vec::with_capacity(16 * 1024),
            consumed: 0,
        };
        stream.header();
        Ok(stream)
    }

    fn put(&mut self, bits: u32, count: u32) {
        self.bits |= u64::from(bits) << self.bit_count;
        self.bit_count += count;
        if self.bit_count >= 32 {
            self.bytes
                .extend_from_slice(&(self.bits as u32).to_le_bytes());
            self.bits >>= 32;
            self.bit_count -= 32;
        }
    }

    fn header(&mut self) {
        self.bytes.extend_from_slice(&[0x78, 0x01]); // zlib, 32 KiB history
        self.put(5, 3); // final block, dynamic Huffman codes
        self.put(1, 5); // 258 literal/length symbols
        self.put(29, 5); // 30 distance symbols
        self.put(14, 4); // 18 code-length symbols in RFC 1951 order
        for symbol in [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1] {
            self.put(
                match symbol {
                    1 | 4 | 5 => 2,
                    9 | 10 => 3,
                    _ => 0,
                },
                3,
            );
        }
        // Encode the two complete canonical trees. Symbol 257 (length 3)
        // gets the one-bit code 0. Literals 0..254 use nine bits, while 255
        // and the end-of-block use ten. Distances 0..1 use four, 2..29 five.
        for _ in 0..255 {
            self.put(0b011, 3);
        } // code length 9
        self.put(0b111, 3); // 10
        self.put(0b111, 3); // 10
        self.put(0, 2); // 1
        self.put(0b10, 2); // 4
        self.put(0b10, 2); // 4
        for _ in 2..30 {
            self.put(0b01, 2);
        } // 5
    }

    fn pixel(&mut self, pixel: [u8; 3]) {
        let pos = self.position;
        self.position += 3;
        if pixel[0] == pixel[1] && pixel[1] == pixel[2] {
            let previous = std::mem::replace(&mut self.previous[usize::from(pixel[0])], pos);
            let distance = pos - previous;
            if previous != 0 && distance <= 32768 {
                // Triplets begin at least three bytes apart, so their distance
                // codes are in 2..=29. The first bit is the length-three code.
                let value = (distance - 1) as u32;
                let extra = value.ilog2() - 1;
                let symbol = (value >> extra) + 2 * extra;
                let huffman = (symbol + 2).reverse_bits() >> 27;
                let suffix = value & ((1 << extra) - 1);
                self.put((huffman << 1) | (suffix << 6), 6 + extra);
                return;
            }
        }
        for sample in pixel {
            if sample == 255 {
                self.put(0b01_1111_1111, 10);
            } else {
                self.put((256 + u32::from(sample)).reverse_bits() >> 23, 9);
            }
        }
    }

    fn refill(&mut self) {
        self.bytes.clear();
        self.consumed = 0;
        let count = self.pixels.len().min(4096);
        let (next, rest) = self.pixels.split_at(count);
        self.pixels = rest;
        for &pixel in next {
            self.pixel(pixel);
        }
        if rest.is_empty() {
            if let Some(checksum) = self.checksum.take() {
                self.put(1023, 10); // end-of-block
                let n = self.bit_count.div_ceil(8) as usize;
                self.bytes.extend_from_slice(&self.bits.to_le_bytes()[..n]);
                self.bytes.extend_from_slice(&checksum.to_be_bytes());
            }
        }
    }
}

impl Read for RgbFlate<'_> {
    fn read(&mut self, output: &mut [u8]) -> io::Result<usize> {
        if !output.is_empty() && self.consumed == self.bytes.len() {
            self.refill();
        }
        let n = (&self.bytes[self.consumed..]).read(output)?;
        self.consumed += n;
        Ok(n)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use flate2::read::ZlibDecoder;

    #[test]
    fn independent_decoder_recovers_literals_matches_and_window_boundaries() {
        fn round_trip(input: &[u8], chunk: usize) {
            let mut stream = RgbFlate::new(input).unwrap();
            let mut encoded = Vec::new();
            let mut out = vec![0; chunk];
            loop {
                assert_eq!(stream.read(&mut []).unwrap(), 0);
                let n = stream.read(&mut out).unwrap();
                if n == 0 {
                    break;
                }
                encoded.extend_from_slice(&out[..n]);
            }
            let mut decoded = Vec::new();
            ZlibDecoder::new(&encoded[..])
                .read_to_end(&mut decoded)
                .unwrap();
            assert_eq!(decoded, input);
        }

        round_trip(&[], 1);
        let mut input = (0..=255).flat_map(|v| [v, !v, v]).collect::<Vec<_>>();
        input.extend((0..=255).flat_map(|v| [v; 3]));
        input.extend((0..=255).rev().flat_map(|v| [v; 3]));
        // Include adjacent triples and reference distances on each side of
        // a power of two, then the last valid and first expired triplet.
        for gap in (1..=14)
            .flat_map(|n| [(1 << n) / 3, (1 << n) / 3 + 1])
            .chain([10922, 10923])
        {
            input.extend([71; 3]);
            for _ in 1..gap {
                input.extend([1, 2, 3]);
            }
            input.extend([71; 3]);
        }
        round_trip(&input, 1);
        round_trip(&input, 65536);
        assert!(RgbFlate::new(&[1, 2]).is_err());
    }
}
