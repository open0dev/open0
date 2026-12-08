// SPDX-License-Identifier: Apache-2.0
//! A short log at %APPDATA%\Open0\helper.log. The app has no console, so a start that fails
//! before its window appears would otherwise leave nothing to go on.

use std::fs::{File, OpenOptions};
use std::io::Write;
use std::path::PathBuf;
use std::sync::{Mutex, OnceLock};
use std::time::{SystemTime, UNIX_EPOCH};

static FILE: OnceLock<Option<Mutex<File>>> = OnceLock::new();

pub fn path() -> PathBuf {
    crate::app::data_dir().join("helper.log")
}

fn file() -> Option<&'static Mutex<File>> {
    FILE.get_or_init(|| {
        let p = path();
        std::fs::create_dir_all(p.parent()?).ok()?;
        // Keep it small: start over past 1 MB.
        if std::fs::metadata(&p).map(|m| m.len() > 1 << 20).unwrap_or(false) {
            let _ = std::fs::remove_file(&p);
        }
        OpenOptions::new().create(true).append(true).open(&p).ok().map(Mutex::new)
    })
    .as_ref()
}

/// One line, after the time in seconds since 1970 (UTC).
pub fn line(text: &str) {
    if let Some(f) = file() {
        let t = SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0);
        let mut f = f.lock().unwrap_or_else(|e| e.into_inner());
        let _ = writeln!(f, "{t} {text}");
        let _ = f.flush();
    }
}

/// Points stderr at the log. Go's runtime inside libtailcat.dll writes a fatal error there and then
/// ends the process, which would otherwise leave no trace at all.
pub fn capture_stderr() {
    use std::os::windows::io::AsRawHandle;
    use windows::Win32::Foundation::HANDLE;
    use windows::Win32::System::Console::{SetStdHandle, STD_ERROR_HANDLE};
    if let Some(f) = file() {
        let h = f.lock().unwrap_or_else(|e| e.into_inner()).as_raw_handle();
        // The file lives as long as the process, so the handle stays valid.
        unsafe {
            let _ = SetStdHandle(STD_ERROR_HANDLE, HANDLE(h));
        }
    }
}
