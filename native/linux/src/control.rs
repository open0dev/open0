// SPDX-License-Identifier: Apache-2.0
//! The control socket between `open0` (the CLI) and `open0d` (the service): one JSON object per
//! line each way. Only the user the service runs as may connect: the socket is 0600 in a 0700
//! folder, and each peer's uid is checked.
//!
//! Most requests get one reply. `pair` and `help` keep the connection: the service sends the link,
//! then the device's request (`prompt`), the CLI answers, and the service says how it ended.
//! Closing the connection cancels the pairing, and ends a help.

use serde::{Deserialize, Serialize};
use std::io::{self, BufRead, BufReader, Read, Write};
use std::os::unix::fs::{DirBuilderExt, MetadataExt, PermissionsExt};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "cmd", rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum Request {
    Status,
    Devices,
    /// By name (any case) or ID.
    Remove {
        device: String,
    },
    Terminal {
        device: String,
        on: bool,
    },
    /// Adds a trusted device. `terminal`: whether it may open a terminal.
    Pair {
        terminal: bool,
    },
    /// One-time help: a shell for someone helping, until the help ends.
    Help,
    /// Answers the device's request during `pair` or `help`.
    Answer {
        allow: bool,
    },
    /// Ends the help in progress.
    EndHelp,
    Config {
        auto_revoke_days: Option<u32>,
        name: Option<String>,
    },
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DeviceLine {
    pub id: String,
    pub name: String,
    pub kind: String,
    /// Unix seconds.
    pub last_used: u64,
    pub connected: bool,
    pub terminal: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Status {
    pub host_name: String,
    pub user: String,
    pub version: String,
    pub devices: usize,
    /// "Ann's iPhone: terminal (connect)", one per open session.
    pub sessions: Vec<String>,
    pub listening: bool,
    pub helper: Option<String>,
    pub pairing: bool,
    pub auto_revoke_days: u32,
    /// What the administrator's policy turns off, in words.
    pub policy: Vec<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "reply", rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum Reply {
    Status(Status),
    Devices {
        devices: Vec<DeviceLine>,
    },
    Done {
        message: String,
    },
    Error {
        message: String,
    },
    /// The pairing link (secret until used) and how long it lasts.
    Link {
        url: String,
        seconds: u64,
    },
    /// A device used the link. Answer with `Request::Answer`.
    Prompt {
        name: String,
        code: String,
    },
    Paired {
        name: String,
    },
    Declined {
        name: String,
    },
    /// The link expired, or was used without a request this service could answer.
    Expired,
    HelpStarted {
        name: String,
    },
    SessionOpened {
        name: String,
    },
    SessionClosed {
        name: String,
    },
    HelpEnded,
}

/// One end of the socket, reading and writing lines.
pub struct Conn {
    reader: BufReader<UnixStream>,
    writer: UnixStream,
}

impl Conn {
    pub fn new(stream: UnixStream) -> io::Result<Conn> {
        Ok(Conn { writer: stream.try_clone()?, reader: BufReader::new(stream) })
    }

    pub fn send<T: Serialize>(&mut self, msg: &T) -> io::Result<()> {
        let mut line = serde_json::to_vec(msg).map_err(io::Error::other)?;
        line.push(b'\n');
        self.writer.write_all(&line)
    }

    /// The next message, or `None` when the other end closed.
    pub fn recv<T: for<'de> Deserialize<'de>>(&mut self) -> io::Result<Option<T>> {
        let mut line = String::new();
        // A request is small: a line longer than this is someone else's protocol.
        if (&mut self.reader).take(64 * 1024).read_line(&mut line)? == 0 {
            return Ok(None);
        }
        serde_json::from_str(&line).map(Some).map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))
    }

    pub fn stream(&self) -> &UnixStream {
        &self.writer
    }
}

fn uid() -> u32 {
    unsafe { libc::geteuid() }
}

/// Where the service puts its socket: `$XDG_RUNTIME_DIR/open0`, else `/tmp/open0-<uid>`.
pub fn service_dir() -> PathBuf {
    candidates().into_iter().next().expect("always one")
}

/// Where the CLI looks, in order. A service started at boot may have no `XDG_RUNTIME_DIR`
/// while the CLI in a login shell has one, so both places are tried.
pub fn candidates() -> Vec<PathBuf> {
    let mut out = Vec::new();
    if let Some(d) = std::env::var_os("XDG_RUNTIME_DIR").map(PathBuf::from).filter(|p| p.is_absolute()) {
        out.push(d.join("open0"));
    }
    out.push(PathBuf::from(format!("/tmp/open0-{}", uid())));
    out
}

pub const SOCKET: &str = "control.sock";

/// Makes `dir` 0700 for this user, or refuses one someone else made or can write to.
fn private_dir(dir: &Path) -> io::Result<()> {
    match std::fs::DirBuilder::new().mode(0o700).create(dir) {
        Ok(()) => {}
        Err(e) if e.kind() == io::ErrorKind::AlreadyExists => {}
        Err(e) => return Err(e),
    }
    let m = std::fs::symlink_metadata(dir)?;
    if !m.is_dir() || m.uid() != uid() {
        return Err(io::Error::other(format!("{} isn't a folder of this user's: move it aside", dir.display())));
    }
    if m.permissions().mode() & 0o077 != 0 {
        std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))?;
    }
    Ok(())
}

/// Binds the service's socket in `dir`. Fails if a service already answers there.
pub fn bind(dir: &Path) -> io::Result<UnixListener> {
    private_dir(dir)?;
    let path = dir.join(SOCKET);
    if UnixStream::connect(&path).is_ok() {
        return Err(io::Error::new(
            io::ErrorKind::AddrInUse,
            format!("Open0 is already running for this user ({})", path.display()),
        ));
    }
    let _ = std::fs::remove_file(&path);
    let listener = UnixListener::bind(&path)?;
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600))?;
    Ok(listener)
}

/// The uid of the process at the other end.
pub fn peer_uid(stream: &UnixStream) -> io::Result<u32> {
    use std::os::fd::AsRawFd;
    let fd = stream.as_raw_fd();
    #[cfg(any(target_os = "linux", target_os = "android"))]
    {
        let mut cred: libc::ucred = unsafe { std::mem::zeroed() };
        let mut len = std::mem::size_of::<libc::ucred>() as libc::socklen_t;
        let r = unsafe {
            libc::getsockopt(fd, libc::SOL_SOCKET, libc::SO_PEERCRED, &mut cred as *mut _ as *mut _, &mut len)
        };
        if r != 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(cred.uid)
    }
    #[cfg(not(any(target_os = "linux", target_os = "android")))]
    {
        let (mut uid, mut gid) = (0, 0);
        if unsafe { libc::getpeereid(fd, &mut uid, &mut gid) } != 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(uid)
    }
}

/// Whether the peer is this user. Root is let in too: it can read everything anyway.
pub fn peer_allowed(stream: &UnixStream) -> bool {
    peer_uid(stream).is_ok_and(|u| u == uid() || u == 0)
}

/// Connects to the service, trying each place it may be (or `dir` when given).
pub fn connect(dir: Option<&Path>) -> io::Result<Conn> {
    let places = match dir {
        Some(d) => vec![d.to_path_buf()],
        None => candidates(),
    };
    let mut last = None;
    for d in places {
        match UnixStream::connect(d.join(SOCKET)) {
            Ok(s) => return Conn::new(s),
            Err(e) => last = Some(e),
        }
    }
    Err(last.unwrap_or_else(|| io::ErrorKind::NotFound.into()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn messages_read_as_documented() {
        let r: Request = serde_json::from_str(r#"{"cmd":"terminal","device":"Ann","on":false}"#).unwrap();
        assert_eq!(r, Request::Terminal { device: "Ann".into(), on: false });
        let r: Request = serde_json::from_str(r#"{"cmd":"config","autoRevokeDays":7,"name":null}"#).unwrap();
        assert_eq!(r, Request::Config { auto_revoke_days: Some(7), name: None });
        assert_eq!(serde_json::to_string(&Request::EndHelp).unwrap(), r#"{"cmd":"endHelp"}"#);
        let s = serde_json::to_string(&Reply::Prompt { name: "A".into(), code: "1234".into() }).unwrap();
        assert_eq!(s, r#"{"reply":"prompt","name":"A","code":"1234"}"#);
        let s = serde_json::to_string(&Reply::HelpStarted { name: "A".into() }).unwrap();
        assert_eq!(s, r#"{"reply":"helpStarted","name":"A"}"#);
    }

    #[test]
    fn the_socket_is_private_and_single() {
        let dir = std::env::temp_dir().join(format!("o0c-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let listener = bind(&dir).unwrap();
        let mode = |p: &Path| std::fs::metadata(p).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode(&dir), 0o700);
        assert_eq!(mode(&dir.join(SOCKET)), 0o600);
        assert_eq!(bind(&dir).err().map(|e| e.kind()), Some(io::ErrorKind::AddrInUse));

        let client = connect(Some(&dir)).unwrap();
        let (server, _) = listener.accept().unwrap();
        assert!(peer_allowed(&server));
        assert_eq!(peer_uid(client.stream()).unwrap(), uid());

        // A stale socket (no service behind it) is replaced.
        drop((listener, server, client));
        bind(&dir).unwrap();
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
