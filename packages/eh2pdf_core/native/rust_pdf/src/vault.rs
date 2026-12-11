use aes_gcm::{aead::AeadInOut, Aes256Gcm, KeyInit, Nonce, Tag};
use safer_ffi::prelude::*;
use std::panic::{catch_unwind, UnwindSafe};
use zeroize::{Zeroize, Zeroizing};

const KEY: usize = 32;
const NONCE: usize = 12;
const TAG: usize = 16;

#[derive_ReprC]
#[repr(opaque)]
pub struct VaultBuffer {
    bytes: Zeroizing<Vec<u8>>,
}

impl VaultBuffer {
    fn apply(&mut self, operation: impl FnOnce(&mut [u8]) -> Result<(), ()> + UnwindSafe) -> i32 {
        // The closure owns the allocation. Unwinding drops and erases it;
        // the handle remains valid and contains an empty buffer in that case.
        let mut bytes = std::mem::take(&mut self.bytes);
        match catch_unwind(move || {
            let result = operation(&mut bytes);
            if result.is_err() {
                bytes.as_mut_slice().zeroize();
            }
            (bytes, result)
        }) {
            Ok((bytes, result)) => {
                self.bytes = bytes;
                if result.is_ok() {
                    0
                } else {
                    -1
                }
            }
            Err(_) => -1,
        }
    }
}

// Rust owns the entire record, including the key and plaintext. Both an
// explicit Dart close and an isolate's native finalizer run the same Drop.
#[ffi_export]
fn engine_vault_new(size: usize) -> Option<repr_c::Box<VaultBuffer>> {
    if size < KEY + NONCE + TAG {
        return None;
    }
    let mut bytes = Vec::new();
    bytes.try_reserve_exact(size).ok()?;
    bytes.resize(size, 0);
    Some(
        Box::new(VaultBuffer {
            bytes: Zeroizing::new(bytes),
        })
        .into(),
    )
}

#[ffi_export]
fn engine_vault_bytes(buffer: &mut VaultBuffer) -> c_slice::Mut<'_, u8> {
    buffer.bytes.as_mut_slice().into()
}

#[ffi_export]
fn engine_vault_free(buffer: repr_c::Box<VaultBuffer>) {
    drop(buffer);
}

fn crypt(bytes: &mut [u8], aad_len: usize, encrypt: u8) -> Result<(), ()> {
    let (key, rest) = bytes.split_at_mut_checked(KEY).ok_or(())?;
    let (aad, sealed) = rest.split_at_mut_checked(aad_len).ok_or(())?;
    let (nonce, payload) = sealed.split_first_chunk_mut::<NONCE>().ok_or(())?;
    let (body, tag) = payload.split_last_chunk_mut::<TAG>().ok_or(())?;
    let cipher = Aes256Gcm::new_from_slice(key).map_err(|_| ())?;
    key.zeroize();
    let nonce = Nonce::from(*nonce);
    match encrypt {
        1 => {
            let auth = cipher
                .encrypt_inout_detached(&nonce, aad, body.into())
                .map_err(|_| ())?;
            tag.copy_from_slice(&auth);
            Ok(())
        }
        0 => cipher
            .decrypt_inout_detached(&nonce, aad, body.into(), &Tag::from(*tag))
            .map_err(|_| ()),
        _ => Err(()),
    }
}

#[ffi_export]
fn engine_vault_crypt(buffer: &mut VaultBuffer, aad_len: usize, encrypt: u8) -> i32 {
    buffer.apply(|bytes| crypt(bytes, aad_len, encrypt))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_panic_drops_the_owned_allocation_and_leaves_an_empty_handle() {
        let mut record = engine_vault_new(KEY + NONCE + TAG).unwrap();
        let original = record.bytes.as_ptr();
        assert_eq!(
            record.apply(|bytes| {
                bytes.fill(42);
                Ok(())
            }),
            0
        );
        assert_eq!(record.bytes.as_ptr(), original);
        assert_eq!(record.apply(|_| panic!("simulated failure")), -1);
        assert!(record.bytes.is_empty());
        assert_eq!(engine_vault_crypt(&mut record, 0, 0), -1);
    }

    #[test]
    fn nist_gcm_vector_and_failed_open() {
        // NIST GCM, AES-256 with an all-zero key, IV and plaintext block.
        let mut record = engine_vault_new(KEY + NONCE + 16 + TAG).unwrap();
        assert_eq!(engine_vault_crypt(&mut record, 0, 1), 0);
        let expected = [
            0xce, 0xa7, 0x40, 0x3d, 0x4d, 0x60, 0x6b, 0x6e, 0x07, 0x4e, 0xc5, 0xd3, 0xba, 0xf3,
            0x9d, 0x18, 0xd0, 0xd1, 0xc8, 0xa7, 0x99, 0x99, 0x6b, 0xf0, 0x26, 0x5b, 0x98, 0xb5,
            0xd4, 0x8a, 0xb9, 0x19,
        ];
        assert_eq!(&record.bytes[KEY + NONCE..], &expected);
        assert_eq!(engine_vault_crypt(&mut record, 0, 0), 0);
        assert_eq!(&record.bytes[KEY + NONCE..KEY + NONCE + 16], &[0; 16]);
        record.bytes[KEY + NONCE..].copy_from_slice(&expected);
        *record.bytes.last_mut().unwrap() ^= 1;
        assert_eq!(engine_vault_crypt(&mut record, 0, 0), -1);
        assert!(record.bytes.iter().all(|byte| *byte == 0));
    }

    #[test]
    fn malformed_record_lengths_and_operations_fail_closed() {
        let minimum = KEY + NONCE + TAG;
        assert!(engine_vault_new(minimum - 1).is_none());
        assert!(engine_vault_new(usize::MAX).is_none());
        for (aad_len, encrypt) in [(1, 1), (usize::MAX, 0), (0, 2)] {
            let mut record = engine_vault_new(minimum).unwrap();
            record.bytes.fill(123);
            assert_eq!(engine_vault_crypt(&mut record, aad_len, encrypt), -1);
            assert!(record.bytes.iter().all(|byte| *byte == 0));
        }
    }
}
