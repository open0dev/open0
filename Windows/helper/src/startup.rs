// SPDX-License-Identifier: Apache-2.0
//! "Open at sign-in": a value under the current user's Run key. No admin rights needed.

use crate::wide::w;
use windows::core::w as wl;
use windows::Win32::Foundation::ERROR_SUCCESS;
use windows::Win32::System::Registry::{
    RegCloseKey, RegCreateKeyExW, RegDeleteKeyValueW, RegGetValueW, RegSetValueExW, HKEY, HKEY_CURRENT_USER,
    KEY_SET_VALUE, REG_OPTION_NON_VOLATILE, REG_SZ, RRF_RT_REG_SZ,
};

const RUN: windows::core::PCWSTR = wl!("Software\\Microsoft\\Windows\\CurrentVersion\\Run");
const NAME: windows::core::PCWSTR = wl!("Open0");

/// The command line Windows runs at sign-in: this exe, started hidden in the tray.
fn command() -> String {
    let exe = std::env::current_exe().map(|p| p.display().to_string()).unwrap_or_default();
    format!("\"{exe}\" --background")
}

pub fn is_enabled() -> bool {
    let mut size = 0u32;
    unsafe { RegGetValueW(HKEY_CURRENT_USER, RUN, NAME, RRF_RT_REG_SZ, None, None, Some(&mut size)) == ERROR_SUCCESS }
}

pub fn set_enabled(on: bool) -> windows::core::Result<()> {
    unsafe {
        if !on {
            let r = RegDeleteKeyValueW(HKEY_CURRENT_USER, RUN, NAME);
            return if r == ERROR_SUCCESS || r.0 == 2 { Ok(()) } else { Err(r.into()) };
            // 2: not there
        }
        let mut key = HKEY::default();
        RegCreateKeyExW(
            HKEY_CURRENT_USER,
            RUN,
            None,
            None,
            REG_OPTION_NON_VOLATILE,
            KEY_SET_VALUE,
            None,
            &mut key,
            None,
        )
        .ok()?;
        let value = w(&command());
        let bytes = std::slice::from_raw_parts(value.with_nul().as_ptr().cast::<u8>(), value.with_nul().len() * 2);
        let r = RegSetValueExW(key, NAME, None, REG_SZ, Some(bytes));
        let _ = RegCloseKey(key);
        r.ok()
    }
}
