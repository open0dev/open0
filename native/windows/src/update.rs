// SPDX-License-Identifier: Apache-2.0
//! Updates from GitHub releases of open0dev/open0.
//!
//! A Windows release is tagged `windows-v<version>`, is neither a draft nor a prerelease, has the
//! asset `Open0-Setup-<version>.exe`, and lists that file's SHA-256 in its notes. The installer is
//! downloaded over HTTPS from github.com only, checked against that SHA-256, and run silently.
//!
//! Trust: until the installer is code-signed, this rests on GitHub and TLS. The SHA-256 comes from
//! the same release, so it catches a damaged download, not a release someone else published.

use crate::wide::w;
use sha2::{Digest, Sha256};
use std::path::PathBuf;
use windows::core::{w as wl, PCWSTR};
use windows::Win32::Networking::WinHttp::*;

/// GitHub's largest page: Mac releases come often, and the newest Windows one must still be on it.
const RELEASES: &str = "https://api.github.com/repos/open0dev/open0/releases?per_page=100";
const MAX_INSTALLER: usize = 200 * 1024 * 1024;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Release {
    pub version: String,
    pub url: String,
    pub sha256: String,
}

/// "0.1.10" → (0, 1, 10). Anything else → None.
pub fn parse_version(v: &str) -> Option<(u32, u32, u32)> {
    let mut p = v.trim().split('.').map(|x| x.parse::<u32>().ok());
    let r = (p.next()??, p.next()??, p.next()??);
    p.next().is_none().then_some(r)
}

/// The newest Windows release in GitHub's release list, if it's newer than `current`.
pub fn pick(json: &str, current: &str) -> Option<Release> {
    let list: serde_json::Value = serde_json::from_str(json).ok()?;
    let now = parse_version(current)?;
    let mut best: Option<((u32, u32, u32), Release)> = None;
    for r in list.as_array()? {
        if r["draft"].as_bool() != Some(false) || r["prerelease"].as_bool() != Some(false) {
            continue;
        }
        let Some(version) = r["tag_name"].as_str().and_then(|t| t.strip_prefix("windows-v")) else { continue };
        let Some(v) = parse_version(version) else { continue };
        if v <= now || best.as_ref().is_some_and(|(b, _)| v <= *b) {
            continue;
        }
        let name = format!("Open0-Setup-{version}.exe");
        let Some(url) = r["assets"]
            .as_array()
            .and_then(|a| a.iter().find(|x| x["name"].as_str() == Some(name.as_str())))
            .and_then(|x| x["browser_download_url"].as_str())
        else {
            continue;
        };
        if !url.starts_with("https://github.com/open0dev/open0/releases/download/") {
            continue;
        }
        let Some(sha256) = sha_in_notes(r["body"].as_str().unwrap_or(""), &name) else { continue };
        best = Some((v, Release { version: version.into(), url: url.into(), sha256 }));
    }
    best.map(|(_, r)| r)
}

/// The 64-hex SHA-256 on a line that names the file, else the only one on a line that says SHA-256.
fn sha_in_notes(body: &str, file: &str) -> Option<String> {
    let hex = |line: &str| {
        line.split(|c: char| !c.is_ascii_hexdigit()).find(|t| t.len() == 64).map(|t| t.to_ascii_lowercase())
    };
    let lines: Vec<&str> = body.lines().collect();
    if let Some(h) = lines.iter().filter(|l| l.contains(file)).find_map(|l| hex(l)) {
        return Some(h);
    }
    let found: Vec<String> = lines
        .iter()
        .filter(|l| l.to_ascii_lowercase().contains("sha-256") || l.to_ascii_lowercase().contains("sha256"))
        .filter_map(|l| hex(l))
        .collect();
    (found.len() == 1).then(|| found[0].clone())
}

/// Asks GitHub for a newer release.
pub fn check() -> Result<Option<Release>, String> {
    let body = get(RELEASES, 4 * 1024 * 1024)?;
    Ok(pick(&String::from_utf8_lossy(&body), env!("CARGO_PKG_VERSION")))
}

/// Downloads and checks the installer; returns where it is.
pub fn download(r: &Release) -> Result<PathBuf, String> {
    let bytes = get(&r.url, MAX_INSTALLER)?;
    let got = Sha256::digest(&bytes).iter().map(|b| format!("{b:02x}")).collect::<String>();
    if got != r.sha256 {
        return Err("the download doesn't match the release's SHA-256".into());
    }
    let path = std::env::temp_dir().join(format!("Open0-Setup-{}.exe", r.version));
    std::fs::write(&path, &bytes).map_err(|e| format!("couldn't save the update: {e}"))?;
    Ok(path)
}

/// Starts the installer silently. It closes this app and starts the new one.
pub fn install(path: &std::path::Path) -> Result<(), String> {
    std::process::Command::new(path)
        .args(["/VERYSILENT", "/SUPPRESSMSGBOXES", "/NORESTART"])
        .spawn()
        .map(|_| ())
        .map_err(|e| format!("couldn't start the installer: {e}"))
}

struct Handle(*mut core::ffi::c_void);

impl Drop for Handle {
    fn drop(&mut self) {
        if !self.0.is_null() {
            unsafe {
                let _ = WinHttpCloseHandle(self.0);
            }
        }
    }
}

fn open(h: *mut core::ffi::c_void, what: &str) -> Result<Handle, String> {
    if h.is_null() {
        Err(format!("{what}: {}", windows::core::Error::from_win32()))
    } else {
        Ok(Handle(h))
    }
}

/// An HTTPS GET of at most `limit` bytes. Redirects (GitHub's download links) are followed;
/// WinHTTP never follows one from HTTPS to HTTP.
fn get(url: &str, limit: usize) -> Result<Vec<u8>, String> {
    let rest = url.strip_prefix("https://").ok_or("not an https link")?;
    let (host, path) = rest.split_at(rest.find('/').unwrap_or(rest.len()));
    let path = if path.is_empty() { "/" } else { path };
    let agent = w(&format!("Open0-Windows/{}", env!("CARGO_PKG_VERSION")));
    let (host, path) = (w(host), w(path));
    unsafe {
        let session = open(
            WinHttpOpen(agent.pcwstr(), WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY, PCWSTR::null(), PCWSTR::null(), 0),
            "WinHttpOpen",
        )?;
        let _ = WinHttpSetTimeouts(session.0, 15_000, 15_000, 30_000, 60_000);
        let connect = open(WinHttpConnect(session.0, host.pcwstr(), INTERNET_DEFAULT_HTTPS_PORT, 0), "connect")?;
        let request = open(
            WinHttpOpenRequest(
                connect.0,
                wl!("GET"),
                path.pcwstr(),
                PCWSTR::null(),
                PCWSTR::null(),
                std::ptr::null(),
                WINHTTP_FLAG_SECURE,
            ),
            "request",
        )?;
        let headers = w("Accept: application/vnd.github+json, application/octet-stream\r\n");
        WinHttpSendRequest(request.0, Some(&headers.with_nul()[..headers.with_nul().len() - 1]), None, 0, 0, 0)
            .map_err(|e| format!("send: {e}"))?;
        WinHttpReceiveResponse(request.0, std::ptr::null_mut()).map_err(|e| format!("response: {e}"))?;
        let mut status = 0u32;
        let mut size = 4u32;
        WinHttpQueryHeaders(
            request.0,
            WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER,
            PCWSTR::null(),
            Some((&mut status as *mut u32).cast()),
            &mut size,
            std::ptr::null_mut(),
        )
        .map_err(|e| format!("status: {e}"))?;
        if status != 200 {
            return Err(format!("GitHub answered {status}"));
        }
        let mut out = Vec::new();
        loop {
            let mut avail = 0u32;
            WinHttpQueryDataAvailable(request.0, &mut avail).map_err(|e| format!("read: {e}"))?;
            if avail == 0 {
                break;
            }
            let start = out.len();
            if start + avail as usize > limit {
                return Err("the download is too big".into());
            }
            out.resize(start + avail as usize, 0);
            let mut read = 0u32;
            WinHttpReadData(request.0, out[start..].as_mut_ptr().cast(), avail, &mut read)
                .map_err(|e| format!("read: {e}"))?;
            out.truncate(start + read as usize);
        }
        Ok(out)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const SHA: &str = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";

    fn release(tag: &str, draft: bool, pre: bool, body: &str) -> String {
        let v = tag.trim_start_matches("windows-v");
        format!(
            r#"{{"tag_name":"{tag}","draft":{draft},"prerelease":{pre},"body":{body:?},
               "assets":[{{"name":"Open0-Setup-{v}.exe","browser_download_url":"https://github.com/open0dev/open0/releases/download/{tag}/Open0-Setup-{v}.exe"}}]}}"#
        )
    }

    #[test]
    fn picks_the_newest_published_windows_release() {
        let notes = format!("SHA-256: {SHA}");
        let json = format!(
            "[{},{},{},{},{}]",
            release("windows-v0.3.0", false, true, &notes),
            release("windows-v0.2.0", true, false, &notes),
            release("windows-v0.1.2", false, false, &notes),
            release(
                "windows-v0.1.10",
                false,
                false,
                &format!("Open0-Setup-0.1.10.exe {SHA}\nother: {}", "b".repeat(64))
            ),
            release("v0.9.0", false, false, &notes),
        );
        let r = pick(&json, "0.1.0").unwrap();
        assert_eq!(r.version, "0.1.10");
        assert_eq!(r.sha256, SHA);
        assert!(pick(&json, "0.1.10").is_none());
    }

    #[test]
    fn skips_releases_without_a_clear_checksum() {
        let two = format!("SHA-256: {SHA}\nSHA-256: {}", "b".repeat(64));
        assert!(pick(&format!("[{}]", release("windows-v0.2.0", false, false, "no sum")), "0.1.0").is_none());
        assert!(pick(&format!("[{}]", release("windows-v0.2.0", false, false, &two)), "0.1.0").is_none());
    }

    #[test]
    fn versions() {
        assert_eq!(parse_version("0.1.10"), Some((0, 1, 10)));
        assert!(parse_version("0.1").is_none());
        assert!(parse_version("0.1.0-beta").is_none());
        assert!(parse_version("1.2.3.4").is_none());
    }
}
