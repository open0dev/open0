// SPDX-License-Identifier: Apache-2.0
//! Seals the stored state with DPAPI for the signed-in user: another user, or the file copied
//! to another PC, can't open it. The Windows counterpart of the Mac's keychain item.

use open0_host::store::Vault;
use std::io;
use windows::Win32::Foundation::{LocalFree, HLOCAL};
use windows::Win32::Security::Cryptography::{
    CryptProtectData, CryptUnprotectData, CRYPTPROTECT_UI_FORBIDDEN, CRYPT_INTEGER_BLOB,
};

pub struct Dpapi;

/// Extra entropy, so other apps calling DPAPI for this user can't open it by accident.
const ENTROPY: &[u8] = b"porthole-v1-windows-host";

fn blob(data: &[u8]) -> CRYPT_INTEGER_BLOB {
    CRYPT_INTEGER_BLOB { cbData: data.len() as u32, pbData: data.as_ptr() as *mut u8 }
}

unsafe fn take(out: CRYPT_INTEGER_BLOB) -> Vec<u8> {
    let v = std::slice::from_raw_parts(out.pbData, out.cbData as usize).to_vec();
    let _ = LocalFree(Some(HLOCAL(out.pbData.cast())));
    v
}

impl Vault for Dpapi {
    fn seal(&self, plain: &[u8]) -> io::Result<Vec<u8>> {
        let (input, entropy) = (blob(plain), blob(ENTROPY));
        let mut out = CRYPT_INTEGER_BLOB::default();
        unsafe {
            CryptProtectData(
                &input,
                windows::core::w!("Open0"),
                Some(&entropy),
                None,
                None,
                CRYPTPROTECT_UI_FORBIDDEN,
                &mut out,
            )
            .map_err(io::Error::other)?;
            Ok(take(out))
        }
    }

    fn open(&self, sealed: &[u8]) -> io::Result<Vec<u8>> {
        let (input, entropy) = (blob(sealed), blob(ENTROPY));
        let mut out = CRYPT_INTEGER_BLOB::default();
        unsafe {
            CryptUnprotectData(&input, None, Some(&entropy), None, None, CRYPTPROTECT_UI_FORBIDDEN, &mut out)
                .map_err(io::Error::other)?;
            Ok(take(out))
        }
    }
}
