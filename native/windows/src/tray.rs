// SPDX-License-Identifier: Apache-2.0
//! The notification-area icon and its menu.

use crate::wide::w;
use windows::Win32::Foundation::{HWND, POINT};
use windows::Win32::UI::Shell::{
    Shell_NotifyIconW, NIF_ICON, NIF_MESSAGE, NIF_SHOWTIP, NIF_TIP, NIM_ADD, NIM_DELETE, NIM_MODIFY, NIM_SETVERSION,
    NOTIFYICONDATAW, NOTIFYICON_VERSION_4,
};
use windows::Win32::UI::WindowsAndMessaging::*;

pub const MENU_OPEN: u32 = 1001;
pub const MENU_SIGN_IN: u32 = 1002;
pub const MENU_QUIT: u32 = 1003;

fn data(hwnd: HWND, callback: u32, icon: HICON, tip: &str) -> NOTIFYICONDATAW {
    let mut d = NOTIFYICONDATAW {
        cbSize: std::mem::size_of::<NOTIFYICONDATAW>() as u32,
        hWnd: hwnd,
        uID: 1,
        uFlags: NIF_ICON | NIF_MESSAGE | NIF_TIP | NIF_SHOWTIP,
        uCallbackMessage: callback,
        hIcon: icon,
        ..Default::default()
    };
    let t = w(tip);
    for (dst, src) in d.szTip.iter_mut().zip(t.with_nul().iter().take(127)) {
        *dst = *src;
    }
    d
}

pub fn add(hwnd: HWND, callback: u32, icon: HICON, tip: &str) {
    let mut d = data(hwnd, callback, icon, tip);
    unsafe {
        let _ = Shell_NotifyIconW(NIM_ADD, &d);
        d.Anonymous.uVersion = NOTIFYICON_VERSION_4;
        let _ = Shell_NotifyIconW(NIM_SETVERSION, &d);
    }
}

pub fn update(hwnd: HWND, callback: u32, icon: HICON, tip: &str) {
    unsafe {
        let _ = Shell_NotifyIconW(NIM_MODIFY, &data(hwnd, callback, icon, tip));
    }
}

pub fn remove(hwnd: HWND) {
    let d = NOTIFYICONDATAW {
        cbSize: std::mem::size_of::<NOTIFYICONDATAW>() as u32,
        hWnd: hwnd,
        uID: 1,
        ..Default::default()
    };
    unsafe {
        let _ = Shell_NotifyIconW(NIM_DELETE, &d);
    }
}

/// Shows the menu at the pointer. The choice arrives as WM_COMMAND.
pub fn show_menu(hwnd: HWND, open_at_sign_in: bool) {
    unsafe {
        let Ok(menu) = CreatePopupMenu() else { return };
        let open = w("Open Open0");
        let sign_in = w("Open at sign-in");
        let quit = w("Quit Open0");
        let _ = AppendMenuW(menu, MF_STRING, MENU_OPEN as usize, open.pcwstr());
        let checked = if open_at_sign_in { MF_CHECKED } else { MF_UNCHECKED };
        let _ = AppendMenuW(menu, MF_STRING | checked, MENU_SIGN_IN as usize, sign_in.pcwstr());
        let _ = AppendMenuW(menu, MF_SEPARATOR, 0, None);
        let _ = AppendMenuW(menu, MF_STRING, MENU_QUIT as usize, quit.pcwstr());
        let _ = SetMenuDefaultItem(menu, MENU_OPEN, 0);
        let mut p = POINT::default();
        let _ = GetCursorPos(&mut p);
        // Needed so the menu closes when the user clicks elsewhere.
        let _ = SetForegroundWindow(hwnd);
        let _ = TrackPopupMenu(menu, TPM_RIGHTBUTTON, p.x, p.y, None, hwnd, None);
        let _ = DestroyMenu(menu);
    }
}
