use aes::cipher::{block_padding::NoPadding, BlockEncryptMut, KeyIvInit};
use aes::{Aes128, Aes256};
use cbc::Encryptor;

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
    use super::encrypt_pdf_cbc;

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
