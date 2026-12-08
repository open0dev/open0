// SPDX-License-Identifier: Apache-2.0
//! Shells kept by key (`device:<id>`), the engine's `Terminals`. A port of the Mac's
//! `TerminalShell` plus `HostServer`'s shell table:
//!
//! - A shell lives on while its device is away. Its output keeps being read into a bounded
//!   history, sent as `terminalReplay` when the device comes back, followed by two resizes
//!   (rows − 1, then rows) so full-screen programs redraw.
//! - While a session is attached, output goes straight to it. Sending blocks while the client
//!   is slow, so the reader stops reading and the program slows down: nothing is dropped.
//! - A shell ends when it exits (`terminalExit`), when `end` is called (device removed, help
//!   ended), or after `Limits::unattended` with nobody attached.

use crate::pty::{Pty, ShellCommand};
use open0_host::{Out, Terminal, Terminals};
use open0_proto::{MessageType, TerminalExit, TerminalSize};
use std::collections::{HashMap, VecDeque};
use std::io::{self, Read};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, Weak};
use std::thread;
use std::time::{Duration, Instant};

#[derive(Clone, Copy, Debug)]
pub struct Limits {
    /// Shells open at once, over all devices.
    pub max_shells: usize,
    /// Bytes of output kept for re-attach.
    pub history: usize,
    /// A shell nobody has been attached to for this long ends.
    pub unattended: Duration,
    /// Between SIGHUP and SIGKILL when a shell is ended.
    pub hang_up_grace: Duration,
}

impl Default for Limits {
    fn default() -> Self {
        Limits {
            max_shells: 8,
            history: 256 * 1024,
            unattended: Duration::from_secs(24 * 3600),
            hang_up_grace: Duration::from_secs(2),
        }
    }
}

#[derive(Default)]
struct ShellState {
    history: VecDeque<u8>,
    /// The attached session: (attach id, where output goes).
    attached: Option<(u64, Out)>,
    /// Set when the program has ended, until a session has been told.
    ended: Option<i32>,
    detached_at: Option<Instant>,
}

struct Shell {
    pty: Pty,
    state: Mutex<ShellState>,
}

impl Shell {
    fn lock(&self) -> MutexGuard<'_, ShellState> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }
}

struct Inner {
    command: ShellCommand,
    limits: Limits,
    shells: Mutex<HashMap<String, Arc<Shell>>>,
    next_attach: AtomicU64,
}

impl Inner {
    fn table(&self) -> MutexGuard<'_, HashMap<String, Arc<Shell>>> {
        self.shells.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// Takes `key` out of the table if it still maps to this shell.
    fn forget(&self, key: &str, shell: &Arc<Shell>) {
        let mut t = self.table();
        if t.get(key).is_some_and(|s| Arc::ptr_eq(s, shell)) {
            t.remove(key);
        }
    }
}

pub struct Shells {
    inner: Arc<Inner>,
}

fn exit_message(code: i32) -> Vec<u8> {
    serde_json::to_vec(&TerminalExit { code }).unwrap_or_default()
}

fn dims(size: TerminalSize) -> (u16, u16) {
    let s = size.clamped();
    (s.cols as u16, s.rows as u16)
}

impl Shells {
    pub fn new(command: ShellCommand, limits: Limits) -> Shells {
        let inner = Arc::new(Inner { command, limits, shells: Mutex::default(), next_attach: AtomicU64::new(1) });
        let weak = Arc::downgrade(&inner);
        thread::spawn(move || sweep(weak));
        Shells { inner }
    }

    /// Keys of the shells running now.
    pub fn keys(&self) -> Vec<String> {
        let mut keys: Vec<String> = self.inner.table().keys().cloned().collect();
        keys.sort();
        keys
    }

    fn spawn(&self, key: &str, size: TerminalSize, out: Out, id: u64) -> io::Result<Arc<Shell>> {
        let (cols, rows) = dims(size);
        let (pty, reader) = Pty::spawn(&self.inner.command, cols, rows)?;
        let shell =
            Arc::new(Shell { pty, state: Mutex::new(ShellState { attached: Some((id, out)), ..Default::default() }) });
        let done = Arc::new(AtomicBool::new(false));
        {
            let (shell, done, history) = (shell.clone(), done.clone(), self.inner.limits.history);
            thread::spawn(move || read_output(shell, reader, history, done));
        }
        {
            let (shell, weak, key) = (shell.clone(), Arc::downgrade(&self.inner), key.to_string());
            thread::spawn(move || wait_for_exit(shell, weak, key, done));
        }
        Ok(shell)
    }
}

/// Copies output into the history and to the attached session, until the PTY closes.
fn read_output(shell: Arc<Shell>, mut reader: std::fs::File, history: usize, done: Arc<AtomicBool>) {
    let mut buf = vec![0u8; 16 * 1024];
    loop {
        let n = match reader.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => n,
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(_) => break, // EIO on Linux once the last process on the PTY is gone
        };
        let chunk = buf[..n].to_vec();
        let target = {
            let mut st = shell.lock();
            st.history.extend(&chunk);
            let extra = st.history.len().saturating_sub(history);
            st.history.drain(..extra);
            st.attached.clone()
        };
        // Outside the lock: this blocks while the client is slow.
        if let Some((id, out)) = target {
            if !out(MessageType::TerminalData, chunk) {
                let mut st = shell.lock();
                if st.attached.as_ref().is_some_and(|(a, _)| *a == id) {
                    st.attached = None;
                    st.detached_at = Some(Instant::now());
                }
            }
        }
    }
    done.store(true, Ordering::SeqCst);
}

/// When the program ends: tells the attached session, or keeps the code for the next one.
fn wait_for_exit(shell: Arc<Shell>, inner: Weak<Inner>, key: String, reader_done: Arc<AtomicBool>) {
    let code = shell.pty.wait();
    // Let the last output through first. Background jobs may hold the PTY open, so not forever.
    let deadline = Instant::now() + Duration::from_millis(300);
    while !reader_done.load(Ordering::SeqCst) && Instant::now() < deadline {
        thread::sleep(Duration::from_millis(10));
    }
    let attached = {
        let mut st = shell.lock();
        st.ended = Some(code);
        st.attached.take()
    };
    if let Some((_, out)) = attached {
        out(MessageType::TerminalExit, exit_message(code));
        if let Some(inner) = inner.upgrade() {
            inner.forget(&key, &shell);
        }
    }
    // Whatever the shell left running in its group goes with it, as when a terminal closes.
    shell.pty.hang_up(inner.upgrade().map(|i| i.limits.hang_up_grace).unwrap_or(Duration::from_secs(2)));
}

/// Ends shells nobody has come back to.
fn sweep(inner: Weak<Inner>) {
    loop {
        let every = match inner.upgrade() {
            Some(i) => i.limits.unattended.min(Duration::from_secs(60)).max(Duration::from_millis(50)),
            None => return,
        };
        thread::sleep(every);
        let Some(inner) = inner.upgrade() else { return };
        let stale: Vec<(String, Arc<Shell>)> = {
            let mut t = inner.table();
            let keys: Vec<String> = t
                .iter()
                .filter(|(_, s)| {
                    let st = s.lock();
                    st.attached.is_none() && st.detached_at.is_some_and(|d| d.elapsed() >= inner.limits.unattended)
                })
                .map(|(k, _)| k.clone())
                .collect();
            keys.into_iter().filter_map(|k| t.remove(&k).map(|s| (k, s))).collect()
        };
        for (key, shell) in stale {
            eprintln!("open0: ended the shell for {key}: nobody came back for it");
            shell.pty.hang_up(inner.limits.hang_up_grace);
        }
    }
}

impl Terminals for Shells {
    fn attach(&self, key: &str, size: TerminalSize, out: Out) -> io::Result<Box<dyn Terminal>> {
        let id = self.inner.next_attach.fetch_add(1, Ordering::SeqCst);
        let existing = self.inner.table().get(key).cloned();
        let shell = match existing {
            Some(shell) => {
                let mut st = shell.lock();
                if !st.history.is_empty() {
                    out(MessageType::TerminalReplay, st.history.make_contiguous().to_vec());
                }
                if let Some(code) = st.ended {
                    // It ended while the device was away: show how, then it is gone.
                    out(MessageType::TerminalExit, exit_message(code));
                    drop(st);
                    self.inner.forget(key, &shell);
                    return Ok(Box::new(Handle { shell, id, detached: AtomicBool::new(true) }));
                }
                // A newer attach replaces an older one (its session is closing anyway).
                st.attached = Some((id, out));
                st.detached_at = None;
                drop(st);
                // Full-screen programs redraw on a size change.
                let (cols, rows) = dims(size);
                let _ = shell.pty.resize(cols, rows.saturating_sub(1).max(4));
                let _ = shell.pty.resize(cols, rows);
                shell
            }
            None => {
                let mut t = self.inner.table();
                if t.len() >= self.inner.limits.max_shells {
                    return Err(io::Error::other("Too many shells are open on this computer."));
                }
                let shell = self.spawn(key, size, out, id)?;
                t.insert(key.to_string(), shell.clone());
                shell
            }
        };
        Ok(Box::new(Handle { shell, id, detached: AtomicBool::new(false) }))
    }

    fn end(&self, key: &str) {
        let shell = self.inner.table().remove(key);
        if let Some(shell) = shell {
            shell.pty.hang_up(self.inner.limits.hang_up_grace);
        }
    }

    fn end_all(&self) {
        let all: Vec<Arc<Shell>> = self.inner.table().drain().map(|(_, s)| s).collect();
        for shell in all {
            shell.pty.hang_up(self.inner.limits.hang_up_grace);
        }
    }
}

struct Handle {
    shell: Arc<Shell>,
    id: u64,
    detached: AtomicBool,
}

impl Terminal for Handle {
    fn write(&self, data: &[u8]) {
        if !self.detached.load(Ordering::SeqCst) && !self.shell.pty.has_exited() {
            let _ = self.shell.pty.write(data);
        }
    }

    fn resize(&self, size: TerminalSize) {
        if !self.detached.load(Ordering::SeqCst) {
            let (cols, rows) = dims(size);
            let _ = self.shell.pty.resize(cols, rows);
        }
    }

    fn detach(&self) {
        if self.detached.swap(true, Ordering::SeqCst) {
            return;
        }
        let mut st = self.shell.lock();
        if st.attached.as_ref().is_some_and(|(a, _)| *a == self.id) {
            st.attached = None;
            st.detached_at = Some(Instant::now());
        }
    }
}

impl Drop for Handle {
    fn drop(&mut self) {
        self.detach();
    }
}
