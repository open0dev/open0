// SPDX-License-Identifier: Apache-2.0
//! The app: one window drawn by `ui` (Get Help, Connect, the Allow question, who is connected,
//! trusted devices, settings), a tray icon, and the engine. Engine events arrive on other threads
//! and are posted to the window.

use crate::desktop::WinDesktop;
use crate::log;
use crate::tray;
use crate::ui::{self, Action, Kit, Screen};
use crate::update;
use crate::vault::Dpapi;
use crate::wide::w;
use open0_host::engine::{PairingPrompt, Snapshot};
use open0_host::{net::Tailcat, store::Store, Access, Event, Features, Host, Timing};
use open0_proto::DeviceInfo;
use std::cell::RefCell;
use std::collections::VecDeque;
use std::path::PathBuf;
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};
use windows::core::{w as wl, PCWSTR};
use windows::Win32::Foundation::*;
use windows::Win32::Graphics::Direct2D::Common::D2D_SIZE_U;
use windows::Win32::Graphics::Direct2D::*;
use windows::Win32::Graphics::Gdi::*;
use windows::Win32::System::DataExchange::{CloseClipboard, EmptyClipboard, OpenClipboard, SetClipboardData};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::System::Memory::{GlobalAlloc, GlobalLock, GlobalUnlock, GMEM_MOVEABLE};
use windows::Win32::System::Ole::CF_UNICODETEXT;
use windows::Win32::System::Threading::CreateMutexW;
use windows::Win32::UI::Controls::{EM_SETLIMITTEXT, EM_SETSEL, WM_MOUSELEAVE};
use windows::Win32::UI::HiDpi::{AdjustWindowRectExForDpi, GetDpiForWindow};
use windows::Win32::UI::Input::KeyboardAndMouse::*;
use windows::Win32::UI::Shell::ShellExecuteW;
use windows::Win32::UI::WindowsAndMessaging::*;

const CLASS: PCWSTR = wl!("Open0HelperWindow");

const WM_APP_EVENT: u32 = WM_APP + 1;
const WM_APP_TRAY: u32 = WM_APP + 2;
const WM_APP_SHOW: u32 = WM_APP + 3;

const TIMER_TICK: usize = 1;
const ID_FIELD: i32 = 200;
/// How long the Allow question stays (the engine stops waiting after this too).
const PROMPT_TIME: Duration = Duration::from_secs(90);
const STYLE: WINDOW_STYLE =
    WINDOW_STYLE(WS_OVERLAPPED.0 | WS_CAPTION.0 | WS_SYSMENU.0 | WS_MINIMIZEBOX.0 | WS_CLIPCHILDREN.0);

/// What other threads hand to the window.
enum UiEvent {
    Engine(Event),
    LinkReady(Result<String, String>),
    Update(UpdateState),
    Done,
}

#[derive(Clone)]
enum UpdateState {
    Unchecked,
    Checking,
    /// Checked this many seconds after the Unix epoch.
    UpToDate(u64),
    /// Downloaded and checked.
    Ready(update::Release, PathBuf),
    Installing(String),
    Failed(String),
}

/// How often to look for updates, and how long after start the first look is.
const UPDATE_EVERY: Duration = Duration::from_secs(24 * 3600);
const UPDATE_FIRST: Duration = Duration::from_secs(60);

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

/// The screens the person picks; the engine's state can show others over them (`App::screen`).
#[derive(Clone, PartialEq)]
enum Page {
    Welcome,
    Home,
    Settings,
    /// Renaming a trusted device: its id and current name.
    Rename(String, String),
}

struct App {
    host: Host,
    hwnd: HWND,
    icon: HICON,
    kit: Kit,
    target: Option<ID2D1HwndRenderTarget>,
    /// Where things were drawn last time, for the mouse and keyboard.
    frame: ui::Frame,
    /// The one real text box (PC name, device name).
    field: HWND,
    field_font: HFONT,
    field_brush: HBRUSH,
    field_at: Option<RECT>,
    page: Page,
    last_screen: Option<Screen>,
    /// Making a link for this.
    busy: Option<Access>,
    prompt: Option<(PairingPrompt, Instant)>,
    live_since: Option<Instant>,
    copied: bool,
    app_copied: bool,
    hover: Option<usize>,
    focus: Option<usize>,
    scroll: f32,
    snap: Snapshot,
    update: UpdateState,
    next_check: Instant,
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
    let mut background = std::env::args().any(|a| a == "--background");
    // The window was open when an update started: open it again.
    if background && std::fs::remove_file(show_after_update()).is_ok() {
        background = false;
    }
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
                    if !background {
                        let _ = PostMessageW(Some(other), WM_APP_SHOW, WPARAM(0), LPARAM(0));
                    }
                    return;
                }
                std::thread::sleep(Duration::from_millis(100));
            }
            log::line("already running, but that copy has no window");
            message(
                None,
                "Open0 is already running, but its window didn't open.\n\nIn Task Manager, on the Details tab, end open0-helper.exe, then start Open0 again.",
                MB_ICONWARNING | MB_OK,
            );
            return;
        }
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

    let kit = match Kit::new() {
        Ok(k) => k,
        Err(e) => {
            log::line(&format!("Direct2D didn't start: {e}"));
            message(None, &format!("Open0 can't draw its window: {e}"), MB_ICONERROR | MB_OK);
            return;
        }
    };
    let icon = load_icon();
    let hwnd = create_window(icon);
    log::line("window made");
    *shared().hwnd.lock().unwrap() = hwnd.0 as isize;
    tray::add(hwnd, WM_APP_TRAY, icon, "Open0");

    let field = unsafe {
        CreateWindowExW(
            WINDOW_EX_STYLE::default(),
            wl!("EDIT"),
            wl!(""),
            WS_CHILD | WS_TABSTOP | WINDOW_STYLE(ES_AUTOHSCROLL as u32),
            0,
            0,
            10,
            10,
            Some(hwnd),
            Some(HMENU(ID_FIELD as usize as *mut _)),
            None,
            None,
        )
        .unwrap_or_default()
    };
    unsafe {
        SendMessageW(field, EM_SETLIMITTEXT, Some(WPARAM(60)), None);
    }

    let first_start = host.settings().open_at_sign_in.is_none();
    let snap = host.snapshot();
    let mut app = App {
        host: host.clone(),
        hwnd,
        icon,
        kit,
        target: None,
        frame: ui::Frame::default(),
        field,
        field_font: HFONT::default(),
        field_brush: unsafe { CreateSolidBrush(COLORREF(0xFFFFFF)) },
        field_at: None,
        page: if first_start { Page::Welcome } else { Page::Home },
        last_screen: None,
        busy: None,
        prompt: None,
        live_since: None,
        copied: false,
        app_copied: false,
        hover: None,
        focus: None,
        scroll: 0.0,
        snap,
        update: UpdateState::Unchecked,
        next_check: Instant::now() + UPDATE_FIRST,
    };
    app.fit();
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
        if !background || first_start {
            a.show();
            log::line("window shown");
        }
    });
    unsafe {
        SetTimer(Some(hwnd), TIMER_TICK, 1000, None);
    }

    unsafe {
        let mut msg = MSG::default();
        while GetMessageW(&mut msg, None, 0, 0).as_bool() {
            // Tab, Enter and Escape in the text box belong to the window.
            if msg.message == WM_KEYDOWN && msg.hwnd == field {
                let key = VIRTUAL_KEY(msg.wParam.0 as u16);
                if (key == VK_TAB || key == VK_RETURN || key == VK_ESCAPE)
                    && with_app(|a| a.key(key, true)).unwrap_or(false)
                {
                    continue;
                }
            }
            if msg.message == WM_CHAR
                && msg.hwnd == field
                && (msg.wParam.0 == 9 || msg.wParam.0 == 13 || msg.wParam.0 == 27)
            {
                continue;
            }
            let _ = TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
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
            lpszClassName: CLASS,
            ..Default::default()
        };
        RegisterClassExW(&class);
        CreateWindowExW(
            WINDOW_EX_STYLE::default(),
            CLASS,
            wl!("Open0"),
            STYLE,
            CW_USEDEFAULT,
            CW_USEDEFAULT,
            480,
            680,
            None,
            None,
            Some(instance.into()),
            None,
        )
        .expect("window")
    }
}

fn open_url(url: &str) {
    let u = w(url);
    unsafe {
        ShellExecuteW(None, wl!("open"), u.pcwstr(), None, None, SW_SHOWNORMAL);
    }
}

fn field_text(field: HWND) -> String {
    unsafe {
        let n = GetWindowTextLengthW(field).max(0) as usize;
        let mut buf = vec![0u16; n + 1];
        let got = GetWindowTextW(field, &mut buf).max(0) as usize;
        String::from_utf16_lossy(&buf[..got]).trim().to_string()
    }
}

pub fn data_dir() -> PathBuf {
    let base = std::env::var_os("APPDATA").map(PathBuf::from).unwrap_or_else(|| PathBuf::from("."));
    base.join("Open0")
}

fn show_after_update() -> PathBuf {
    data_dir().join("show-after-update")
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
    fn dpi(&self) -> f32 {
        (unsafe { GetDpiForWindow(self.hwnd) }.max(96)) as f32
    }

    /// DIPs to pixels.
    fn px(&self, v: f32) -> i32 {
        (v * self.dpi() / 96.0).round() as i32
    }

    /// Sizes the window to the design, and the text box's font, for the current DPI.
    fn fit(&mut self) {
        unsafe {
            let dpi = GetDpiForWindow(self.hwnd).max(96);
            let mut r = RECT { left: 0, top: 0, right: self.px(ui::WIDTH), bottom: self.px(ui::HEIGHT) };
            let _ = AdjustWindowRectExForDpi(&mut r, STYLE, false, Default::default(), dpi);
            let _ = SetWindowPos(self.hwnd, None, 0, 0, r.right - r.left, r.bottom - r.top, SWP_NOMOVE | SWP_NOZORDER);

            let mut lf = LOGFONTW {
                lfHeight: -self.px(14.0),
                lfWeight: 400,
                lfQuality: CLEARTYPE_QUALITY,
                ..Default::default()
            };
            for (d, s) in lf.lfFaceName.iter_mut().zip("Segoe UI Variable Text".encode_utf16()) {
                *d = s;
            }
            let font = CreateFontIndirectW(&lf);
            SendMessageW(self.field, WM_SETFONT, Some(WPARAM(font.0 as usize)), Some(LPARAM(1)));
            if !self.field_font.is_invalid() {
                let _ = DeleteObject(self.field_font.into());
            }
            self.field_font = font;
        }
        self.target = None;
        self.field_at = None;
    }

    fn show(&self) {
        unsafe {
            let _ = ShowWindow(self.hwnd, SW_SHOWNORMAL);
            let _ = SetForegroundWindow(self.hwnd);
        }
    }

    fn redraw(&self) {
        unsafe {
            let _ = InvalidateRect(Some(self.hwnd), None, false);
        }
    }

    /// What the window shows: a question first, then a session, then a link, then the page.
    fn screen(&self) -> Screen {
        if self.prompt.is_some() {
            Screen::Allow
        } else if self.snap.session.is_some() {
            Screen::Session
        } else if self.snap.pairing.is_some() || self.busy.is_some() {
            Screen::Link
        } else if self.snap.helper.is_some() {
            Screen::Waiting
        } else {
            match self.page {
                Page::Welcome => Screen::Welcome,
                Page::Home => Screen::Home,
                Page::Settings => Screen::Settings,
                Page::Rename(..) => Screen::Rename,
            }
        }
    }

    fn view(&self) -> ui::View {
        let snap = &self.snap;
        let settings = self.host.settings();
        let kind_of = |name: &str| {
            snap.trusted
                .iter()
                .find(|r| r.name == name)
                .map(|r| ui::Kind::from(&r.kind))
                .unwrap_or_else(|| ui::Kind::guess(name))
        };
        let link = match (&snap.pairing, self.busy) {
            (Some(p), _) => Some(ui::LinkView {
                help: p.access == Access::Help,
                // The web link is the one to send (it's tappable in chats); the QR and
                // "Copy for Add a Mac" keep porthole://, which the apps read directly.
                web: Some(open0_proto::pairing::web_link(&p.url).unwrap_or_else(|| p.url.clone())),
                app_link: true,
                qr: ui::qr(&p.url),
                seconds_left: p.seconds_left,
                copied: self.copied,
                app_copied: self.app_copied,
            }),
            (None, Some(access)) => Some(ui::LinkView {
                help: access == Access::Help,
                web: None,
                app_link: false,
                qr: None,
                seconds_left: 0,
                copied: false,
                app_copied: false,
            }),
            _ => None,
        };
        ui::View {
            screen: self.screen(),
            pc_name: snap.host_name.clone(),
            devices: snap
                .trusted
                .iter()
                .map(|r| ui::Row {
                    name: r.name.clone(),
                    kind: ui::Kind::from(&r.kind),
                    status: if r.connected {
                        "Connected now".into()
                    } else {
                        format!("Last used {}", ago(r.last_used))
                    },
                    connected: r.connected,
                })
                .collect(),
            link,
            helper: snap.helper.clone(),
            prompt: self.prompt.as_ref().map(|(p, at)| ui::Prompt {
                name: p.name.clone(),
                kind: kind_of(&p.name),
                code: p.code.clone(),
                help: p.access == Access::Help,
                seconds_left: PROMPT_TIME.saturating_sub(at.elapsed()).as_secs(),
            }),
            live: snap.session.as_ref().map(|s| ui::Live {
                name: s.device_name.clone(),
                kind: kind_of(&s.device_name),
                help: s.access == Access::Help,
                minutes: self.live_since.map(|t| t.elapsed().as_secs() / 60).unwrap_or(0),
            }),
            open_at_sign_in: crate::startup::is_enabled(),
            mac_shortcuts: settings.command_as_control,
            auto_update: settings.auto_update,
            update: self.update_view(),
            version: env!("CARGO_PKG_VERSION").into(),
            renaming: match &self.page {
                Page::Rename(_, name) => Some(name.clone()),
                _ => None,
            },
            field_text: None,
            hover: self.hover,
            focus: self.focus,
            scroll: self.scroll,
        }
    }

    fn paint(&mut self) {
        unsafe {
            let mut ps = PAINTSTRUCT::default();
            BeginPaint(self.hwnd, &mut ps);
            if self.target.is_none() {
                let mut rc = RECT::default();
                let _ = GetClientRect(self.hwnd, &mut rc);
                let dpi = self.dpi();
                let props = D2D1_RENDER_TARGET_PROPERTIES { dpiX: dpi, dpiY: dpi, ..Default::default() };
                let hprops = D2D1_HWND_RENDER_TARGET_PROPERTIES {
                    hwnd: self.hwnd,
                    pixelSize: D2D_SIZE_U { width: (rc.right - rc.left) as u32, height: (rc.bottom - rc.top) as u32 },
                    presentOptions: D2D1_PRESENT_OPTIONS_NONE,
                };
                match self.kit.d2d.CreateHwndRenderTarget(&props, &hprops) {
                    Ok(t) => self.target = Some(t),
                    Err(e) => log::line(&format!("render target: {e}")),
                }
            }
            if let Some(t) = self.target.clone() {
                let view = self.view();
                t.BeginDraw();
                let frame = ui::paint(&self.kit, &t, &view);
                if t.EndDraw(None, None).is_err() {
                    // The device was lost (sleep, a driver update): make a new target next time.
                    self.target = None;
                    self.redraw();
                }
                if let Ok(f) = frame {
                    self.frame = f;
                }
            }
            let _ = EndPaint(self.hwnd, &ps);
        }
        self.place_field();
    }

    /// Puts the text box where the screen drew its field, or hides it.
    fn place_field(&mut self) {
        let at = self.frame.field.map(|r| RECT {
            left: self.px(r.x),
            top: self.px(r.y),
            right: self.px(r.x + r.w),
            bottom: self.px(r.y + r.h),
        });
        if at == self.field_at {
            return;
        }
        let was_shown = self.field_at.is_some();
        self.field_at = at;
        unsafe {
            match at {
                Some(r) => {
                    let _ = MoveWindow(self.field, r.left, r.top, r.right - r.left, r.bottom - r.top, true);
                    let _ = ShowWindow(self.field, SW_SHOW);
                    if !was_shown {
                        let _ = SetFocus(Some(self.field));
                        SendMessageW(self.field, EM_SETSEL, Some(WPARAM(0)), Some(LPARAM(-1)));
                    }
                }
                None => {
                    let _ = ShowWindow(self.field, SW_HIDE);
                    let _ = SetFocus(Some(self.hwnd));
                }
            }
        }
    }

    fn set_field(&self, text: &str) {
        let t = w(text);
        unsafe {
            let _ = SetWindowTextW(self.field, t.pcwstr());
        }
    }

    /// Nobody is connected, asking or about to: a good time to update.
    fn idle(&self) -> bool {
        self.snap.session.is_none()
            && self.snap.sessions.is_empty()
            && self.snap.helper.is_none()
            && self.snap.pairing.is_none()
            && self.prompt.is_none()
            && self.busy.is_none()
    }

    fn check_updates(&mut self) {
        self.update = UpdateState::Checking;
        self.next_check = Instant::now() + UPDATE_EVERY;
        std::thread::spawn(|| {
            let state = match update::check() {
                Ok(None) => UpdateState::UpToDate(open0_host::store::now_secs()),
                Ok(Some(r)) => {
                    log::line(&format!("update {} found", r.version));
                    match update::download(&r) {
                        Ok(path) => UpdateState::Ready(r, path),
                        Err(e) => UpdateState::Failed(e),
                    }
                }
                Err(e) => UpdateState::Failed(e),
            };
            post(UiEvent::Update(state));
        });
    }

    fn install(&mut self, r: &update::Release, path: &std::path::Path) {
        log::line(&format!("installing {}", r.version));
        let visible = unsafe { IsWindowVisible(self.hwnd) }.as_bool();
        if visible {
            let _ = std::fs::write(show_after_update(), b"");
        }
        match update::install(path) {
            Ok(()) => {
                self.update = UpdateState::Installing(r.version.clone());
                self.quit();
            }
            Err(e) => {
                let _ = std::fs::remove_file(show_after_update());
                self.update = UpdateState::Failed(e);
            }
        }
    }

    /// Checks daily, and installs a downloaded update once nobody is connected.
    fn tend_updates(&mut self) {
        if !self.host.settings().auto_update {
            return;
        }
        match self.update.clone() {
            UpdateState::Ready(r, path) if self.idle() => self.install(&r, &path),
            UpdateState::Checking | UpdateState::Installing(_) | UpdateState::Ready(..) => {}
            _ if Instant::now() >= self.next_check => self.check_updates(),
            _ => {}
        }
    }

    fn update_view(&self) -> ui::UpdateView {
        let version = env!("CARGO_PKG_VERSION");
        let auto = self.host.settings().auto_update;
        match &self.update {
            UpdateState::Unchecked => ui::UpdateView {
                title: format!("Open0 {version}"),
                detail: if auto { "Checks for updates every day".into() } else { "Not checked yet".into() },
                ready: false,
                button: Some("Check now".into()),
            },
            UpdateState::Checking => ui::UpdateView {
                title: "Checking for updates…".into(),
                detail: "Looking at open0dev/open0 on GitHub".into(),
                ready: false,
                button: None,
            },
            UpdateState::UpToDate(at) => ui::UpdateView {
                title: "Up to date".into(),
                detail: format!("Checked {}", ago(*at)),
                ready: false,
                button: Some("Check now".into()),
            },
            UpdateState::Ready(r, _) => ui::UpdateView {
                title: format!("Open0 {} is ready", r.version),
                detail: if auto {
                    "Installs when no one is connected, or now".into()
                } else {
                    "Install it when you're ready".into()
                },
                ready: true,
                button: Some("Update now".into()),
            },
            UpdateState::Installing(v) => ui::UpdateView {
                title: format!("Installing Open0 {v}…"),
                detail: "Open0 starts again in a moment".into(),
                ready: false,
                button: None,
            },
            UpdateState::Failed(e) => ui::UpdateView {
                title: "Couldn't check for updates".into(),
                detail: e.clone(),
                ready: false,
                button: Some("Try again".into()),
            },
        }
    }

    fn refresh(&mut self) {
        self.snap = self.host.snapshot();
        self.tend_updates();
        let snap = &self.snap;
        if snap.pairing.is_none() {
            self.copied = false;
            self.app_copied = false;
        }
        match (&snap.session, self.live_since) {
            (Some(_), None) => self.live_since = Some(Instant::now()),
            (None, Some(_)) => self.live_since = None,
            _ => {}
        }
        if self.prompt.as_ref().is_some_and(|(_, at)| at.elapsed() >= PROMPT_TIME) {
            self.prompt = None;
        }
        let screen = self.screen();
        if self.last_screen != Some(screen) {
            self.last_screen = Some(screen);
            self.focus = None;
            self.hover = None;
        }
        let max = self.frame.list.map(|(r, full)| (full - r.h).max(0.0)).unwrap_or(0.0);
        self.scroll = self.scroll.clamp(0.0, max);
        let tip = match &self.snap.session {
            Some(s) => format!("Open0: {} is connected", s.device_name),
            None => "Open0".into(),
        };
        tray::update(self.hwnd, WM_APP_TRAY, self.icon, &tip);
        self.redraw();
    }

    fn open_link(&mut self, access: Access) {
        self.busy = Some(access);
        self.refresh();
        let host = self.host.clone();
        std::thread::spawn(move || {
            let r = host.open_pairing(access).map_err(|e| e.to_string());
            post(UiEvent::LinkReady(r));
        });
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
            UiEvent::Update(state) => {
                if let UpdateState::Failed(e) = &state {
                    log::line(&format!("update: {e}"));
                }
                self.update = state;
                self.refresh();
            }
            UiEvent::Engine(Event::Error(text)) => {
                self.refresh();
                message(Some(self.hwnd), &text, MB_ICONWARNING | MB_OK);
            }
            UiEvent::Engine(Event::PairingRequest(p)) => {
                self.prompt = Some((p, Instant::now()));
                self.refresh();
                self.show();
                unsafe {
                    let _ = FlashWindow(self.hwnd, true);
                }
            }
            UiEvent::LinkReady(result) => {
                self.busy = None;
                self.refresh();
                if let Err(e) = result {
                    message(
                        Some(self.hwnd),
                        &format!("Couldn't make a link. Check the internet connection.\n\n{e}"),
                        MB_ICONWARNING | MB_OK,
                    );
                }
            }
        }
    }

    fn act(&mut self, a: Action) {
        match a {
            Action::Help => self.open_link(Access::Help),
            Action::Connect => self.open_link(Access::Trusted),
            Action::Back => match self.screen() {
                Screen::Link => self.act(Action::Cancel),
                Screen::Allow => self.act(Action::Deny),
                _ => self.page = Page::Home,
            },
            Action::Cancel => {
                self.host.cancel_pairing();
                self.busy = None;
            }
            Action::CopyLink | Action::CopyAppLink => {
                if let Some(p) = &self.snap.pairing {
                    let text = match a {
                        Action::CopyLink => open0_proto::pairing::web_link(&p.url).unwrap_or_else(|| p.url.clone()),
                        _ => p.url.clone(),
                    };
                    if set_clipboard(self.hwnd, &text) {
                        self.copied = a == Action::CopyLink;
                        self.app_copied = a == Action::CopyAppLink;
                    }
                }
            }
            Action::EndHelp => self.host.end_help(),
            Action::Allow | Action::Deny => {
                if let Some((p, _)) = self.prompt.take() {
                    self.host.answer_pairing(p.id, a == Action::Allow);
                }
            }
            Action::Disconnect => self.host.disconnect(),
            Action::Remove(i) => {
                let Some(row) = self.snap.trusted.get(i).cloned() else { return };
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
            Action::RenameDevice(i) => {
                let Some(row) = self.snap.trusted.get(i).cloned() else { return };
                self.set_field(&row.name);
                self.page = Page::Rename(row.id, row.name);
            }
            Action::Settings => {
                self.set_field(&self.snap.host_name.clone());
                self.page = Page::Settings;
            }
            Action::SaveName => {
                let name = field_text(self.field);
                self.host.rename_host(&name);
                self.page = Page::Home;
            }
            Action::SaveRename => {
                let name = field_text(self.field);
                if let Page::Rename(id, _) = &self.page {
                    if !name.is_empty() {
                        self.host.rename_device(id, &name);
                    }
                }
                self.page = Page::Home;
            }
            Action::ToggleSignIn => self.set_open_at_sign_in(!crate::startup::is_enabled()),
            Action::ToggleShortcuts => self.host.update_settings(|s| s.command_as_control = !s.command_as_control),
            Action::ToggleAutoUpdate => self.host.update_settings(|s| s.auto_update = !s.auto_update),
            Action::Update => match self.update.clone() {
                UpdateState::Ready(r, path) => self.install(&r, &path),
                UpdateState::Checking | UpdateState::Installing(_) => {}
                _ => self.check_updates(),
            },
            Action::Privacy => open_url("https://open0.dev/privacy"),
            Action::Support => open_url("https://open0.dev/support"),
            Action::WelcomeYes | Action::WelcomeNo => {
                self.set_open_at_sign_in(a == Action::WelcomeYes);
                self.page = Page::Home;
            }
        }
        self.refresh();
    }

    fn dip(&self, lparam: LPARAM) -> (f32, f32) {
        let x = (lparam.0 & 0xFFFF) as i16 as f32;
        let y = ((lparam.0 >> 16) & 0xFFFF) as i16 as f32;
        let k = 96.0 / self.dpi();
        (x * k, y * k)
    }

    fn hit_at(&self, x: f32, y: f32) -> Option<usize> {
        // The device list's rows are clipped: ignore their buttons outside it.
        self.frame.hits.iter().rposition(|(r, a)| {
            let inside_list = match (a, self.frame.list) {
                (Action::Remove(_) | Action::RenameDevice(_), Some((l, _))) => l.contains(x, y),
                _ => true,
            };
            r.contains(x, y) && inside_list
        })
    }

    fn mouse_move(&mut self, lparam: LPARAM) {
        let (x, y) = self.dip(lparam);
        let hover = self.hit_at(x, y);
        if hover != self.hover {
            self.hover = hover;
            self.redraw();
        }
        unsafe {
            let mut t = TRACKMOUSEEVENT {
                cbSize: std::mem::size_of::<TRACKMOUSEEVENT>() as u32,
                dwFlags: TME_LEAVE,
                hwndTrack: self.hwnd,
                dwHoverTime: 0,
            };
            let _ = TrackMouseEvent(&mut t);
        }
    }

    fn click(&mut self, lparam: LPARAM) {
        let (x, y) = self.dip(lparam);
        if let Some(i) = self.hit_at(x, y) {
            let a = self.frame.hits[i].1;
            self.act(a);
        }
    }

    fn wheel(&mut self, wparam: WPARAM) {
        let delta = ((wparam.0 >> 16) & 0xFFFF) as i16 as f32;
        if let Some((r, full)) = self.frame.list {
            self.scroll = (self.scroll - delta / 120.0 * 48.0).clamp(0.0, (full - r.h).max(0.0));
            self.redraw();
        }
    }

    /// Tab moves between controls (and the text box), Enter and Space press, Escape goes back.
    /// Returns whether the key was used.
    fn key(&mut self, key: VIRTUAL_KEY, in_field: bool) -> bool {
        let n = self.frame.hits.len();
        let has_field = self.frame.field.is_some();
        match key {
            VK_TAB => {
                let back = unsafe { GetKeyState(VK_SHIFT.0 as i32) } < 0;
                // Stops: the text box (if any) as -1, then each control.
                let current: i32 = if in_field {
                    -1
                } else {
                    self.focus.map(|i| i as i32).unwrap_or(if back { n as i32 } else { -2 })
                };
                let first = if has_field { -1 } else { 0 };
                let mut next = if back { current - 1 } else { current + 1 };
                if next < first {
                    next = n as i32 - 1;
                }
                if next >= n as i32 {
                    next = first;
                }
                if next == -1 {
                    self.focus = None;
                    unsafe {
                        let _ = SetFocus(Some(self.field));
                        SendMessageW(self.field, EM_SETSEL, Some(WPARAM(0)), Some(LPARAM(-1)));
                    }
                } else if n > 0 {
                    self.focus = Some(next as usize);
                    unsafe {
                        let _ = SetFocus(Some(self.hwnd));
                    }
                }
                self.redraw();
                true
            }
            VK_RETURN | VK_SPACE => {
                if in_field {
                    if key == VK_RETURN {
                        match self.screen() {
                            Screen::Settings => self.act(Action::SaveName),
                            Screen::Rename => self.act(Action::SaveRename),
                            _ => return false,
                        }
                        return true;
                    }
                    return false;
                }
                if let Some(a) = self.focus.and_then(|i| self.frame.hits.get(i)).map(|h| h.1) {
                    self.act(a);
                    true
                } else {
                    false
                }
            }
            VK_ESCAPE => match self.screen() {
                Screen::Settings | Screen::Rename | Screen::Link | Screen::Allow => {
                    self.act(Action::Back);
                    true
                }
                _ => false,
            },
            _ => false,
        }
    }

    /// Closing the window ends Get Help and any open link. It stays in the tray while trusted
    /// devices can connect; otherwise it quits.
    fn close(&mut self) {
        if let Some((p, _)) = self.prompt.take() {
            self.host.answer_pairing(p.id, false);
        }
        self.host.end_help();
        self.host.cancel_pairing();
        self.busy = None;
        if matches!(self.page, Page::Welcome) {
            self.set_open_at_sign_in(false);
        }
        self.page = Page::Home;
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
            let id = (wparam.0 & 0xFFFF) as u32;
            with_app(|a| match id {
                tray::MENU_OPEN => a.show(),
                tray::MENU_SIGN_IN => a.act(Action::ToggleSignIn),
                tray::MENU_QUIT => a.quit(),
                _ => {}
            });
            LRESULT(0)
        }
        WM_PAINT => {
            if with_app(|a| a.paint()).is_none() {
                // Busy behind a message box: let Windows validate it, and draw once it closes.
                return DefWindowProcW(hwnd, msg, wparam, lparam);
            }
            LRESULT(0)
        }
        WM_ERASEBKGND => LRESULT(1),
        WM_MOUSEMOVE => {
            with_app(|a| a.mouse_move(lparam));
            LRESULT(0)
        }
        WM_MOUSELEAVE => {
            with_app(|a| {
                if a.hover.take().is_some() {
                    a.redraw();
                }
            });
            LRESULT(0)
        }
        WM_LBUTTONDOWN => {
            let _ = SetFocus(Some(hwnd));
            LRESULT(0)
        }
        WM_LBUTTONUP => {
            with_app(|a| a.click(lparam));
            LRESULT(0)
        }
        WM_MOUSEWHEEL => {
            with_app(|a| a.wheel(wparam));
            LRESULT(0)
        }
        WM_SETCURSOR if (lparam.0 & 0xFFFF) as u32 == HTCLIENT => {
            let hand = with_app(|a| a.hover.is_some()).unwrap_or(false);
            let _ = SetCursor(LoadCursorW(None, if hand { IDC_HAND } else { IDC_ARROW }).ok());
            LRESULT(1)
        }
        WM_KEYDOWN => {
            let key = VIRTUAL_KEY(wparam.0 as u16);
            if with_app(|a| a.key(key, false)).unwrap_or(false) {
                return LRESULT(0);
            }
            DefWindowProcW(hwnd, msg, wparam, lparam)
        }
        WM_CTLCOLOREDIT => {
            let hdc = HDC(wparam.0 as *mut _);
            SetTextColor(hdc, COLORREF(0x001A_2608));
            SetBkColor(hdc, COLORREF(0x00FF_FFFF));
            with_app(|a| LRESULT(a.field_brush.0 as isize)).unwrap_or_else(|| DefWindowProcW(hwnd, msg, wparam, lparam))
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
            with_app(|a| {
                a.fit();
                a.redraw();
            });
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
