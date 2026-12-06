// SPDX-License-Identifier: Apache-2.0
//! A small, safe wrapper over libtailcat's C ABI v1 (`vendor/tailcat/cmd/libtailcat/tailcat.h`).
//!
//! The library is loaded at run time: `libtailcat.dll` next to the exe on Windows,
//! `libtailcat.dylib`/`.so` elsewhere (for tests). Every call is synchronous and blocking,
//! and handles may be used from several threads: one reader and one writer per connection.
//! Closing a handle interrupts calls blocked on it.

use libloading::Library;
use serde::{Deserialize, Serialize};
use std::ffi::{c_char, c_void, CStr, CString};
use std::fmt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::OnceLock;

pub const ABI_VERSION: u32 = 1;

const TC_NO_CANCEL: u64 = 0;
const TC_TCP: i32 = 1;

pub const OK: i32 = 0;
pub const INVALID_ARGUMENT: i32 = 1;
pub const CLOSED: i32 = 2;
pub const TIMEOUT: i32 = 3;
pub const CANCELLED: i32 = 4;
pub const FAILURE: i32 = 5;
pub const EOF: i32 = 6;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Error {
    pub status: i32,
    pub message: String,
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "Tailcat error {}: {}", self.status, self.message)
    }
}

impl std::error::Error for Error {}

impl From<Error> for std::io::Error {
    fn from(e: Error) -> Self {
        let kind = match e.status {
            CLOSED | EOF => std::io::ErrorKind::BrokenPipe,
            TIMEOUT => std::io::ErrorKind::TimedOut,
            CANCELLED => std::io::ErrorKind::Interrupted,
            _ => std::io::ErrorKind::Other,
        };
        std::io::Error::new(kind, e)
    }
}

pub type Result<T> = std::result::Result<T, Error>;

type Handle = u64;
type ErrOut = *mut *mut c_char;

#[allow(non_snake_case)]
struct Api {
    abi_version: unsafe extern "C" fn() -> u32,
    free: unsafe extern "C" fn(*mut c_void),
    close: unsafe extern "C" fn(Handle, ErrOut) -> i32,
    client_new: unsafe extern "C" fn(*const c_char, *mut Handle, ErrOut) -> i32,
    client_dial: unsafe extern "C" fn(Handle, Handle, u16, i32, *mut Handle, ErrOut) -> i32,
    server_new: unsafe extern "C" fn(*const c_char, *mut Handle, ErrOut) -> i32,
    server_start: unsafe extern "C" fn(Handle, Handle, ErrOut) -> i32,
    server_listen: unsafe extern "C" fn(Handle, Handle, u16, i32, *mut Handle, ErrOut) -> i32,
    listener_accept: unsafe extern "C" fn(Handle, Handle, *mut Handle, ErrOut) -> i32,
    conn_read: unsafe extern "C" fn(Handle, Handle, *mut c_void, usize, *mut usize, ErrOut) -> i32,
    conn_write: unsafe extern "C" fn(Handle, Handle, *const c_void, usize, *mut usize, ErrOut) -> i32,
    conn_close_write: unsafe extern "C" fn(Handle, Handle, ErrOut) -> i32,
    info: unsafe extern "C" fn(Handle, Handle, *mut *mut c_char, ErrOut) -> i32,
    server_allow_client: unsafe extern "C" fn(Handle, Handle, *const c_char, ErrOut) -> i32,
    key_generate: unsafe extern "C" fn(*mut *mut c_char, ErrOut) -> i32,
    address_parse: unsafe extern "C" fn(*const c_char, *mut *mut c_char, ErrOut) -> i32,
    // Keeps the functions above valid. The Go runtime inside is never unloaded.
    _lib: Library,
}

static API: OnceLock<std::result::Result<Api, String>> = OnceLock::new();

/// Where the library is looked for when `load` gets no path: next to the executable.
pub fn default_path() -> PathBuf {
    let name = if cfg!(windows) {
        "libtailcat.dll"
    } else if cfg!(target_os = "macos") {
        "libtailcat.dylib"
    } else {
        "libtailcat.so"
    };
    std::env::current_exe().ok().and_then(|p| p.parent().map(|d| d.join(name))).unwrap_or_else(|| name.into())
}

/// Loads the library once for the life of the process. Later calls return the same result.
pub fn load(path: Option<&Path>) -> std::result::Result<(), String> {
    let path = path.map(Path::to_path_buf).unwrap_or_else(default_path);
    API.get_or_init(|| unsafe { open(&path) }).as_ref().map(|_| ()).map_err(Clone::clone)
}

unsafe fn open(path: &Path) -> std::result::Result<Api, String> {
    let lib = Library::new(path).map_err(|e| format!("Couldn't load {}: {e}", path.display()))?;
    macro_rules! sym {
        ($name:literal) => {
            *lib.get(concat!($name, "\0").as_bytes()).map_err(|e| format!("{}: {e}", $name))?
        };
    }
    let api = Api {
        abi_version: sym!("tc_abi_version"),
        free: sym!("tc_free"),
        close: sym!("tc_close"),
        client_new: sym!("tc_client_new"),
        client_dial: sym!("tc_client_dial"),
        server_new: sym!("tc_server_new"),
        server_start: sym!("tc_server_start"),
        server_listen: sym!("tc_server_listen"),
        listener_accept: sym!("tc_listener_accept"),
        conn_read: sym!("tc_conn_read"),
        conn_write: sym!("tc_conn_write"),
        conn_close_write: sym!("tc_conn_close_write"),
        info: sym!("tc_info"),
        server_allow_client: sym!("tc_server_allow_client"),
        key_generate: sym!("tc_key_generate"),
        address_parse: sym!("tc_address_parse"),
        _lib: lib,
    };
    let v = (api.abi_version)();
    if v != ABI_VERSION {
        return Err(format!("libtailcat ABI {v}, expected {ABI_VERSION}"));
    }
    Ok(api)
}

fn api() -> Result<&'static Api> {
    match API.get() {
        Some(Ok(a)) => Ok(a),
        Some(Err(e)) => Err(Error { status: FAILURE, message: e.clone() }),
        None => Err(Error { status: FAILURE, message: "libtailcat isn't loaded".into() }),
    }
}

/// Runs one C call with an error slot and turns its status into a `Result`.
unsafe fn call(a: &Api, f: impl FnOnce(ErrOut) -> i32) -> Result<()> {
    let mut err: *mut c_char = std::ptr::null_mut();
    let status = f(&mut err);
    let message = take_string(a, err).unwrap_or_default();
    if status == OK {
        Ok(())
    } else {
        Err(Error { status, message })
    }
}

/// Copies a library-allocated string and frees it with `tc_free`.
unsafe fn take_string(a: &Api, p: *mut c_char) -> Option<String> {
    if p.is_null() {
        return None;
    }
    let s = CStr::from_ptr(p).to_string_lossy().into_owned();
    (a.free)(p.cast());
    Some(s)
}

fn cstring(s: &str) -> Result<CString> {
    CString::new(s).map_err(|_| Error { status: INVALID_ARGUMENT, message: "NUL in string".into() })
}

/// A resource handle, closed once (on `close` or drop).
struct Owned {
    handle: Handle,
    closed: AtomicBool,
}

impl Owned {
    fn new(handle: Handle) -> Self {
        Self { handle, closed: AtomicBool::new(false) }
    }

    fn close(&self) {
        if !self.closed.swap(true, Ordering::SeqCst) {
            if let Ok(a) = api() {
                unsafe {
                    let _ = call(a, |e| (a.close)(self.handle, e));
                }
            }
        }
    }
}

impl Drop for Owned {
    fn drop(&mut self) {
        self.close();
    }
}

/// `tc_key_generate`. Keys are secrets: never log them.
#[derive(Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct Keys {
    pub private_key: String,
    pub public_key: String,
    pub preshared_key: String,
}

impl fmt::Debug for Keys {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "Keys {{ public_key: {} }}", self.public_key)
    }
}

pub fn generate_keys() -> Result<Keys> {
    let a = api()?;
    let mut out: *mut c_char = std::ptr::null_mut();
    let json = unsafe {
        call(a, |e| (a.key_generate)(&mut out, e))?;
        take_string(a, out).unwrap_or_default()
    };
    serde_json::from_str(&json).map_err(|e| Error { status: FAILURE, message: e.to_string() })
}

/// `tc_address_parse`: the parts of an address, such as its relay `region_id`.
pub fn parse_address(address: &str) -> Result<serde_json::Value> {
    let a = api()?;
    let c = cstring(address)?;
    let mut out: *mut c_char = std::ptr::null_mut();
    let json = unsafe {
        call(a, |e| (a.address_parse)(c.as_ptr(), &mut out, e))?;
        take_string(a, out).unwrap_or_default()
    };
    serde_json::from_str(&json).map_err(|e| Error { status: FAILURE, message: e.to_string() })
}

/// What `tc_server_new` takes. `None` means a throwaway identity and relay discovery.
#[derive(Clone, Default, Serialize)]
pub struct ServerConfig {
    #[serde(rename = "key", skip_serializing_if = "Option::is_none")]
    pub private_key: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub preshared_key: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub region_id: Option<i64>,
    /// "nodekey:…". Tailcat lets everyone in when this is empty, so a host that wants
    /// only paired devices must never pass an empty list.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub allowed_clients: Option<Vec<String>>,
}

impl fmt::Debug for ServerConfig {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            f,
            "ServerConfig {{ region_id: {:?}, allowed: {:?} }}",
            self.region_id,
            self.allowed_clients.as_ref().map(Vec::len)
        )
    }
}

/// A Tailcat server: one identity, reachable at a (secret) address once started.
pub struct Server(Owned);

impl Server {
    pub fn new(config: &ServerConfig) -> Result<Self> {
        let a = api()?;
        let json = cstring(&serde_json::to_string(config).expect("JSON"))?;
        let mut h: Handle = 0;
        unsafe { call(a, |e| (a.server_new)(json.as_ptr(), &mut h, e))? };
        Ok(Self(Owned::new(h)))
    }

    pub fn listen(&self, port: u16) -> Result<Listener> {
        let a = api()?;
        let mut h: Handle = 0;
        unsafe { call(a, |e| (a.server_listen)(self.0.handle, TC_NO_CANCEL, port, TC_TCP, &mut h, e))? };
        Ok(Listener(Owned::new(h)))
    }

    /// Registers with the relay. Blocks until done.
    pub fn start(&self) -> Result<()> {
        let a = api()?;
        unsafe { call(a, |e| (a.server_start)(self.0.handle, TC_NO_CANCEL, e)) }
    }

    /// The address clients dial. Secret: treat like a password.
    pub fn address(&self) -> Result<String> {
        let info = info(self.0.handle)?;
        info.get("address")
            .and_then(|v| v.as_str())
            .map(str::to_owned)
            .ok_or_else(|| Error { status: FAILURE, message: "no address in server info".into() })
    }

    /// Adds a device key to the allowlist. There is no way to take one off: restart instead.
    pub fn allow(&self, public_key: &str) -> Result<()> {
        let a = api()?;
        let k = cstring(public_key)?;
        unsafe { call(a, |e| (a.server_allow_client)(self.0.handle, TC_NO_CANCEL, k.as_ptr(), e)) }
    }

    /// Closes the server, its listeners and every connection it accepted.
    pub fn close(&self) {
        self.0.close();
    }
}

fn info(handle: Handle) -> Result<serde_json::Value> {
    let a = api()?;
    let mut out: *mut c_char = std::ptr::null_mut();
    let json = unsafe {
        call(a, |e| (a.info)(handle, TC_NO_CANCEL, &mut out, e))?;
        take_string(a, out).unwrap_or_default()
    };
    serde_json::from_str(&json).map_err(|e| Error { status: FAILURE, message: e.to_string() })
}

/// A Tailcat client: dials one server address. The host doesn't need it; tests do.
pub struct Client(Owned);

impl Client {
    /// `private_key` sets the identity the server's allowlist sees; `None` makes a throwaway one.
    pub fn new(address: &str, private_key: Option<&str>) -> Result<Self> {
        let a = api()?;
        let mut config = serde_json::json!({ "address": address });
        if let Some(k) = private_key {
            config["key"] = k.into();
        }
        let json = cstring(&config.to_string())?;
        let mut h: Handle = 0;
        unsafe { call(a, |e| (a.client_new)(json.as_ptr(), &mut h, e))? };
        Ok(Self(Owned::new(h)))
    }

    pub fn dial(&self, port: u16) -> Result<Conn> {
        let a = api()?;
        let mut h: Handle = 0;
        unsafe { call(a, |e| (a.client_dial)(self.0.handle, TC_NO_CANCEL, port, TC_TCP, &mut h, e))? };
        Ok(Conn(Owned::new(h)))
    }

    pub fn close(&self) {
        self.0.close();
    }
}

pub struct Listener(Owned);

impl Listener {
    /// Blocks until a peer on the allowlist connects, or the listener or server closes.
    pub fn accept(&self) -> Result<Conn> {
        let a = api()?;
        let mut h: Handle = 0;
        unsafe { call(a, |e| (a.listener_accept)(self.0.handle, TC_NO_CANCEL, &mut h, e))? };
        Ok(Conn(Owned::new(h)))
    }

    pub fn close(&self) {
        self.0.close();
    }
}

/// A TCP stream. Share it (`Arc<Conn>`) between one reading and one writing thread.
pub struct Conn(Owned);

impl Conn {
    /// Bytes read; 0 at end of stream.
    pub fn read(&self, buf: &mut [u8]) -> Result<usize> {
        let a = api()?;
        let mut n = 0usize;
        let r = unsafe {
            call(a, |e| (a.conn_read)(self.0.handle, TC_NO_CANCEL, buf.as_mut_ptr().cast(), buf.len(), &mut n, e))
        };
        match r {
            Ok(()) => Ok(n),
            Err(e) if e.status == EOF => Ok(n),
            // Bytes before an error still count; the error comes back on the next read.
            Err(_) if n > 0 => Ok(n),
            Err(e) => Err(e),
        }
    }

    pub fn write_all(&self, mut data: &[u8]) -> Result<()> {
        let a = api()?;
        while !data.is_empty() {
            let mut n = 0usize;
            unsafe {
                call(a, |e| (a.conn_write)(self.0.handle, TC_NO_CANCEL, data.as_ptr().cast(), data.len(), &mut n, e))?
            };
            data = &data[n.min(data.len())..];
        }
        Ok(())
    }

    /// Ends the stream the polite way: the peer reads end of stream instead of waiting for a timeout.
    pub fn close_write(&self) -> Result<()> {
        let a = api()?;
        unsafe { call(a, |e| (a.conn_close_write)(self.0.handle, TC_NO_CANCEL, e)) }
    }

    /// Interrupts a blocked read or write on another thread.
    pub fn close(&self) {
        self.0.close();
    }
}

impl std::io::Read for &Conn {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        Ok(Conn::read(self, buf)?)
    }
}

impl std::io::Write for &Conn {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        self.write_all(buf)?;
        Ok(buf.len())
    }
    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn config_json_uses_c_api_names() {
        let c = ServerConfig {
            private_key: Some("privkey:x".into()),
            preshared_key: Some("psk".into()),
            region_id: Some(3),
            allowed_clients: Some(vec!["nodekey:a".into()]),
        };
        let v: serde_json::Value = serde_json::to_value(&c).unwrap();
        assert_eq!(v["key"], "privkey:x");
        assert_eq!(v["preshared_key"], "psk");
        assert_eq!(v["region_id"], 3);
        assert_eq!(v["allowed_clients"][0], "nodekey:a");
        assert_eq!(serde_json::to_string(&ServerConfig::default()).unwrap(), "{}");
        assert!(!format!("{c:?}").contains("privkey"));
    }

    #[test]
    fn calls_fail_cleanly_without_the_library() {
        if API.get().is_none() {
            assert!(generate_keys().is_err());
        }
    }
}
