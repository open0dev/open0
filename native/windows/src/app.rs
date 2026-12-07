// SPDX-License-Identifier: Apache-2.0
//! The app: one window (Get Help, Connect, who is connected, trusted devices), a tray icon,
//! and the engine. Engine events arrive on other threads and are posted to the window.

use crate::desktop::WinDesktop;
use crate::log;
use crate::tray;
use crate::vault::Dpapi;
use crate::wide::w;
use open0_host::engine::{DeviceRow, Snapshot};
use open0_host::{net::Tailcat, store::Store, Access, Event, Features, Host, Timing};
use open0_proto::DeviceInfo;
use std::cell::RefCell;
use std::collections::VecDeque;
use std::path::PathBuf;
use std::sync::{Arc, Mutex, OnceLock};
use windows::core::{w as wl, PCWSTR};
use windows::Win32::Foundation::*;
use windows::Win32::Graphics::Gdi::*;
use windows::Win32::System::DataExchange::{CloseClipboard, EmptyClipboard, OpenClipboard, SetClipboardData};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::System::Memory::{GlobalAlloc, GlobalLock, GlobalUnlock, GMEM_MOVEABLE};
use windows::Win32::System::Ole::CF_UNICODETEXT;
use windows::Win32::System::Threading::CreateMutexW;
use windows::Win32::UI::Controls::*;
use windows::Win32::UI::HiDpi::{AdjustWindowRectExForDpi, GetDpiForWindow};
use windows::Win32::UI::Input::KeyboardAndMouse::{EnableWindow, SetFocus};
use windows::Win32::UI::WindowsAndMessaging::*;

const CLASS: PCWSTR = wl!("Open0HelperWindow");

const WM_APP_EVENT: u32 = WM_APP + 1;
const WM_APP_TRAY: u32 = WM_APP + 2;
const WM_APP_SHOW: u32 = WM_APP + 3;

const ID_HELP: i32 = 101;
const ID_CONNECT: i32 = 102;
const ID_LINK: i32 = 103;
const ID_COPY: i32 = 104;
const ID_INFO: i32 = 105;
const ID_SESSION: i32 = 106;
const ID_DISCONNECT: i32 = 107;
const ID_TRUSTED_LABEL: i32 = 108;
const ID_LIST: i32 = 109;
const ID_REMOVE: i32 = 110;
const TIMER_TICK: usize = 1;

/// What other threads hand to the window.
enum UiEvent {
    Engine(Event),
    LinkReady(Access, Result<String, String>),
    Done,
}

struct Shared {
    hwnd: Mutex<isize>,
    queue: Mutex<VecDeque<UiEvent>>,
}

static SHARED: OnceLock<Shared> = OnceLock::new();

fn shared() -> &'static Shared {
    SHARED.get_or_init(|| Shared { hwnd: Mutex::new(0), queue: Mutex::new(VecDeque::new()) })
}

fn post(e: UiEvent) {
    if let UiEvent::Engine(Event::Error(m)) = &e {
        log::line(&format!("error: {m}"));
    }
    shared().queue.lock().unwrap().push_back(e);
    wake();
}

/// Asks the window to handle the queued events.
fn wake() {
    let hwnd = *shared().hwnd.lock().unwrap();
    if hwnd != 0 {
        unsafe {
            let _ = PostMessageW(Some(HWND(hwnd as *mut _)), WM_APP_EVENT, WPARAM(0), LPARAM(0));
        }
    }
}

struct App {
    host: Host,
    hwnd: HWND,
    icon: HICON,
    controls: Vec<(i32, HWND)>,
    /// What the link box is for, while a link is shown.
    link_for: Option<Access>,
    busy: bool,
    rows: Vec<DeviceRow>,
}

thread_local! {
    static APP: RefCell<Option<App>> = const { RefCell::new(None) };
}

/// Runs `f` on the app. A message box inside `f` runs its own message loop, so the window procedure
/// can be called again while `f` is still running: then the app is busy and this returns `None`.
/// Events that arrive meanwhile wait in the queue and are handled once `f` returns.
fn with_app<R>(f: impl FnOnce(&mut App) -> R) -> Option<R> {
    let r = APP.with(|a| a.try_borrow_mut().ok()?.as_mut().map(f));
    if r.is_some() && !shared().queue.lock().unwrap().is_empty() {
        wake();
    }
    r
}

fn app_busy() -> bool {
    APP.with(|a| a.try_borrow_mut().is_err())
}

pub fn run() {
    let background = std::env::args().any(|a| a == "--background");
    log::line(&format!("start {} {}", env!("CARGO_PKG_VERSION"), if background { "--background" } else { "" }));
    std::panic::set_hook(Box::new(|info| {
        log::line(&format!("panic: {info}"));
        let text = format!("Open0 stopped because of an error:\n\n{info}\n\nDetails are in {}.", log::path().display());
        message(None, &text, MB_ICONERROR | MB_OK);
    }));
    unsafe {
        // One copy at a time: a second start shows the first one's window.
        let _mutex = CreateMutexW(None, true, wl!("Local\\Open0Helper"));
        if GetLastError() == ERROR_ALREADY_EXISTS {
            // The first copy may still be starting: give it a few seconds to make its window.
            for _ in 0..30 {
                if let Ok(other) = FindWindowW(CLASS, None) {
                    log::line("already running: showing that copy");
                    let _ = PostMessageW(Some(other), WM_APP_SHOW, WPARAM(0), LPARAM(0));
                    return;
                }
                std::thread::sleep(std::time::Duration::from_millis(100));
            }
            log::line("already running, but that copy has no window");
            message(
                None,
                "Open0 is already running, but its window didn't open.\n\nIn Task Manager, on the Details tab, end open0-helper.exe, then start Open0 again.",
                MB_ICONWARNING | MB_OK,
            );
            return;
        }
        let _ = InitCommonControlsEx(&INITCOMMONCONTROLSEX {
            dwSize: std::mem::size_of::<INITCOMMONCONTROLSEX>() as u32,
            dwICC: ICC_LISTVIEW_CLASSES | ICC_STANDARD_CLASSES,
        });
    }

    log::capture_stderr();
    log::line(&format!("loading {}", open0_tailcat::default_path().display()));
    if let Err(e) = open0_tailcat::load(None) {
        log::line(&format!("Tailcat didn't load: {e}"));
        message(None, &format!("Open0 can't start: {e}\n\nReinstall Open0 to fix this."), MB_ICONERROR | MB_OK);
        return;
    }
    log::line("Tailcat loaded");

    let store = Store::open(&state_path(), Box::new(Dpapi));
    log::line("settings read");
    let host = Host::new(
        Arc::new(Tailcat),
        Features::screen(Arc::new(WinDesktop::default())),
        store,
        computer_name(),
        device_info(),
        Timing::default(),
        |e| post(UiEvent::Engine(e)),
    );

    let icon = load_icon();
    let hwnd = create_window(icon);
    log::line("window made");
    *shared().hwnd.lock().unwrap() = hwnd.0 as isize;
    tray::add(hwnd, WM_APP_TRAY, icon, "Open0");

    let mut app =
        App { host: host.clone(), hwnd, icon, controls: Vec::new(), link_for: None, busy: false, rows: Vec::new() };
    app.create_controls();
    APP.with(|a| *a.borrow_mut() = Some(app));

    std::thread::spawn(move || {
        match host.start() {
            Ok(_) => log::line("listening for trusted devices"),
            Err(e) => {
                log::line(&format!("couldn't listen for trusted devices: {e}"));
                post(UiEvent::Engine(Event::Error(format!("Couldn't listen for trusted devices: {e}"))));
            }
        }
        post(UiEvent::Done);
    });

    with_app(|a| {
        a.refresh();
        if !background {
            a.show();
            log::line("window shown");
        }
        a.ask_about_sign_in();
    });

    unsafe {
        let mut msg = MSG::default();
        while GetMessageW(&mut msg, None, 0, 0).as_bool() {
            if IsDialogMessageW(hwnd, &msg).as_bool() {
                continue;
            }
            let _ = TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
    }
}

pub fn data_dir() -> PathBuf {
    let base = std::env::var_os("APPDATA").map(PathBuf::from).unwrap_or_else(|| PathBuf::from("."));
    base.join("Open0")
}

fn state_path() -> PathBuf {
    data_dir().join("host.json")
}

fn computer_name() -> String {
    std::env::var("COMPUTERNAME").ok().filter(|s| !s.is_empty()).unwrap_or_else(|| "Windows PC".into())
}

fn device_info() -> DeviceInfo {
    use windows::Win32::System::Registry::{RegGetValueW, HKEY_LOCAL_MACHINE, RRF_RT_REG_SZ};
    let mut buf = [0u16; 32];
    let mut size = (buf.len() * 2) as u32;
    let ok = unsafe {
        RegGetValueW(
            HKEY_LOCAL_MACHINE,
            wl!("SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion"),
            wl!("CurrentBuildNumber"),
            RRF_RT_REG_SZ,
            None,
            Some(buf.as_mut_ptr().cast()),
            Some(&mut size),
        )
    } == ERROR_SUCCESS;
    let build: u32 = if ok {
        String::from_utf16_lossy(&buf[..(size as usize / 2).saturating_sub(1)]).parse().unwrap_or(0)
    } else {
        0
    };
    let os = if build >= 22000 { "Windows 11" } else { "Windows 10" };
    DeviceInfo { kind: "pc".into(), model: Some("Windows PC".into()), os: Some(os.into()) }
}

fn load_icon() -> HICON {
    let path = std::env::current_exe().ok().and_then(|p| p.parent().map(|d| d.join("open0.ico")));
    unsafe {
        if let Some(p) = path {
            let p = w(&p.display().to_string());
            if let Ok(h) = LoadImageW(None, p.pcwstr(), IMAGE_ICON, 0, 0, LR_LOADFROMFILE | LR_DEFAULTSIZE) {
                return HICON(h.0);
            }
        }
        LoadIconW(None, IDI_APPLICATION).unwrap_or_default()
    }
}

fn create_window(icon: HICON) -> HWND {
    unsafe {
        let instance = GetModuleHandleW(None).unwrap_or_default();
        let class = WNDCLASSEXW {
            cbSize: std::mem::size_of::<WNDCLASSEXW>() as u32,
            lpfnWndProc: Some(wnd_proc),
            hInstance: instance.into(),
            hIcon: icon,
            hIconSm: icon,
            hCursor: LoadCursorW(None, IDC_ARROW).unwrap_or_default(),
            hbrBackground: HBRUSH((COLOR_WINDOW.0 + 1) as usize as *mut _),
            lpszClassName: CLASS,
            ..Default::default()
        };
        RegisterClassExW(&class);
        CreateWindowExW(
            WINDOW_EX_STYLE::default(),
            CLASS,
            wl!("Open0"),
            WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU | WS_MINIMIZEBOX,
            CW_USEDEFAULT,
            CW_USEDEFAULT,
            480,
            560,
            None,
            None,
            Some(instance.into()),
            None,
        )
        .expect("window")
    }
}

fn message(owner: Option<HWND>, text: &str, style: MESSAGEBOX_STYLE) -> MESSAGEBOX_RESULT {
    let (t, c) = (w(text), w("Open0"));
    unsafe { MessageBoxW(owner, t.pcwstr(), c.pcwstr(), style) }
}

fn set_clipboard(hwnd: HWND, text: &str) -> bool {
    let units = w(text);
    let bytes = units.with_nul().len() * 2;
    unsafe {
        if OpenClipboard(Some(hwnd)).is_err() {
            return false;
        }
        let _ = EmptyClipboard();
        let ok = (|| {
            let mem = GlobalAlloc(GMEM_MOVEABLE, bytes).ok()?;
            let p = GlobalLock(mem);
            if p.is_null() {
                return None;
            }
            std::ptr::copy_nonoverlapping(units.with_nul().as_ptr().cast::<u8>(), p.cast::<u8>(), bytes);
            let _ = GlobalUnlock(mem);
            SetClipboardData(CF_UNICODETEXT.0 as u32, Some(HANDLE(mem.0))).ok()
        })()
        .is_some();
        let _ = CloseClipboard();
        ok
    }
}

fn ago(secs: u64) -> String {
    let d = open0_host::store::now_secs().saturating_sub(secs);
    match d {
        0..=119 => "just now".into(),
        120..=7199 => format!("{} minutes ago", d / 60),
        7200..=172_799 => format!("{} hours ago", d / 3600),
        _ => format!("{} days ago", d / 86_400),
    }
}

impl App {
    fn scale(&self, v: i32) -> i32 {
        let dpi = unsafe { GetDpiForWindow(self.hwnd) }.max(96);
        v * dpi as i32 / 96
    }

    fn control(&self, id: i32) -> HWND {
        self.controls.iter().find(|(i, _)| *i == id).map(|(_, h)| *h).unwrap_or_default()
    }

    fn add(&mut self, class: PCWSTR, text: &str, id: i32, style: WINDOW_STYLE, ex: WINDOW_EX_STYLE) {
        let t = w(text);
        let h = unsafe {
            CreateWindowExW(
                ex,
                class,
                t.pcwstr(),
                WS_CHILD | WS_VISIBLE | style,
                0,
                0,
                10,
                10,
                Some(self.hwnd),
                Some(HMENU(id as usize as *mut _)),
                None,
                None,
            )
            .unwrap_or_default()
        };
        self.controls.push((id, h));
    }

    fn create_controls(&mut self) {
        let button = wl!("BUTTON");
        let stat = wl!("STATIC");
        let tab = WS_TABSTOP;
        self.add(button, "Get Help", ID_HELP, tab | WINDOW_STYLE(BS_PUSHBUTTON as u32), Default::default());
        self.add(button, "Connect", ID_CONNECT, tab | WINDOW_STYLE(BS_PUSHBUTTON as u32), Default::default());
        self.add(stat, "", ID_INFO, Default::default(), Default::default());
        self.add(wl!("EDIT"), "", ID_LINK, tab | WINDOW_STYLE((ES_READONLY | ES_AUTOHSCROLL) as u32), WS_EX_CLIENTEDGE);
        self.add(button, "Copy", ID_COPY, tab | WINDOW_STYLE(BS_PUSHBUTTON as u32), Default::default());
        self.add(stat, "", ID_SESSION, Default::default(), Default::default());
        self.add(button, "Disconnect", ID_DISCONNECT, tab | WINDOW_STYLE(BS_PUSHBUTTON as u32), Default::default());
        self.add(stat, "Trusted devices", ID_TRUSTED_LABEL, Default::default(), Default::default());
        self.add(
            WC_LISTVIEWW,
            "",
            ID_LIST,
            tab | WINDOW_STYLE(LVS_REPORT | LVS_SINGLESEL | LVS_SHOWSELALWAYS | LVS_NOSORTHEADER),
            WS_EX_CLIENTEDGE,
        );
        self.add(button, "Remove", ID_REMOVE, tab | WINDOW_STYLE(BS_PUSHBUTTON as u32), Default::default());

        unsafe {
            let font = GetStockObject(DEFAULT_GUI_FONT);
            let mut metrics =
                NONCLIENTMETRICSW { cbSize: std::mem::size_of::<NONCLIENTMETRICSW>() as u32, ..Default::default() };
            let font = if SystemParametersInfoW(
                SPI_GETNONCLIENTMETRICS,
                metrics.cbSize,
                Some((&mut metrics as *mut NONCLIENTMETRICSW).cast()),
                Default::default(),
            )
            .is_ok()
            {
                HGDIOBJ(CreateFontIndirectW(&metrics.lfMessageFont).0)
            } else {
                font
            };
            for (_, h) in &self.controls {
                SendMessageW(*h, WM_SETFONT, Some(WPARAM(font.0 as usize)), Some(LPARAM(1)));
            }
            let list = self.control(ID_LIST);
            SendMessageW(
                list,
                LVM_SETEXTENDEDLISTVIEWSTYLE,
                None,
                Some(LPARAM((LVS_EX_FULLROWSELECT | LVS_EX_DOUBLEBUFFER) as isize)),
            );
            for (i, (title, width)) in [("Name", 220), ("Last used", 150)].iter().enumerate() {
                let t = w(title);
                let col = LVCOLUMNW {
                    mask: LVCF_TEXT | LVCF_WIDTH,
                    cx: self.scale(*width),
                    pszText: windows::core::PWSTR(t.with_nul().as_ptr() as *mut u16),
                    ..Default::default()
                };
                SendMessageW(list, LVM_INSERTCOLUMNW, Some(WPARAM(i)), Some(LPARAM(&col as *const _ as isize)));
            }
        }
        self.layout();
    }

    fn layout(&self) {
        let s = |v| self.scale(v);
        let place = |id: i32, x: i32, y: i32, wd: i32, h: i32| unsafe {
            let _ = MoveWindow(self.control(id), s(x), s(y), s(wd), s(h), true);
        };
        place(ID_HELP, 16, 16, 208, 56);
        place(ID_CONNECT, 240, 16, 208, 56);
        place(ID_INFO, 16, 84, 432, 48);
        place(ID_LINK, 16, 136, 352, 26);
        place(ID_COPY, 376, 136, 72, 26);
        place(ID_SESSION, 16, 178, 340, 40);
        place(ID_DISCONNECT, 360, 180, 88, 28);
        place(ID_TRUSTED_LABEL, 16, 232, 432, 20);
        place(ID_LIST, 16, 254, 432, 200);
        place(ID_REMOVE, 360, 462, 88, 28);
        unsafe {
            let mut r = RECT { left: 0, top: 0, right: s(464), bottom: s(506) };
            let _ = AdjustWindowRectExForDpi(
                &mut r,
                WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU,
                false,
                Default::default(),
                GetDpiForWindow(self.hwnd),
            );
            let _ = SetWindowPos(self.hwnd, None, 0, 0, r.right - r.left, r.bottom - r.top, SWP_NOMOVE | SWP_NOZORDER);
        }
    }

    fn set_text(&self, id: i32, text: &str) {
        let t = w(text);
        unsafe {
            let _ = SetWindowTextW(self.control(id), t.pcwstr());
        }
    }

    fn show_control(&self, id: i32, on: bool) {
        unsafe {
            let _ = ShowWindow(self.control(id), if on { SW_SHOW } else { SW_HIDE });
        }
    }

    fn enable(&self, id: i32, on: bool) {
        unsafe {
            let _ = EnableWindow(self.control(id), on);
        }
    }

    fn show(&self) {
        unsafe {
            let _ = ShowWindow(self.hwnd, SW_SHOWNORMAL);
            let _ = SetForegroundWindow(self.hwnd);
        }
    }

    fn refresh(&mut self) {
        let snap: Snapshot = self.host.snapshot();

        // The link box: shown while a link is open, or while making one.
        let link = snap.pairing.as_ref();
        if link.is_none() && !self.busy {
            self.link_for = None;
        }
        let info = match (self.busy, link, &snap.session, &snap.helper) {
            (true, _, _, _) => "Making a link…".to_string(),
            (_, Some(p), _, _) => {
                let mins = format!("{}:{:02}", p.seconds_left / 60, p.seconds_left % 60);
                match p.access {
                    Access::Help => format!("Send this link to the person helping you. It works once, for {mins}. When they connect, you'll be asked to allow them."),
                    Access::Trusted => format!("Send this link to someone you trust. It works once, for {mins}. They will be able to connect any time Open0 runs."),
                }
            }
            (_, None, None, Some(name)) => format!("Waiting for {name} to connect."),
            _ => "Get Help lets someone on a Mac, iPhone or iPad see and control this PC once. Connect lets a trusted person do it any time.".to_string(),
        };
        self.set_text(ID_INFO, &info);
        self.set_text(ID_LINK, link.map(|p| p.url.as_str()).unwrap_or(""));
        self.show_control(ID_LINK, link.is_some());
        self.show_control(ID_COPY, link.is_some());
        self.enable(ID_HELP, !self.busy);
        self.enable(ID_CONNECT, !self.busy);

        match &snap.session {
            Some(s) => {
                let kind = if s.access == Access::Help { "for this help session" } else { "as a trusted device" };
                self.set_text(ID_SESSION, &format!("{} can see and control this PC, {kind}.", s.device_name));
            }
            None => self.set_text(ID_SESSION, ""),
        }
        self.show_control(ID_DISCONNECT, snap.session.is_some() || snap.helper.is_some());
        self.set_text(ID_DISCONNECT, if snap.session.is_some() { "Disconnect" } else { "End help" });

        self.rows = snap.trusted.clone();
        unsafe {
            let list = self.control(ID_LIST);
            SendMessageW(list, LVM_DELETEALLITEMS, None, None);
            for (i, row) in self.rows.iter().enumerate() {
                let name = w(&if row.connected { format!("{} (connected)", row.name) } else { row.name.clone() });
                let item = LVITEMW {
                    mask: LVIF_TEXT,
                    iItem: i as i32,
                    pszText: windows::core::PWSTR(name.with_nul().as_ptr() as *mut u16),
                    ..Default::default()
                };
                SendMessageW(list, LVM_INSERTITEMW, None, Some(LPARAM(&item as *const _ as isize)));
                let used = w(&ago(row.last_used));
                let sub = LVITEMW {
                    iSubItem: 1,
                    pszText: windows::core::PWSTR(used.with_nul().as_ptr() as *mut u16),
                    ..Default::default()
                };
                SendMessageW(list, LVM_SETITEMTEXTW, Some(WPARAM(i)), Some(LPARAM(&sub as *const _ as isize)));
            }
        }
        self.enable(ID_REMOVE, !self.rows.is_empty());

        let tip = match &snap.session {
            Some(s) => format!("Open0: {} is connected", s.device_name),
            None => "Open0".into(),
        };
        tray::update(self.hwnd, WM_APP_TRAY, self.icon, &tip);
        unsafe {
            if snap.pairing.is_some() {
                SetTimer(Some(self.hwnd), TIMER_TICK, 1000, None);
            } else {
                let _ = KillTimer(Some(self.hwnd), TIMER_TICK);
            }
        }
    }

    fn open_link(&mut self, access: Access) {
        self.busy = true;
        self.link_for = Some(access);
        self.refresh();
        let host = self.host.clone();
        std::thread::spawn(move || {
            let r = host.open_pairing(access).map_err(|e| e.to_string());
            post(UiEvent::LinkReady(access, r));
        });
    }

    fn ask_about_sign_in(&mut self) {
        if self.host.settings().open_at_sign_in.is_some() {
            return;
        }
        let answer = message(
            Some(self.hwnd),
            "Open Open0 when you sign in to Windows?\n\nThen people you trust can connect without you starting it. You can change this later from the Open0 icon in the taskbar.",
            MB_YESNO | MB_ICONQUESTION,
        );
        self.set_open_at_sign_in(answer == IDYES);
    }

    fn set_open_at_sign_in(&self, on: bool) {
        if let Err(e) = crate::startup::set_enabled(on) {
            message(Some(self.hwnd), &format!("Couldn't change this: {e}"), MB_ICONWARNING | MB_OK);
            return;
        }
        self.host.update_settings(|s| s.open_at_sign_in = Some(on));
    }

    fn on_event(&mut self, e: UiEvent) {
        match e {
            UiEvent::Engine(Event::Changed) | UiEvent::Done => self.refresh(),
            UiEvent::Engine(Event::Error(text)) => {
                self.refresh();
                message(Some(self.hwnd), &text, MB_ICONWARNING | MB_OK);
            }
            UiEvent::Engine(Event::PairingRequest(p)) => {
                self.show();
                let what = match p.access {
                    Access::Help => "see and control this PC now. Access ends when you disconnect.",
                    Access::Trusted => "see and control this PC any time Open0 runs, until you remove it.",
                };
                let text =
                    format!("{} wants to {what}\n\nAllow only if their screen shows the code {}.", p.name, p.code);
                let allow = message(Some(self.hwnd), &text, MB_YESNO | MB_ICONQUESTION | MB_DEFBUTTON2) == IDYES;
                self.host.answer_pairing(p.id, allow);
            }
            UiEvent::LinkReady(access, result) => {
                self.busy = false;
                self.refresh();
                match result {
                    Ok(_) if self.link_for == Some(access) => unsafe {
                        let _ = SetFocus(Some(self.control(ID_COPY)));
                    },
                    Ok(_) => {}
                    Err(e) => {
                        message(
                            Some(self.hwnd),
                            &format!("Couldn't make a link. Check the internet connection.\n\n{e}"),
                            MB_ICONWARNING | MB_OK,
                        );
                    }
                }
            }
        }
    }

    fn on_command(&mut self, id: i32) {
        match id {
            ID_HELP => self.open_link(Access::Help),
            ID_CONNECT => self.open_link(Access::Trusted),
            ID_COPY => {
                if let Some(p) = self.host.snapshot().pairing {
                    if set_clipboard(self.hwnd, &p.url) {
                        self.set_text(ID_COPY, "Copied");
                    }
                }
            }
            ID_DISCONNECT => self.host.disconnect(),
            ID_REMOVE => {
                let index = unsafe {
                    SendMessageW(
                        self.control(ID_LIST),
                        LVM_GETNEXTITEM,
                        Some(WPARAM(usize::MAX)),
                        Some(LPARAM(LVNI_SELECTED as isize)),
                    )
                }
                .0;
                let Some(row) = usize::try_from(index).ok().and_then(|i| self.rows.get(i)).cloned() else {
                    message(Some(self.hwnd), "Choose a device in the list first.", MB_ICONINFORMATION | MB_OK);
                    return;
                };
                let ok = message(
                    Some(self.hwnd),
                    &format!("Remove {}? It won't be able to connect until it pairs again.", row.name),
                    MB_OKCANCEL | MB_ICONQUESTION,
                );
                if ok == IDOK {
                    let host = self.host.clone();
                    std::thread::spawn(move || host.remove_device(&row.id));
                }
            }
            x if x == tray::MENU_OPEN as i32 => self.show(),
            x if x == tray::MENU_SIGN_IN as i32 => {
                let on = crate::startup::is_enabled();
                self.set_open_at_sign_in(!on);
            }
            x if x == tray::MENU_QUIT as i32 => self.quit(),
            _ => {}
        }
    }

    /// Closing the window ends Get Help and any open link. It stays in the tray while trusted
    /// devices can connect; otherwise it quits.
    fn close(&mut self) {
        self.host.end_help();
        self.host.cancel_pairing();
        if self.host.snapshot().trusted.is_empty() {
            self.quit();
        } else {
            unsafe {
                let _ = ShowWindow(self.hwnd, SW_HIDE);
            }
        }
    }

    fn quit(&mut self) {
        self.host.shut_down();
        tray::remove(self.hwnd);
        unsafe {
            let _ = DestroyWindow(self.hwnd);
        }
    }
}

unsafe extern "system" fn wnd_proc(hwnd: HWND, msg: u32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    match msg {
        WM_APP_EVENT => {
            if app_busy() {
                // A message box is open: with_app wakes the window again when it closes.
                return LRESULT(0);
            }
            loop {
                let next = shared().queue.lock().unwrap().pop_front();
                let Some(e) = next else { break };
                with_app(|a| a.on_event(e));
            }
            LRESULT(0)
        }
        WM_APP_SHOW => {
            with_app(|a| a.show());
            LRESULT(0)
        }
        WM_APP_TRAY => {
            // NOTIFYICON_VERSION_4: the event is in the low word of lparam.
            match (lparam.0 as u32) & 0xFFFF {
                WM_LBUTTONUP | NIN_SELECT_ => {
                    with_app(|a| a.show());
                }
                WM_CONTEXTMENU | WM_RBUTTONUP => {
                    tray::show_menu(hwnd, crate::startup::is_enabled());
                }
                _ => {}
            }
            LRESULT(0)
        }
        WM_COMMAND => {
            let id = (wparam.0 & 0xFFFF) as i32;
            with_app(|a| {
                if id != ID_COPY {
                    a.set_text(ID_COPY, "Copy");
                }
                a.on_command(id)
            });
            LRESULT(0)
        }
        WM_TIMER => {
            with_app(|a| a.refresh());
            LRESULT(0)
        }
        WM_DPICHANGED => {
            let r = &*(lparam.0 as *const RECT);
            let _ = SetWindowPos(
                hwnd,
                None,
                r.left,
                r.top,
                r.right - r.left,
                r.bottom - r.top,
                SWP_NOZORDER | SWP_NOACTIVATE,
            );
            with_app(|a| a.layout());
            LRESULT(0)
        }
        WM_CLOSE => {
            with_app(|a| a.close());
            LRESULT(0)
        }
        WM_DESTROY => {
            PostQuitMessage(0);
            LRESULT(0)
        }
        _ => DefWindowProcW(hwnd, msg, wparam, lparam),
    }
}

/// NIN_SELECT (WM_USER + 0): a click or Enter on the icon.
const NIN_SELECT_: u32 = WM_USER;
