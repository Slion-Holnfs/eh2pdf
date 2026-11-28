use aes::cipher::{block_padding::NoPadding, BlockEncryptMut, KeyIvInit};
use aes::{Aes128, Aes256};
use cbc::Encryptor;
use sha2::{Digest, Sha256, Sha384, Sha512};
use zeroize::Zeroizing;

/// ISO 32000-2 algorithm 2.B, for the revision 6 user and owner entries.
pub(crate) fn password_hash_r6(
    password: &[u8],
    salt: &[u8],
    user_value: &[u8],
    output: &mut [u8],
) -> Result<(), &'static str> {
    if !(1..=127).contains(&password.len())
        || salt.len() != 8
        || !matches!(user_value.len(), 0 | 48)
        || output.len() != 32
    {
        return Err("invalid PDF password hash parameters");
    }
    let mut key = Zeroizing::new([0u8; 64]);
    let mut key_len = 32;
    key[..key_len].copy_from_slice(
        &Sha256::new()
            .chain_update(password)
            .chain_update(salt)
            .chain_update(user_value)
            .finalize(),
    );
    // Size once for the largest digest. At most 15,296 bytes for any password.
    let mut work = Zeroizing::new(vec![
        0u8;
        (password.len() + key.len() + user_value.len()) * 64
    ]);
    let mut round = 0u16;
    loop {
        let key_end = password.len() + key_len;
        let unit = key_end + user_value.len();
        let block = &mut work[..unit * 64];
        block[..password.len()].copy_from_slice(password);
        block[password.len()..key_end].copy_from_slice(&key[..key_len]);
        block[key_end..unit].copy_from_slice(user_value);
        let mut filled = unit;
        while filled < block.len() {
            block.copy_within(..filled, filled);
            filled *= 2;
        }
        encrypt_pdf_cbc(&key[..16], &key[16..32], block)?;
        // 256 is 1 modulo 3, so summing the bytes gives the required
        // unsigned big-endian 128-bit integer modulo 3.
        let selector: u16 = block[..16].iter().map(|&byte| u16::from(byte)).sum();
        key_len = match selector % 3 {
            0 => store_digest(&mut key, &Sha256::digest(&*block)),
            1 => store_digest(&mut key, &Sha384::digest(&*block)),
            _ => store_digest(&mut key, &Sha512::digest(&*block)),
        };
        round += 1;
        if round >= 64 && u16::from(block[block.len() - 1]) <= round - 32 {
            output.copy_from_slice(&key[..32]);
            return Ok(());
        }
    }
}

fn store_digest(key: &mut [u8; 64], digest: &[u8]) -> usize {
    key[..digest.len()].copy_from_slice(digest);
    digest.len()
}

/// AES-CBC for PDF revision 6. The PDF layer supplies the salt/IV and pads
/// streams. Algorithm 2.B and wrapped file keys are already block aligned.
pub(crate) fn encrypt_pdf_cbc(key: &[u8], iv: &[u8], data: &mut [u8]) -> Result<(), &'static str> {
    let len = data.len();
    if iv.len() != 16 || !len.is_multiple_of(16) {
        return Err("invalid PDF AES block or IV length");
    }
    match key.len() {
        16 => Encryptor::<Aes128>::new_from_slices(key, iv)
            .map_err(|_| "invalid AES-128 key")?
            .encrypt_padded_mut::<NoPadding>(data, len),
        32 => Encryptor::<Aes256>::new_from_slices(key, iv)
            .map_err(|_| "invalid AES-256 key")?
            .encrypt_padded_mut::<NoPadding>(data, len),
        _ => return Err("invalid PDF AES key length"),
    }
    .map(|_| ())
    .map_err(|_| "unaligned PDF payload")
}

#[cfg(test)]
mod tests {
    use super::{encrypt_pdf_cbc, password_hash_r6};

    #[test]
    fn invalid_hash_buffers_leave_output_untouched() {
        for (password, salt, user, size) in [
            (0, 8, 0, 32),
            (128, 8, 0, 32),
            (1, 7, 0, 32),
            (1, 8, 49, 32),
            (1, 8, 48, 31),
        ] {
            let mut out = vec![0xa7; size];
            assert!(
                password_hash_r6(&vec![0; password], &vec![0; salt], &vec![0; user], &mut out)
                    .is_err()
            );
            assert_eq!(out, vec![0xa7; size]);
        }
    }

    #[test]
    fn nist_sp800_38a_aes256_cbc() {
        let key = [
            0x60, 0x3d, 0xeb, 0x10, 0x15, 0xca, 0x71, 0xbe, 0x2b, 0x73, 0xae, 0xf0, 0x85, 0x7d,
            0x77, 0x81, 0x1f, 0x35, 0x2c, 0x07, 0x3b, 0x61, 0x08, 0xd7, 0x2d, 0x98, 0x10, 0xa3,
            0x09, 0x14, 0xdf, 0xf4,
        ];
        let iv = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15];
        let mut block = [
            0x6b, 0xc1, 0xbe, 0xe2, 0x2e, 0x40, 0x9f, 0x96, 0xe9, 0x3d, 0x7e, 0x11, 0x73, 0x93,
            0x17, 0x2a,
        ];
        encrypt_pdf_cbc(&key, &iv, &mut block).unwrap();
        assert_eq!(
            block,
            [
                0xf5, 0x8c, 0x4c, 0x04, 0xd6, 0xe5, 0xf1, 0xba, 0x77, 0x9e, 0xab, 0xfb, 0x5f, 0x7b,
                0xfb, 0xd6
            ]
        );
        assert!(encrypt_pdf_cbc(&key, &iv[..12], &mut block).is_err());
        assert!(encrypt_pdf_cbc(&key, &iv, &mut block[..15]).is_err());
    }
}
