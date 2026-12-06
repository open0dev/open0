// SPDX-License-Identifier: Apache-2.0
//! UTF-16 strings for Win32.

use windows::core::PCWSTR;

/// A NUL-terminated UTF-16 copy. Keep it alive while the pointer is used.
pub struct Wide(Vec<u16>);

impl Wide {
    pub fn new(s: &str) -> Self {
        Wide(s.encode_utf16().chain(std::iter::once(0)).collect())
    }
    pub fn pcwstr(&self) -> PCWSTR {
        PCWSTR(self.0.as_ptr())
    }
    pub fn with_nul(&self) -> &[u16] {
        &self.0
    }
}

pub fn w(s: &str) -> Wide {
    Wide::new(s)
}
