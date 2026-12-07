// SPDX-License-Identifier: Apache-2.0
//! The shell manager on real PTYs, with /bin/sh in place of a login shell.
#![cfg(unix)]

use open0_host::{Out, Terminals};
use open0_proto::{MessageType, TerminalExit, TerminalSize};
use open0_pty::{Limits, ShellCommand, Shells};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

#[derive(Default)]
struct Screen {
    got: Mutex<Vec<(MessageType, Vec<u8>)>>,
    gone: AtomicBool,
}

impl Screen {
    fn out(self: &Arc<Self>) -> Out {
        let me = self.clone();
        Arc::new(move |kind, payload| {
            me.got.lock().unwrap().push((kind, payload));
            !me.gone.load(Ordering::SeqCst)
        })
    }
    fn text(&self, kind: MessageType) -> String {
        let got = self.got.lock().unwrap();
        String::from_utf8_lossy(
            &got.iter().filter(|(k, _)| *k == kind).flat_map(|(_, p)| p.clone()).collect::<Vec<_>>(),
        )
        .into_owned()
    }
    fn wait_for(&self, kind: MessageType, needle: &str) -> String {
        let deadline = Instant::now() + Duration::from_secs(10);
        loop {
            let t = self.text(kind);
            if t.contains(needle) {
                return t;
            }
            assert!(Instant::now() < deadline, "timed out waiting for {needle:?} in {t:?}");
            std::thread::sleep(Duration::from_millis(20));
        }
    }
    fn exit_code(&self) -> Option<i32> {
        let got = self.got.lock().unwrap();
        got.iter()
            .find(|(k, _)| *k == MessageType::TerminalExit)
            .map(|(_, p)| serde_json::from_slice::<TerminalExit>(p).unwrap().code)
    }
}

fn sh() -> ShellCommand {
    ShellCommand {
        program: "/bin/sh".into(),
        args: Vec::new(),
        login: false,
        cwd: std::env::temp_dir(),
        env: vec![("PATH".into(), "/usr/bin:/bin".into()), ("TERM".into(), "xterm-256color".into())],
    }
}

fn size(cols: i64, rows: i64) -> TerminalSize {
    TerminalSize { cols, rows }
}

fn wait(what: &str, f: impl Fn() -> bool) {
    let deadline = Instant::now() + Duration::from_secs(10);
    while !f() {
        assert!(Instant::now() < deadline, "timed out: {what}");
        std::thread::sleep(Duration::from_millis(20));
    }
}

#[test]
fn a_shell_is_clean_and_owns_its_terminal() {
    std::env::set_var("OPEN0_TEST_SECRET", "leaked");
    // An fd without close-on-exec, as a careless library might leave one.
    let file = std::fs::File::open("/dev/null").unwrap();
    let leaky = unsafe { libc::dup(std::os::fd::AsRawFd::as_raw_fd(&file)) };
    assert!(leaky > 2);

    let shells = Shells::new(sh(), Limits::default());
    let screen = Arc::new(Screen::default());
    let t = shells.attach("device:A", size(100, 30), screen.out()).unwrap();
    t.write(
        format!(
            "echo \"[${{OPEN0_TEST_SECRET:-clean}}]\"; [ -e /dev/fd/{leaky} ] && echo fd-leak || echo fd-ok; \
             echo x > /dev/tty && echo ctty-ok; stty size; echo done-$((0+1))\n"
        )
        .as_bytes(),
    );
    let out = screen.wait_for(MessageType::TerminalData, "done-1\r\n");
    assert!(out.contains("[clean]"), "{out}");
    assert!(out.contains("fd-ok") && !out.contains("fd-leak\r"), "{out}");
    assert!(out.contains("ctty-ok"), "{out}");
    assert!(out.contains("30 100"), "{out}");

    t.resize(size(2000, 2)); // clamped to 500 x 4
    t.write(b"stty size; echo done-$((1+1))\n");
    let out = screen.wait_for(MessageType::TerminalData, "done-2\r\n");
    assert!(out.contains("4 500"), "{out}");
    unsafe { libc::close(leaky) };
    shells.end_all();
}

#[test]
fn a_shell_outlives_its_session_and_replays_what_was_missed() {
    let shells = Shells::new(sh(), Limits::default());
    let first = Arc::new(Screen::default());
    let t = shells.attach("device:A", size(80, 24), first.out()).unwrap();
    t.write(b"sleep 0.3; echo while-away-$((1+1))\n");
    t.detach();
    std::thread::sleep(Duration::from_millis(800));
    assert!(!first.text(MessageType::TerminalData).contains("while-away-2"));

    let second = Arc::new(Screen::default());
    let t = shells.attach("device:A", size(80, 24), second.out()).unwrap();
    assert!(second.text(MessageType::TerminalReplay).contains("while-away-2"));
    t.write(b"echo back-$((2+2))\n");
    second.wait_for(MessageType::TerminalData, "back-4");
    assert_eq!(shells.keys(), vec!["device:A".to_string()]);
    shells.end_all();
}

#[test]
fn exit_is_reported_and_the_shell_is_forgotten() {
    let shells = Shells::new(sh(), Limits::default());
    let screen = Arc::new(Screen::default());
    let t = shells.attach("device:A", size(80, 24), screen.out()).unwrap();
    t.write(b"exit 3\n");
    wait("exit", || screen.exit_code().is_some());
    assert_eq!(screen.exit_code(), Some(3));
    wait("forgotten", || shells.keys().is_empty());

    // Ended while away: the next attach hears how, then gets a fresh shell after that.
    let t = shells.attach("device:B", size(80, 24), Arc::new(Screen::default()).out()).unwrap();
    t.detach();
    t.write(b"exit 5\n"); // detached handles don't write
    let t2 = shells.attach("device:B", size(80, 24), Arc::new(Screen::default()).out()).unwrap();
    t2.write(b"exit 5\n");
    t2.detach();
    std::thread::sleep(Duration::from_millis(500));
    let back = Arc::new(Screen::default());
    let _t3 = shells.attach("device:B", size(80, 24), back.out()).unwrap();
    assert_eq!(back.exit_code(), Some(5));
    assert!(shells.keys().is_empty());
}

#[test]
fn ending_a_shell_ends_its_jobs() {
    let shells = Shells::new(sh(), Limits { hang_up_grace: Duration::from_millis(200), ..Limits::default() });
    let screen = Arc::new(Screen::default());
    let t = shells.attach("device:A", size(80, 24), screen.out()).unwrap();
    // A job that ignores SIGHUP, so SIGKILL has to follow.
    t.write(b"trap '' HUP; sleep 1000 & echo pids: $! $$ :end-$((1+1))\n");
    // The command line is echoed too; the output is the line with numbers in it.
    let out = screen.wait_for(MessageType::TerminalData, ":end-2");
    let pids: Vec<i32> = out
        .lines()
        // A shell may print its prompt on the same line first.
        .find_map(|l| l.trim().split_once("pids: ")?.1.strip_suffix(" :end-2"))
        .map(|rest| rest.split(' ').filter_map(|n| n.parse().ok()).collect())
        .unwrap_or_default();
    assert_eq!(pids.len(), 2, "{out}");
    let (job, shell) = (pids[0], pids[1]);
    shells.end("device:A");
    assert!(shells.keys().is_empty());
    let alive = |p: i32| unsafe { libc::kill(p, 0) } == 0;
    wait("shell gone", || !alive(shell));
    // Other systems can't list a session's groups; a job in a group of its own survives there.
    if cfg!(target_os = "linux") {
        wait("job gone", || !alive(job));
    } else {
        unsafe { libc::kill(job, libc::SIGKILL) };
    }
}

#[test]
fn limits() {
    let shells =
        Shells::new(sh(), Limits { max_shells: 2, unattended: Duration::from_millis(200), ..Limits::default() });
    let a = shells.attach("device:A", size(80, 24), Arc::new(Screen::default()).out()).unwrap();
    let _b = shells.attach("device:B", size(80, 24), Arc::new(Screen::default()).out()).unwrap();
    let err = shells.attach("device:C", size(80, 24), Arc::new(Screen::default()).out()).err().unwrap();
    assert_eq!(err.to_string(), "Too many shells are open on this computer.");
    // Nobody came back to A: it ends.
    a.detach();
    wait("unattended shell ended", || shells.keys() == vec!["device:B".to_string()]);
    shells.end_all();
}
