// SPDX-License-Identifier: Apache-2.0
//! One program on a new pseudo-terminal.

use std::ffi::CStr;
use std::fs::File;
use std::io::{self, Write};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::os::unix::process::{CommandExt, ExitStatusExt};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

/// The user this service runs as, from the account database (not `$SHELL` or `$HOME`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Account {
    pub name: String,
    pub uid: u32,
    pub home: PathBuf,
    pub shell: PathBuf,
}

impl Account {
    pub fn current() -> io::Result<Account> {
        let uid = unsafe { libc::geteuid() };
        let mut pw: libc::passwd = unsafe { std::mem::zeroed() };
        let mut found: *mut libc::passwd = std::ptr::null_mut();
        let mut buf = vec![0 as libc::c_char; 1 << 16];
        let rc = unsafe { libc::getpwuid_r(uid, &mut pw, buf.as_mut_ptr(), buf.len(), &mut found) };
        if rc != 0 || found.is_null() {
            return Err(io::Error::other(format!("no account entry for uid {uid}")));
        }
        let text = |p: *const libc::c_char| {
            if p.is_null() {
                String::new()
            } else {
                unsafe { CStr::from_ptr(p) }.to_string_lossy().into_owned()
            }
        };
        let shell = PathBuf::from(text(pw.pw_shell));
        let shell = if shell.is_absolute() && shell.exists() { shell } else { PathBuf::from("/bin/sh") };
        let home = PathBuf::from(text(pw.pw_dir));
        Ok(Account { name: text(pw.pw_name), uid, home, shell })
    }
}

/// What a terminal runs and how.
#[derive(Clone, Debug)]
pub struct ShellCommand {
    pub program: PathBuf,
    pub args: Vec<String>,
    /// argv[0] is "-bash" (for example), so the shell reads its login files.
    pub login: bool,
    pub cwd: PathBuf,
    /// The whole environment: nothing else is passed on.
    pub env: Vec<(String, String)>,
}

const DEFAULT_PATH: &str = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";

impl ShellCommand {
    /// The account's login shell in its home directory, with the environment the Mac host gives
    /// a shell: nothing from this service's own environment except what a user session needs.
    pub fn login_shell(account: &Account) -> ShellCommand {
        let mut env: Vec<(String, String)> = vec![
            ("HOME".into(), account.home.to_string_lossy().into_owned()),
            ("USER".into(), account.name.clone()),
            ("LOGNAME".into(), account.name.clone()),
            ("SHELL".into(), account.shell.to_string_lossy().into_owned()),
            ("TERM".into(), "xterm-256color".into()),
            ("COLORTERM".into(), "truecolor".into()),
            ("TERM_PROGRAM".into(), "Open0".into()),
            ("PATH".into(), DEFAULT_PATH.into()),
            ("LANG".into(), system_lang()),
        ];
        // So `systemctl --user` and desktop tools work, as in a login session.
        for key in ["XDG_RUNTIME_DIR", "DBUS_SESSION_BUS_ADDRESS"] {
            if let Some(v) = std::env::var_os(key).and_then(|v| v.into_string().ok()).filter(|v| !v.is_empty()) {
                env.push((key.into(), v));
            }
        }
        ShellCommand { program: account.shell.clone(), args: Vec::new(), login: true, cwd: account.home.clone(), env }
    }
}

/// `LANG` of this service if it has one, else the system's, else `C.UTF-8`.
fn system_lang() -> String {
    if let Some(v) = std::env::var("LANG").ok().filter(|v| !v.is_empty()) {
        return v;
    }
    ["/etc/locale.conf", "/etc/default/locale"]
        .iter()
        .filter_map(|p| std::fs::read_to_string(p).ok())
        .find_map(|text| lang_from(&text))
        .unwrap_or_else(|| "C.UTF-8".into())
}

pub(crate) fn lang_from(text: &str) -> Option<String> {
    text.lines().find_map(|l| {
        let v = l.trim().strip_prefix("LANG=")?.trim().trim_matches('"').trim_matches('\'');
        (!v.is_empty() && v.chars().all(|c| c.is_ascii_alphanumeric() || "_.-@".contains(c))).then(|| v.to_string())
    })
}

/// A running program on a pseudo-terminal. Read its output from the reader `spawn` returns.
pub struct Pty {
    master: File,
    pid: i32,
    child: Mutex<Option<Child>>,
    exited: Arc<AtomicBool>,
}

fn last_error() -> io::Error {
    io::Error::last_os_error()
}

fn set_cloexec(fd: RawFd) -> io::Result<()> {
    let flags = unsafe { libc::fcntl(fd, libc::F_GETFD) };
    if flags == -1 || unsafe { libc::fcntl(fd, libc::F_SETFD, flags | libc::FD_CLOEXEC) } == -1 {
        return Err(last_error());
    }
    Ok(())
}

fn winsize(cols: u16, rows: u16) -> libc::winsize {
    libc::winsize { ws_row: rows, ws_col: cols, ws_xpixel: 0, ws_ypixel: 0 }
}

/// Runs in the child between fork and exec: only async-signal-safe calls.
fn mark_fds_cloexec(open_max: i32) {
    #[cfg(target_os = "linux")]
    {
        const CLOSE_RANGE_CLOEXEC: libc::c_uint = 1 << 2;
        if unsafe { libc::syscall(libc::SYS_close_range, 3 as libc::c_uint, libc::c_uint::MAX, CLOSE_RANGE_CLOEXEC) }
            == 0
        {
            return;
        }
    }
    for fd in 3..open_max {
        let flags = unsafe { libc::fcntl(fd, libc::F_GETFD) };
        if flags != -1 {
            unsafe { libc::fcntl(fd, libc::F_SETFD, flags | libc::FD_CLOEXEC) };
        }
    }
}

impl Pty {
    /// Starts `command` on a new PTY of this size. Returns the PTY and a reader for its output.
    pub fn spawn(command: &ShellCommand, cols: u16, rows: u16) -> io::Result<(Pty, File)> {
        let (mut master, mut slave): (RawFd, RawFd) = (-1, -1);
        let mut size = winsize(cols, rows);
        let rc = unsafe {
            libc::openpty(
                &mut master,
                &mut slave,
                std::ptr::null_mut(),
                std::ptr::null_mut(),
                std::ptr::addr_of_mut!(size) as _,
            )
        };
        if rc != 0 {
            return Err(last_error());
        }
        let (master, slave) = unsafe { (OwnedFd::from_raw_fd(master), OwnedFd::from_raw_fd(slave)) };
        set_cloexec(master.as_raw_fd())?;
        set_cloexec(slave.as_raw_fd())?;

        let open_max = match unsafe { libc::sysconf(libc::_SC_OPEN_MAX) } {
            n if n > 3 => n.min(65_536) as i32,
            _ => 1024,
        };
        let cwd = if command.cwd.is_dir() { command.cwd.as_path() } else { Path::new("/") };
        let mut c = Command::new(&command.program);
        c.args(&command.args)
            .env_clear()
            .envs(command.env.iter().map(|(k, v)| (k, v)))
            .current_dir(cwd)
            .stdin(Stdio::from(slave.try_clone()?))
            .stdout(Stdio::from(slave.try_clone()?))
            .stderr(Stdio::from(slave));
        if command.login {
            let name = command.program.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
            c.arg0(format!("-{name}"));
        }
        // After std has put the PTY on 0, 1 and 2.
        unsafe {
            c.pre_exec(move || {
                // Its own session, with the PTY as its controlling terminal.
                if libc::setsid() == -1 {
                    return Err(last_error());
                }
                if libc::ioctl(0, libc::TIOCSCTTY as _, 0) == -1 {
                    return Err(last_error());
                }
                // Default signals: nothing blocked or ignored is passed on.
                let mut set: libc::sigset_t = std::mem::zeroed();
                libc::sigemptyset(&mut set);
                libc::sigprocmask(libc::SIG_SETMASK, &set, std::ptr::null_mut());
                for sig in [
                    libc::SIGHUP,
                    libc::SIGINT,
                    libc::SIGQUIT,
                    libc::SIGTERM,
                    libc::SIGPIPE,
                    libc::SIGCHLD,
                    libc::SIGALRM,
                    libc::SIGTSTP,
                    libc::SIGTTIN,
                    libc::SIGTTOU,
                    libc::SIGUSR1,
                    libc::SIGUSR2,
                ] {
                    libc::signal(sig, libc::SIG_DFL);
                }
                // No other fd of this process reaches the shell: not Tailcat's, not the store's.
                mark_fds_cloexec(open_max);
                Ok(())
            });
        }
        let child = c.spawn()?;
        drop(c); // the parent keeps no copy of the slave, so reads end when the shell does
        let reader = File::from(master.try_clone()?);
        let pid = child.id() as i32;
        Ok((Pty { master: File::from(master), pid, child: Mutex::new(Some(child)), exited: Arc::default() }, reader))
    }

    pub fn pid(&self) -> i32 {
        self.pid
    }

    pub fn write(&self, data: &[u8]) -> io::Result<()> {
        (&self.master).write_all(data)
    }

    pub fn resize(&self, cols: u16, rows: u16) -> io::Result<()> {
        let size = winsize(cols, rows);
        if unsafe { libc::ioctl(self.master.as_raw_fd(), libc::TIOCSWINSZ as _, &size) } == -1 {
            return Err(last_error());
        }
        Ok(())
    }

    /// Waits for the program to end. Its exit code, or 128 + the signal that ended it.
    pub fn wait(&self) -> i32 {
        let child = self.child.lock().unwrap_or_else(|e| e.into_inner()).take();
        let code = match child.map(|mut c| c.wait()) {
            Some(Ok(status)) => status.code().or_else(|| status.signal().map(|s| 128 + s)).unwrap_or(-1),
            _ => -1,
        };
        self.exited.store(true, Ordering::SeqCst);
        code
    }

    pub fn has_exited(&self) -> bool {
        self.exited.load(Ordering::SeqCst)
    }

    /// As a terminal closing does, but thorough: SIGHUP to the foreground job, the shell's group
    /// and (on Linux) every group in the shell's session, then SIGKILL after `grace` to all of
    /// them. Only a process that started a session of its own (`setsid`, like `nohup` over ssh) is left.
    pub fn hang_up(&self, grace: Duration) {
        let foreground = unsafe { libc::tcgetpgrp(self.master.as_raw_fd()) };
        let session = self.pid;
        let groups = move || {
            let mut g: Vec<i32> = vec![session, foreground];
            g.extend(session_groups(session));
            g.retain(|g| *g > 1);
            g.sort_unstable();
            g.dedup();
            g
        };
        for g in groups() {
            unsafe { libc::killpg(g, libc::SIGHUP) };
        }
        std::thread::spawn(move || {
            std::thread::sleep(grace);
            // A group outlives its leader while its jobs run, so this goes by group, not by the shell.
            for g in groups() {
                unsafe { libc::killpg(g, libc::SIGKILL) };
            }
        });
    }
}

/// Process groups with a member in session `sid`.
#[cfg(target_os = "linux")]
fn session_groups(sid: i32) -> Vec<i32> {
    let Ok(dir) = std::fs::read_dir("/proc") else { return Vec::new() };
    dir.filter_map(|e| {
        let e = e.ok()?;
        e.file_name().to_str()?.parse::<i32>().ok()?;
        let stat = std::fs::read_to_string(e.path().join("stat")).ok()?;
        let (pgrp, session) = parse_stat(&stat)?;
        (session == sid).then_some(pgrp)
    })
    .collect()
}

#[cfg(not(target_os = "linux"))]
fn session_groups(_: i32) -> Vec<i32> {
    Vec::new()
}

/// (pgrp, session) from `/proc/<pid>/stat`: "pid (comm) state ppid pgrp session …". The name
/// may hold spaces and parentheses, so fields are counted after the last ')'.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
fn parse_stat(stat: &str) -> Option<(i32, i32)> {
    let rest = &stat[stat.rfind(')')? + 1..];
    let mut f = rest.split_ascii_whitespace().skip(2);
    Some((f.next()?.parse().ok()?, f.next()?.parse().ok()?))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn proc_stat() {
        assert_eq!(parse_stat("42 (a) b) c) S 1 40 30 0 -1"), Some((40, 30)));
        assert_eq!(parse_stat("garbage"), None);
    }

    #[test]
    fn lang_lines() {
        assert_eq!(lang_from("LANG=\"de_DE.UTF-8\"\nLC_TIME=x").as_deref(), Some("de_DE.UTF-8"));
        assert_eq!(lang_from("# none\n"), None);
        assert_eq!(lang_from("LANG=$(rm -rf)"), None);
    }

    #[test]
    fn this_account_has_a_shell_and_a_home() {
        let a = Account::current().unwrap();
        assert!(!a.name.is_empty() && a.shell.is_absolute() && a.home.is_absolute());
        let c = ShellCommand::login_shell(&a);
        assert!(c.login && c.env.iter().any(|(k, v)| k == "TERM" && v == "xterm-256color"));
        assert!(!c.env.iter().any(|(k, _)| k == "TAILCAT_LIB" || k == "CARGO"));
    }
}
