// SPDX-License-Identifier: Apache-2.0
//! Draws the window with Direct2D and DirectWrite: one function per screen, from a `View` that
//! holds everything shown. The same code draws into the window and, for `--render-screens`, into
//! PNG files, so the design can be checked on a machine with no one at it.
//!
//! Units are device-independent pixels; the render target's DPI does the scaling.

use std::cell::RefCell;
use std::collections::HashMap;
use windows::core::{w as wl, Result, HSTRING};
use windows::Win32::Graphics::Direct2D::Common::*;
use windows::Win32::Graphics::Direct2D::*;
use windows::Win32::Graphics::DirectWrite::*;
use windows_numerics::Vector2;

pub const WIDTH: f32 = 480.0;
pub const HEIGHT: f32 = 680.0;

// Open0's colours (site/style.css).
const PAPER: u32 = 0xF6FBF8;
const WHITE: u32 = 0xFFFFFF;
const INK: u32 = 0x08261A;
const SOFT: u32 = 0x3B5B4C;
const LINE: u32 = 0xCFE5D9;
const HAIR: u32 = 0xE6F2EB;
const BRAND: u32 = 0x006B47;
const BRAND_HOVER: u32 = 0x00583A;
const MINT: u32 = 0xDDF5E7;
const SKY: u32 = 0xBFEBD3;
const SEA: u32 = 0x053F2B;
const GLOW: u32 = 0x7CF0B8;
const GREEN_TEXT: u32 = 0x0A7A50;
const WASH: u32 = 0xEEF5F1;
const READY: u32 = 0xEAFBF2;
const DANGER: u32 = 0xA1241B;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Screen {
    /// First start: open at sign-in?
    Welcome,
    Home,
    /// A Get Help or Connect link is open (or being made).
    Link,
    /// Get Help paired; waiting for the helper's first connection.
    Waiting,
    Allow,
    Session,
    Settings,
    Rename,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    Phone,
    Tablet,
    Laptop,
    Desktop,
}

impl Kind {
    pub fn from(kind: &str) -> Kind {
        match kind {
            "iphone" | "phone" => Kind::Phone,
            "ipad" | "tablet" => Kind::Tablet,
            "macbook" | "laptop" | "mac" => Kind::Laptop,
            _ => Kind::Desktop,
        }
    }

    /// For a device known only by name.
    pub fn guess(name: &str) -> Kind {
        let n = name.to_lowercase();
        if n.contains("ipad") {
            Kind::Tablet
        } else if n.contains("mac") {
            Kind::Laptop
        } else if n.contains("iphone") || n.contains("phone") {
            Kind::Phone
        } else {
            Kind::Desktop
        }
    }
}

#[derive(Clone, Debug)]
pub struct Row {
    pub name: String,
    pub kind: Kind,
    pub status: String,
    pub connected: bool,
}

#[derive(Clone, Debug)]
pub struct LinkView {
    pub help: bool,
    /// The link to send; None while it's being made.
    pub web: Option<String>,
    /// Offer "Copy for Add a Mac" (the porthole:// link) too, when `web` is a web link.
    pub app_link: bool,
    /// QR modules, row by row, and the side length.
    pub qr: Option<(Vec<bool>, usize)>,
    pub seconds_left: u64,
    pub copied: bool,
    pub app_copied: bool,
}

#[derive(Clone, Debug)]
pub struct Prompt {
    pub name: String,
    pub kind: Kind,
    pub code: String,
    pub help: bool,
    pub seconds_left: u64,
}

#[derive(Clone, Debug)]
pub struct Live {
    pub name: String,
    pub kind: Kind,
    pub help: bool,
    pub minutes: u64,
}

#[derive(Clone, Debug, Default)]
pub struct UpdateView {
    /// One line under the version, e.g. "Up to date" or "Open0 0.1.1 is ready".
    pub title: String,
    pub detail: String,
    pub ready: bool,
    /// The button: "Update now" or "Check now"; none while checking.
    pub button: Option<String>,
}

#[derive(Clone, Debug)]
pub struct View {
    pub screen: Screen,
    pub pc_name: String,
    pub devices: Vec<Row>,
    pub link: Option<LinkView>,
    pub helper: Option<String>,
    pub prompt: Option<Prompt>,
    pub live: Option<Live>,
    pub open_at_sign_in: bool,
    pub mac_shortcuts: bool,
    pub auto_update: bool,
    pub update: UpdateView,
    pub version: String,
    /// The device being renamed.
    pub renaming: Option<String>,
    /// What the text field holds, when drawn without a real one (screenshots).
    pub field_text: Option<String>,
    pub hover: Option<usize>,
    pub focus: Option<usize>,
    /// Pixels the device list is scrolled.
    pub scroll: f32,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Action {
    Help,
    Connect,
    Back,
    CopyLink,
    CopyAppLink,
    Cancel,
    EndHelp,
    Allow,
    Deny,
    Disconnect,
    Remove(usize),
    RenameDevice(usize),
    Settings,
    SaveName,
    ToggleSignIn,
    ToggleShortcuts,
    ToggleAutoUpdate,
    Update,
    Privacy,
    Support,
    WelcomeYes,
    WelcomeNo,
    SaveRename,
}

#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Rect {
    pub x: f32,
    pub y: f32,
    pub w: f32,
    pub h: f32,
}

impl Rect {
    pub fn new(x: f32, y: f32, w: f32, h: f32) -> Self {
        Rect { x, y, w, h }
    }
    pub fn contains(&self, x: f32, y: f32) -> bool {
        x >= self.x && y >= self.y && x < self.x + self.w && y < self.y + self.h
    }
    fn d2d(&self) -> D2D_RECT_F {
        D2D_RECT_F { left: self.x, top: self.y, right: self.x + self.w, bottom: self.y + self.h }
    }
}

/// What a drawn frame left behind: where each control is, and where the text field goes.
#[derive(Default)]
pub struct Frame {
    pub hits: Vec<(Rect, Action)>,
    pub field: Option<Rect>,
    /// The device list's visible area and its full height, for scrolling.
    pub list: Option<(Rect, f32)>,
}

fn color(rgb: u32) -> D2D1_COLOR_F {
    D2D1_COLOR_F {
        r: ((rgb >> 16) & 0xFF) as f32 / 255.0,
        g: ((rgb >> 8) & 0xFF) as f32 / 255.0,
        b: (rgb & 0xFF) as f32 / 255.0,
        a: 1.0,
    }
}

fn v(x: f32, y: f32) -> Vector2 {
    Vector2 { X: x, Y: y }
}

#[derive(Clone, Copy, PartialEq, Eq, Hash)]
pub struct Font {
    size: u32,
    weight: i32,
    mono: bool,
}

const fn font(size: u32, weight: i32) -> Font {
    Font { size, weight, mono: false }
}
const SMALL: Font = font(12, 400);
const BODY: Font = font(14, 400);
const BODY_B: Font = font(14, 600);
const LABEL: Font = font(13, 400);
const LABEL_B: Font = font(13, 600);
const BUTTON: Font = font(15, 600);
const CARD: Font = font(17, 600);
const H1: Font = font(22, 600);
const H1_BIG: Font = font(24, 600);
const DIGIT: Font = font(36, 600);
const MONO: Font = Font { size: 13, weight: 400, mono: true };

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Align {
    Left,
    Center,
}

/// Direct2D and DirectWrite factories, made once.
pub struct Kit {
    pub d2d: ID2D1Factory,
    dw: IDWriteFactory,
    formats: RefCell<HashMap<Font, IDWriteTextFormat>>,
}

impl Kit {
    pub fn new() -> Result<Kit> {
        unsafe {
            let d2d: ID2D1Factory = D2D1CreateFactory(D2D1_FACTORY_TYPE_SINGLE_THREADED, None)?;
            let dw: IDWriteFactory = DWriteCreateFactory(DWRITE_FACTORY_TYPE_SHARED)?;
            Ok(Kit { d2d, dw, formats: RefCell::new(HashMap::new()) })
        }
    }

    fn format(&self, f: Font) -> Result<IDWriteTextFormat> {
        if let Some(x) = self.formats.borrow().get(&f) {
            return Ok(x.clone());
        }
        let family = if f.mono { wl!("Cascadia Mono") } else { wl!("Segoe UI Variable Text") };
        let x = unsafe {
            self.dw.CreateTextFormat(
                family,
                None,
                DWRITE_FONT_WEIGHT(f.weight),
                DWRITE_FONT_STYLE_NORMAL,
                DWRITE_FONT_STRETCH_NORMAL,
                f.size as f32,
                wl!("en-us"),
            )?
        };
        self.formats.borrow_mut().insert(f, x.clone());
        Ok(x)
    }
}

/// Draws one frame onto a render target.
pub struct Painter<'a> {
    kit: &'a Kit,
    rt: &'a ID2D1RenderTarget,
    brush: ID2D1SolidColorBrush,
    view: &'a View,
    frame: Frame,
}

impl<'a> Painter<'a> {
    fn fill(&self, rgb: u32) -> &ID2D1SolidColorBrush {
        unsafe { self.brush.SetColor(&color(rgb)) };
        &self.brush
    }

    fn rect(&self, r: Rect, rgb: u32) {
        unsafe { self.rt.FillRectangle(&r.d2d(), self.fill(rgb)) };
    }

    fn round(&self, r: Rect, radius: f32, rgb: u32) {
        let rr = D2D1_ROUNDED_RECT { rect: r.d2d(), radiusX: radius, radiusY: radius };
        unsafe { self.rt.FillRoundedRectangle(&rr, self.fill(rgb)) };
    }

    fn outline(&self, r: Rect, radius: f32, rgb: u32, width: f32) {
        let half = width / 2.0;
        let rr = D2D1_ROUNDED_RECT {
            rect: Rect::new(r.x + half, r.y + half, r.w - width, r.h - width).d2d(),
            radiusX: radius,
            radiusY: radius,
        };
        unsafe { self.rt.DrawRoundedRectangle(&rr, self.fill(rgb), width, None) };
    }

    fn line(&self, x0: f32, y0: f32, x1: f32, y1: f32, rgb: u32, width: f32) {
        unsafe { self.rt.DrawLine(v(x0, y0), v(x1, y1), self.fill(rgb), width, None) };
    }

    fn circle(&self, x: f32, y: f32, r: f32, rgb: u32) {
        let e = D2D1_ELLIPSE { point: v(x, y), radiusX: r, radiusY: r };
        unsafe { self.rt.FillEllipse(&e, self.fill(rgb)) };
    }

    fn ring(&self, x: f32, y: f32, r: f32, rgb: u32, width: f32) {
        let e = D2D1_ELLIPSE { point: v(x, y), radiusX: r, radiusY: r };
        unsafe { self.rt.DrawEllipse(&e, self.fill(rgb), width, None) };
    }

    fn layout(&self, s: &str, f: Font, w: f32, align: Align) -> Option<IDWriteTextLayout> {
        let format = self.kit.format(f).ok()?;
        let text: Vec<u16> = s.encode_utf16().collect();
        unsafe {
            let l = self.kit.dw.CreateTextLayout(&text, &format, w.max(1.0), 10_000.0).ok()?;
            let _ = l.SetTextAlignment(if align == Align::Center {
                DWRITE_TEXT_ALIGNMENT_CENTER
            } else {
                DWRITE_TEXT_ALIGNMENT_LEADING
            });
            Some(l)
        }
    }

    /// Draws wrapped text and returns its height.
    #[allow(clippy::too_many_arguments)]
    fn text(&self, s: &str, x: f32, y: f32, w: f32, f: Font, rgb: u32, align: Align) -> f32 {
        let Some(l) = self.layout(s, f, w, align) else { return 0.0 };
        unsafe {
            let mut m = DWRITE_TEXT_METRICS::default();
            let _ = l.GetMetrics(&mut m);
            self.rt.DrawTextLayout(v(x, y), &l, self.fill(rgb), D2D1_DRAW_TEXT_OPTIONS_NONE);
            m.height
        }
    }

    /// Height of text without drawing it.
    fn measure(&self, s: &str, w: f32, f: Font) -> f32 {
        let Some(l) = self.layout(s, f, w, Align::Left) else { return 0.0 };
        let mut m = DWRITE_TEXT_METRICS::default();
        unsafe {
            let _ = l.GetMetrics(&mut m);
        }
        m.height
    }

    /// Text centred vertically in a box.
    fn label(&self, s: &str, r: Rect, f: Font, rgb: u32, align: Align) {
        let h = self.measure(s, r.w, f);
        self.text(s, r.x, r.y + (r.h - h) / 2.0, r.w, f, rgb, align);
    }

    fn hit(&mut self, r: Rect, a: Action) -> (bool, bool) {
        let i = self.frame.hits.len();
        self.frame.hits.push((r, a));
        (self.view.hover == Some(i), self.view.focus == Some(i))
    }

    fn focus_ring(&self, r: Rect, radius: f32) {
        self.outline(Rect::new(r.x - 3.0, r.y - 3.0, r.w + 6.0, r.h + 6.0), radius + 3.0, 0x0A8A5C, 2.0);
    }

    /// A filled button.
    fn primary(&mut self, s: &str, r: Rect, a: Action) {
        let (hover, focus) = self.hit(r, a);
        self.round(r, 10.0, if hover { BRAND_HOVER } else { BRAND });
        self.label(s, r, BUTTON, WHITE, Align::Center);
        if focus {
            self.focus_ring(r, 10.0);
        }
    }

    /// An outlined button.
    fn secondary(&mut self, s: &str, r: Rect, a: Action, f: Font, text: u32) {
        let (hover, focus) = self.hit(r, a);
        self.round(r, 8.0, if hover { WASH } else { WHITE });
        self.outline(r, 8.0, LINE, 1.0);
        self.label(s, r, f, text, Align::Center);
        if focus {
            self.focus_ring(r, 8.0);
        }
    }

    /// Text that acts like a link.
    fn link(&mut self, s: &str, x: f32, y: f32, f: Font, a: Action) -> f32 {
        let w = self.text_width(s, f) + 4.0;
        let h = self.measure(s, 400.0, f);
        let r = Rect::new(x - 2.0, y - 2.0, w, h + 4.0);
        let (hover, focus) = self.hit(r, a);
        self.text(s, x, y, w, f, if hover { BRAND_HOVER } else { BRAND }, Align::Left);
        self.line(x, y + h, x + w - 4.0, y + h, if hover { BRAND_HOVER } else { BRAND }, 1.0);
        if focus {
            self.focus_ring(r, 4.0);
        }
        w
    }

    fn text_width(&self, s: &str, f: Font) -> f32 {
        let Some(l) = self.layout(s, f, 10_000.0, Align::Left) else { return 0.0 };
        let mut m = DWRITE_TEXT_METRICS::default();
        unsafe {
            let _ = l.GetMetrics(&mut m);
        }
        m.widthIncludingTrailingWhitespace
    }

    fn icon_button(&mut self, r: Rect, a: Action, draw: impl Fn(&Self, f32, f32, u32)) {
        let (hover, focus) = self.hit(r, a);
        if hover {
            self.round(r, 6.0, WASH);
        }
        draw(self, r.x + r.w / 2.0, r.y + r.h / 2.0, SOFT);
        if focus {
            self.focus_ring(r, 6.0);
        }
    }

    // MARK: Icons (centre x, y)

    fn pencil(&self, x: f32, y: f32, rgb: u32) {
        self.line(x - 5.0, y + 5.0, x + 4.0, y - 4.0, rgb, 1.5);
        self.line(x + 2.0, y - 6.0, x + 6.0, y - 2.0, rgb, 1.5);
        self.line(x - 6.0, y + 6.0, x - 5.0, y + 3.0, rgb, 1.5);
        self.line(x - 6.0, y + 6.0, x - 3.0, y + 5.0, rgb, 1.5);
    }

    fn chevron_left(&self, x: f32, y: f32, rgb: u32) {
        self.line(x + 2.5, y - 5.0, x - 2.5, y, rgb, 1.7);
        self.line(x - 2.5, y, x + 2.5, y + 5.0, rgb, 1.7);
    }

    fn device(&self, kind: Kind, x: f32, y: f32, s: f32, rgb: u32) {
        let k = s / 18.0;
        match kind {
            Kind::Phone => {
                self.outline(Rect::new(x - 5.0 * k, y - 9.0 * k, 10.0 * k, 18.0 * k), 2.5 * k, rgb, 1.5);
                self.line(x - 1.5 * k, y + 6.0 * k, x + 1.5 * k, y + 6.0 * k, rgb, 1.5);
            }
            Kind::Tablet => {
                self.outline(Rect::new(x - 7.0 * k, y - 9.0 * k, 14.0 * k, 18.0 * k), 2.0 * k, rgb, 1.5);
                self.line(x - 1.5 * k, y + 6.0 * k, x + 1.5 * k, y + 6.0 * k, rgb, 1.5);
            }
            Kind::Laptop => {
                self.outline(Rect::new(x - 7.0 * k, y - 7.0 * k, 14.0 * k, 10.0 * k), 1.5 * k, rgb, 1.5);
                self.line(x - 9.0 * k, y + 6.0 * k, x + 9.0 * k, y + 6.0 * k, rgb, 1.5);
            }
            Kind::Desktop => {
                self.outline(Rect::new(x - 8.0 * k, y - 8.0 * k, 16.0 * k, 11.0 * k), 1.5 * k, rgb, 1.5);
                self.line(x, y + 3.0 * k, x, y + 7.0 * k, rgb, 1.5);
                self.line(x - 4.0 * k, y + 7.5 * k, x + 4.0 * k, y + 7.5 * k, rgb, 1.5);
            }
        }
    }

    fn people(&self, x: f32, y: f32, rgb: u32) {
        self.ring(x - 4.0, y - 4.0, 3.5, rgb, 1.6);
        self.line(x - 11.0, y + 9.0, x - 8.0, y + 3.0, rgb, 1.6);
        self.line(x - 8.0, y + 3.0, x, y + 3.0, rgb, 1.6);
        self.line(x, y + 3.0, x + 3.0, y + 9.0, rgb, 1.6);
        self.line(x + 6.0, y - 7.0, x + 7.5, y - 3.5, rgb, 1.6);
        self.line(x + 7.5, y - 3.5, x + 6.0, y, rgb, 1.6);
        self.line(x + 9.5, y - 9.5, x + 12.0, y - 3.5, rgb, 1.6);
        self.line(x + 12.0, y - 3.5, x + 9.5, y + 2.5, rgb, 1.6);
    }

    fn check_screen(&self, x: f32, y: f32, rgb: u32) {
        self.outline(Rect::new(x - 11.0, y - 9.0, 22.0, 15.0), 2.0, rgb, 1.6);
        self.line(x - 5.0, y + 10.0, x + 5.0, y + 10.0, rgb, 1.6);
        self.line(x - 4.0, y - 2.0, x - 1.0, y + 1.0, rgb, 1.8);
        self.line(x - 1.0, y + 1.0, x + 4.5, y - 4.5, rgb, 1.8);
    }

    // MARK: Pieces

    fn chrome(&mut self, dark: bool) {
        let v = self.view;
        let bg = if dark { SEA } else { PAPER };
        self.rect(Rect::new(0.0, 0.0, WIDTH, HEIGHT), PAPER);
        self.rect(Rect::new(0.0, 0.0, WIDTH, 8.0), bg);
        let _ = v;
    }

    fn back_title(&mut self, title: &str, y: f32) -> f32 {
        let r = Rect::new(18.0, y, 32.0, 32.0);
        self.icon_button(r, Action::Back, |p, x, y, c| p.chevron_left(x, y, c));
        self.label(title, Rect::new(54.0, y, WIDTH - 78.0, 32.0), H1, INK, Align::Left);
        y + 40.0
    }

    fn footer(&mut self) {
        let y = HEIGHT - 44.0;
        self.line(0.0, y, WIDTH, y, HAIR, 1.0);
        let v = self.view;
        let dot = if v.update.ready { BRAND } else { 0x0A8A5C };
        self.circle(28.0, y + 22.0, 4.0, dot);
        let status = if v.update.title.is_empty() {
            format!("Ready · Open0 {}", v.version)
        } else {
            format!("Ready · Open0 {} · {}", v.version, v.update.title.to_lowercase())
        };
        self.label(&status, Rect::new(40.0, y, 320.0, 44.0), SMALL, SOFT, Align::Left);
        let w = self.text_width("Settings", SMALL);
        self.link("Settings", WIDTH - 24.0 - w, y + 14.0, SMALL, Action::Settings);
    }

    fn section_title(&self, s: &str, y: f32) {
        self.text(&s.to_uppercase(), 24.0, y, 300.0, font(12, 600), SOFT, Align::Left);
    }

    fn toggle(&mut self, title: &str, detail: &str, on: bool, r: Rect, a: Action) {
        let (hover, focus) = self.hit(r, a);
        if hover {
            self.rect(r, 0xF8FCFA);
        }
        let tw = r.w - 90.0;
        let h1 = self.measure(title, tw, BODY);
        let h2 = self.measure(detail, tw, SMALL);
        let top = r.y + (r.h - h1 - h2 - 2.0) / 2.0;
        self.text(title, r.x + 14.0, top, tw, BODY, INK, Align::Left);
        self.text(detail, r.x + 14.0, top + h1 + 2.0, tw, SMALL, SOFT, Align::Left);
        // A switch.
        let s = Rect::new(r.x + r.w - 58.0, r.y + r.h / 2.0 - 11.0, 40.0, 22.0);
        if on {
            self.round(s, 11.0, BRAND);
            self.circle(s.x + 29.0, s.y + 11.0, 7.0, WHITE);
        } else {
            self.round(s, 11.0, WHITE);
            self.outline(s, 11.0, SOFT, 1.2);
            self.circle(s.x + 11.0, s.y + 11.0, 6.0, SOFT);
        }
        if focus {
            self.focus_ring(s, 11.0);
        }
    }

    fn field(&mut self, r: Rect) {
        self.round(r, 8.0, WHITE);
        self.outline(r, 8.0, LINE, 1.0);
        self.rect(Rect::new(r.x + 4.0, r.y + r.h - 2.0, r.w - 8.0, 2.0), BRAND);
        if let Some(t) = &self.view.field_text {
            self.label(t, Rect::new(r.x + 12.0, r.y, r.w - 24.0, r.h), BODY, INK, Align::Left);
        }
        self.frame.field = Some(Rect::new(r.x + 10.0, r.y + 9.0, r.w - 20.0, r.h - 16.0));
    }

    // MARK: Screens

    fn welcome(&mut self) {
        self.chrome(false);
        let mut y = 120.0;
        self.round(Rect::new(WIDTH / 2.0 - 36.0, y, 72.0, 72.0), 20.0, BRAND);
        self.ring(WIDTH / 2.0, y + 36.0, 18.0, SKY, 4.0);
        self.circle(WIDTH / 2.0 + 13.0, y + 22.0, 3.0, GLOW);
        y += 104.0;
        y += self.text("Welcome to Open0", 32.0, y, WIDTH - 64.0, H1_BIG, INK, Align::Center) + 12.0;
        y += self.text(
            "Open Open0 when you sign in to Windows? Then people you trust can connect without you starting it.",
            48.0,
            y,
            WIDTH - 96.0,
            BODY,
            SOFT,
            Align::Center,
        ) + 8.0;
        self.text("You can change this later in Settings.", 48.0, y, WIDTH - 96.0, SMALL, SOFT, Align::Center);
        let half = (WIDTH - 58.0) / 2.0;
        self.secondary("Not now", Rect::new(24.0, HEIGHT - 76.0, half, 48.0), Action::WelcomeNo, BUTTON, INK);
        self.primary("Open at sign-in", Rect::new(34.0 + half, HEIGHT - 76.0, half, 48.0), Action::WelcomeYes);
    }

    fn home(&mut self) {
        self.chrome(false);
        let v = self.view;
        let name_w = self.text_width(&v.pc_name, H1_BIG).min(WIDTH - 100.0);
        self.text(&v.pc_name, 24.0, 22.0, name_w + 4.0, H1_BIG, INK, Align::Left);
        self.icon_button(Rect::new(30.0 + name_w, 24.0, 30.0, 30.0), Action::Settings, |p, x, y, c| p.pencil(x, y, c));
        self.text(
            "This is the name people see on their iPhone, iPad or Mac.",
            24.0,
            58.0,
            WIDTH - 48.0,
            LABEL,
            SOFT,
            Align::Left,
        );

        // Get Help and Connect.
        let w = (WIDTH - 60.0) / 2.0;
        let help = Rect::new(24.0, 96.0, w, 148.0);
        let (hover, focus) = self.hit(help, Action::Help);
        self.round(help, 12.0, if hover { BRAND_HOVER } else { BRAND });
        self.people(help.x + 32.0, help.y + 32.0, SKY);
        self.text("Get Help", help.x + 18.0, help.y + 84.0, w - 36.0, CARD, WHITE, Align::Left);
        self.text(
            "One time. Ends when you disconnect.",
            help.x + 18.0,
            help.y + 108.0,
            w - 36.0,
            SMALL,
            MINT,
            Align::Left,
        );
        if focus {
            self.focus_ring(help, 12.0);
        }
        let connect = Rect::new(36.0 + w, 96.0, w, 148.0);
        let (hover, focus) = self.hit(connect, Action::Connect);
        self.round(connect, 12.0, if hover { WASH } else { WHITE });
        self.outline(connect, 12.0, LINE, 1.0);
        self.check_screen(connect.x + 32.0, connect.y + 32.0, BRAND);
        self.text("Connect", connect.x + 18.0, connect.y + 84.0, w - 36.0, CARD, INK, Align::Left);
        self.text(
            "For someone you trust, any time.",
            connect.x + 18.0,
            connect.y + 108.0,
            w - 36.0,
            SMALL,
            SOFT,
            Align::Left,
        );
        if focus {
            self.focus_ring(connect, 12.0);
        }

        self.section_title("Trusted devices", 272.0);
        let note = "Removed after 30 days unused";
        let nw = self.text_width(note, SMALL);
        self.text(note, WIDTH - 24.0 - nw, 272.0, nw + 2.0, SMALL, SOFT, Align::Left);

        let list = Rect::new(24.0, 296.0, WIDTH - 48.0, HEIGHT - 44.0 - 296.0 - 20.0);
        if v.devices.is_empty() {
            let r = Rect::new(list.x, list.y, list.w, 96.0);
            self.round(r, 12.0, WHITE);
            self.outline(r, 12.0, LINE, 1.0);
            self.label(
                "No trusted devices yet. Use Connect to add someone who can help any time.",
                Rect::new(r.x + 20.0, r.y, r.w - 40.0, r.h),
                LABEL,
                SOFT,
                Align::Center,
            );
        } else {
            let row_h = 62.0;
            let full = row_h * v.devices.len() as f32;
            let h = full.min(list.h);
            let frame = Rect::new(list.x, list.y, list.w, h);
            self.round(frame, 12.0, WHITE);
            unsafe { self.rt.PushAxisAlignedClip(&frame.d2d(), D2D1_ANTIALIAS_MODE_PER_PRIMITIVE) };
            for (i, row) in v.devices.iter().enumerate() {
                let y = list.y + i as f32 * row_h - v.scroll;
                if y + row_h < list.y || y > list.y + h {
                    continue;
                }
                if i > 0 {
                    self.line(list.x, y, list.x + list.w, y, HAIR, 1.0);
                }
                let badge = Rect::new(list.x + 14.0, y + 13.0, 36.0, 36.0);
                self.round(badge, 9.0, if row.connected { MINT } else { WASH });
                self.device(row.kind, badge.x + 18.0, badge.y + 18.0, 18.0, if row.connected { BRAND } else { SOFT });
                let tw = list.w - 64.0 - 132.0;
                self.text(&row.name, list.x + 62.0, y + 13.0, tw, BODY_B, INK, Align::Left);
                self.text(
                    &row.status,
                    list.x + 62.0,
                    y + 33.0,
                    tw,
                    SMALL,
                    if row.connected { GREEN_TEXT } else { SOFT },
                    Align::Left,
                );
                let rename = Rect::new(list.x + list.w - 128.0, y + 15.0, 32.0, 32.0);
                self.icon_button(rename, Action::RenameDevice(i), |p, x, y, c| p.pencil(x, y, c));
                let remove = Rect::new(list.x + list.w - 90.0, y + 16.0, 80.0, 30.0);
                self.secondary("Remove", remove, Action::Remove(i), LABEL, INK);
            }
            unsafe { self.rt.PopAxisAlignedClip() };
            self.outline(frame, 12.0, LINE, 1.0);
            self.frame.list = Some((frame, full));
        }
        self.footer();
    }

    fn link_screen(&mut self) {
        self.chrome(false);
        let v = self.view;
        let link = v.link.clone();
        let help = link.as_ref().map(|l| l.help).unwrap_or(true);
        let mut y = self.back_title(if help { "Get Help" } else { "Connect" }, 14.0);
        let intro = if help {
            "Send this link to the person helping you. They open it in Open0 on their iPhone, iPad or Mac."
        } else {
            "Send this link to someone you trust. Once you allow them, they can connect any time Open0 runs."
        };
        y += self.text(intro, 24.0, y, WIDTH - 48.0, BODY, SOFT, Align::Left) + 18.0;

        let card = Rect::new(24.0, y, WIDTH - 48.0, 300.0);
        self.round(card, 14.0, WHITE);
        self.outline(card, 14.0, LINE, 1.0);
        let qr = Rect::new(WIDTH / 2.0 - 84.0, y + 20.0, 168.0, 168.0);
        self.round(qr, 10.0, WHITE);
        self.outline(qr, 10.0, HAIR, 1.0);
        match link.as_ref().and_then(|l| l.qr.as_ref()) {
            Some((modules, side)) => {
                let cell = (qr.w - 20.0) / *side as f32;
                for (i, on) in modules.iter().enumerate() {
                    if *on {
                        let (cx, cy) = (i % side, i / side);
                        // A hair wider than the cell, so there are no seams between modules.
                        self.rect(
                            Rect::new(
                                qr.x + 10.0 + cx as f32 * cell,
                                qr.y + 10.0 + cy as f32 * cell,
                                cell + 0.3,
                                cell + 0.3,
                            ),
                            INK,
                        );
                    }
                }
            }
            None => self.label("Making a link…", qr, LABEL, SOFT, Align::Center),
        }
        self.text(
            "Sitting together? They can scan this in Open0.",
            card.x + 16.0,
            y + 200.0,
            card.w - 32.0,
            SMALL,
            SOFT,
            Align::Center,
        );
        let row = Rect::new(card.x + 20.0, y + 228.0, card.w - 40.0, 40.0);
        let bw = 112.0;
        let field = Rect::new(row.x, row.y, row.w - bw - 8.0, 40.0);
        self.round(field, 8.0, PAPER);
        self.outline(field, 8.0, LINE, 1.0);
        let shown = link.as_ref().and_then(|l| l.web.clone()).map(|u| short_link(&u)).unwrap_or_default();
        self.label(&shown, Rect::new(field.x + 12.0, field.y, field.w - 20.0, 40.0), MONO, INK, Align::Left);
        let copied = link.as_ref().is_some_and(|l| l.copied);
        if link.as_ref().is_some_and(|l| l.web.is_some()) {
            self.primary(
                if copied { "Copied" } else { "Copy link" },
                Rect::new(row.x + row.w - bw, row.y, bw, 40.0),
                Action::CopyLink,
            );
        }
        if link.as_ref().is_some_and(|l| l.web.is_some() && l.app_link) {
            let app =
                if link.as_ref().is_some_and(|l| l.app_copied) { "Copied for Add a Mac" } else { "Copy for Add a Mac" };
            let aw = self.text_width(app, SMALL);
            self.link(app, card.x + card.w / 2.0 - aw / 2.0, y + 276.0, SMALL, Action::CopyAppLink);
        }
        y += 300.0 + 18.0;

        if let Some(l) = &link {
            let mins = format!("{}:{:02}", l.seconds_left / 60, l.seconds_left % 60);
            let text = if l.web.is_some() {
                format!("Waiting for them to open it. The link works once, for {mins}.")
            } else {
                "Making a link…".into()
            };
            self.spinner(34.0, y + 9.0);
            self.text(&text, 52.0, y, WIDTH - 76.0, LABEL, SOFT, Align::Left);
        }

        self.text(
            "Treat this link like a password. Send it in a private chat such as WhatsApp or Messages.",
            24.0,
            HEIGHT - 82.0,
            WIDTH - 48.0,
            SMALL,
            SOFT,
            Align::Left,
        );
        self.link("Cancel", 24.0, HEIGHT - 44.0, BODY, Action::Cancel);
    }

    fn spinner(&self, x: f32, y: f32) {
        self.ring(x, y, 7.0, MINT, 2.2);
        self.line(x, y - 7.0, x + 7.0, y, 0x0A8A5C, 2.2);
    }

    fn waiting(&mut self) {
        self.chrome(false);
        let v = self.view;
        let name = v.helper.clone().unwrap_or_else(|| "Your helper".into());
        self.label("Get Help", Rect::new(24.0, 14.0, WIDTH - 48.0, 32.0), H1, INK, Align::Left);
        let mut y = 94.0;
        self.round(Rect::new(WIDTH / 2.0 - 32.0, y, 64.0, 64.0), 18.0, MINT);
        self.people(WIDTH / 2.0 - 2.0, y + 32.0, BRAND);
        y += 88.0;
        y += self.text(&format!("Waiting for {name} to connect"), 32.0, y, WIDTH - 64.0, H1, INK, Align::Center) + 10.0;
        self.text(
            "You allowed them. Their screen should show this PC in a moment. If they don't connect, help ends on its own.",
            48.0,
            y,
            WIDTH - 96.0,
            BODY,
            SOFT,
            Align::Center,
        );
        self.secondary("End help", Rect::new(24.0, HEIGHT - 76.0, WIDTH - 48.0, 48.0), Action::EndHelp, BUTTON, DANGER);
    }

    fn allow(&mut self) {
        self.chrome(false);
        let Some(p) = self.view.prompt.clone() else { return };
        let mut y = 52.0;
        self.round(Rect::new(WIDTH / 2.0 - 32.0, y, 64.0, 64.0), 18.0, MINT);
        self.device(p.kind, WIDTH / 2.0, y + 32.0, 30.0, BRAND);
        y += 82.0;
        let what =
            if p.help { "wants to see and control this PC" } else { "wants to see and control this PC any time" };
        y += self.text(&format!("{} {what}", p.name), 32.0, y, WIDTH - 64.0, H1, INK, Align::Center) + 10.0;
        y += self.text(
            &format!("Allow only if {} shows the same code. If you weren't expecting this, don't allow.", p.name),
            56.0,
            y,
            WIDTH - 112.0,
            BODY,
            SOFT,
            Align::Center,
        ) + 24.0;
        let digits: Vec<char> = p.code.chars().collect();
        let n = digits.len().max(1) as f32;
        let total = n * 58.0 + (n - 1.0) * 10.0;
        for (i, d) in digits.iter().enumerate() {
            let r = Rect::new(WIDTH / 2.0 - total / 2.0 + i as f32 * 68.0, y, 58.0, 72.0);
            self.round(r, 12.0, WHITE);
            self.outline(r, 12.0, LINE, 1.0);
            self.label(&d.to_string(), r, DIGIT, INK, Align::Center);
        }
        y += 96.0;
        let note =
            if p.help { "Get Help · one time, ends when you disconnect" } else { "Connect · until you remove it" };
        let nw = self.text_width(note, LABEL) + 24.0;
        let pill = Rect::new(WIDTH / 2.0 - nw / 2.0, y, nw, 32.0);
        self.round(pill, 8.0, WASH);
        self.label(note, pill, LABEL, SOFT, Align::Center);

        let half = (WIDTH - 58.0) / 2.0;
        self.secondary("Don't allow", Rect::new(24.0, HEIGHT - 104.0, half, 48.0), Action::Deny, BUTTON, INK);
        self.primary("Allow", Rect::new(34.0 + half, HEIGHT - 104.0, half, 48.0), Action::Allow);
        let left = format!("This question closes in {}:{:02}", p.seconds_left / 60, p.seconds_left % 60);
        self.text(&left, 24.0, HEIGHT - 42.0, WIDTH - 48.0, SMALL, SOFT, Align::Center);
    }

    fn session(&mut self) {
        self.chrome(true);
        let Some(l) = self.view.live.clone() else { return };
        let band = Rect::new(0.0, 0.0, WIDTH, 236.0);
        self.rect(band, SEA);
        self.circle(28.0, 30.0, 4.0, GLOW);
        let since = if l.minutes == 0 { "Live · just now".to_string() } else { format!("Live · {} min", l.minutes) };
        self.text(&since, 40.0, 21.0, 300.0, LABEL, GLOW, Align::Left);
        let badge = Rect::new(24.0, 56.0, 52.0, 52.0);
        self.round(badge, 14.0, 0x0B7A50);
        self.device(l.kind, badge.x + 26.0, badge.y + 26.0, 26.0, MINT);
        let title = format!("{} can see and control this PC", l.name);
        let th = self.measure(&title, WIDTH - 114.0, H1);
        self.text(&title, 90.0, 82.0 - th / 2.0, WIDTH - 114.0, H1, WHITE, Align::Left);
        let r = Rect::new(24.0, 146.0, WIDTH - 48.0, 52.0);
        let (hover, focus) = self.hit(r, Action::Disconnect);
        self.round(r, 12.0, if hover { 0xFFF1EF } else { WHITE });
        self.label("Disconnect", r, font(16, 600), DANGER, Align::Center);
        if focus {
            self.focus_ring(r, 12.0);
        }

        self.section_title("During this session", 262.0);
        let card = Rect::new(24.0, 286.0, WIDTH - 48.0, 156.0);
        self.round(card, 12.0, WHITE);
        self.outline(card, 12.0, LINE, 1.0);
        let items =
            ["Sees your main screen", "Moves the pointer and types", "Can't use windows that need an administrator"];
        for (i, s) in items.iter().enumerate() {
            let y = card.y + i as f32 * 52.0;
            if i > 0 {
                self.line(card.x, y, card.x + card.w, y, HAIR, 1.0);
            }
            let c = if i == 2 { SOFT } else { BRAND };
            self.circle(card.x + 24.0, y + 26.0, 4.0, c);
            self.label(
                s,
                Rect::new(card.x + 44.0, y, card.w - 60.0, 52.0),
                BODY,
                if i == 2 { SOFT } else { INK },
                Align::Left,
            );
        }
        let end = if l.help {
            "Closing this window also ends the help."
        } else {
            "Open0 stays in the system tray while trusted devices can connect."
        };
        self.text(end, 24.0, HEIGHT - 56.0, WIDTH - 48.0, SMALL, SOFT, Align::Left);
    }

    fn settings(&mut self) {
        self.chrome(false);
        let v = self.view;
        let mut y = self.back_title("Settings", 14.0) + 10.0;
        self.text("Name of this PC", 24.0, y, 300.0, LABEL_B, INK, Align::Left);
        y += 24.0;
        self.field(Rect::new(24.0, y, WIDTH - 48.0 - 92.0, 40.0));
        self.secondary("Save", Rect::new(WIDTH - 24.0 - 84.0, y, 84.0, 40.0), Action::SaveName, LABEL_B, INK);
        y += 48.0;
        self.text(
            "Devices see the new name the next time they connect.",
            24.0,
            y,
            WIDTH - 48.0,
            SMALL,
            SOFT,
            Align::Left,
        );
        y += 32.0;

        let card = Rect::new(24.0, y, WIDTH - 48.0, 140.0);
        self.round(card, 12.0, WHITE);
        self.toggle(
            "Open Open0 when I sign in",
            "So trusted devices can connect without you starting it",
            v.open_at_sign_in,
            Rect::new(card.x, card.y, card.w, 70.0),
            Action::ToggleSignIn,
        );
        self.line(card.x, card.y + 70.0, card.x + card.w, card.y + 70.0, HAIR, 1.0);
        self.toggle(
            "Mac shortcuts",
            "Command from a Mac or iPad keyboard works as Ctrl",
            v.mac_shortcuts,
            Rect::new(card.x, card.y + 70.0, card.w, 70.0),
            Action::ToggleShortcuts,
        );
        self.outline(card, 12.0, LINE, 1.0);
        y += 140.0 + 24.0;

        self.section_title("Updates", y);
        y += 24.0;
        let card = Rect::new(24.0, y, WIDTH - 48.0, 140.0);
        self.round(card, 12.0, WHITE);
        let top = Rect::new(card.x, card.y, card.w, 70.0);
        if v.update.ready {
            self.round(top, 12.0, READY);
            self.rect(Rect::new(top.x, top.y + 40.0, top.w, 30.0), READY);
        }
        let bw = if v.update.button.is_some() { 120.0 } else { 0.0 };
        let tw = top.w - 28.0 - bw;
        let h1 = self.measure(&v.update.title, tw, BODY_B);
        let h2 = self.measure(&v.update.detail, tw, SMALL);
        let ty = top.y + (top.h - h1 - h2 - 2.0) / 2.0;
        self.text(&v.update.title, top.x + 14.0, ty, tw, BODY_B, INK, Align::Left);
        self.text(&v.update.detail, top.x + 14.0, ty + h1 + 2.0, tw, SMALL, SOFT, Align::Left);
        if let Some(b) = v.update.button.clone() {
            let r = Rect::new(top.x + top.w - 14.0 - 108.0, top.y + 18.0, 108.0, 34.0);
            if v.update.ready {
                self.primary(&b, r, Action::Update);
            } else {
                self.secondary(&b, r, Action::Update, LABEL_B, INK);
            }
        }
        self.line(card.x, card.y + 70.0, card.x + card.w, card.y + 70.0, HAIR, 1.0);
        self.toggle(
            "Update automatically",
            "Installs new versions from GitHub when no one is connected",
            v.auto_update,
            Rect::new(card.x, card.y + 70.0, card.w, 70.0),
            Action::ToggleAutoUpdate,
        );
        self.outline(card, 12.0, LINE, 1.0);

        let y = HEIGHT - 44.0;
        self.line(0.0, y, WIDTH, y, HAIR, 1.0);
        self.text(&format!("Open0 {}", v.version), 24.0, y + 14.0, 200.0, SMALL, SOFT, Align::Left);
        let hw = self.text_width("Help", SMALL);
        let x = WIDTH - 24.0 - hw;
        self.link("Help", x, y + 14.0, SMALL, Action::Support);
        let pw = self.text_width("Privacy", SMALL);
        self.link("Privacy", x - 18.0 - pw, y + 14.0, SMALL, Action::Privacy);
    }

    fn rename(&mut self) {
        self.chrome(false);
        let v = self.view;
        let name = v.renaming.clone().unwrap_or_default();
        let mut y = self.back_title("Rename device", 14.0) + 10.0;
        y += self.text(
            &format!("A name for {name} on this PC. The device keeps its own name."),
            24.0,
            y,
            WIDTH - 48.0,
            BODY,
            SOFT,
            Align::Left,
        ) + 16.0;
        self.field(Rect::new(24.0, y, WIDTH - 48.0, 40.0));
        let half = (WIDTH - 58.0) / 2.0;
        self.secondary("Cancel", Rect::new(24.0, HEIGHT - 76.0, half, 48.0), Action::Back, BUTTON, INK);
        self.primary("Save", Rect::new(34.0 + half, HEIGHT - 76.0, half, 48.0), Action::SaveRename);
    }
}

/// "https://open0.dev/pair#v=1&…" is long: show its start, then the end of the token.
fn short_link(url: &str) -> String {
    let chars: Vec<char> = url.chars().collect();
    if chars.len() <= 34 {
        return url.into();
    }
    let head: String = chars[..26].iter().collect();
    let tail: String = chars[chars.len() - 5..].iter().collect();
    format!("{head}…{tail}")
}

/// Draws `view` onto `rt`, which must be between BeginDraw and EndDraw.
pub fn paint(kit: &Kit, rt: &ID2D1RenderTarget, view: &View) -> Result<Frame> {
    let brush = unsafe { rt.CreateSolidColorBrush(&color(INK), None)? };
    let mut p = Painter { kit, rt, brush, view, frame: Frame::default() };
    unsafe { rt.Clear(Some(&color(PAPER))) };
    match view.screen {
        Screen::Welcome => p.welcome(),
        Screen::Home => p.home(),
        Screen::Link => p.link_screen(),
        Screen::Waiting => p.waiting(),
        Screen::Allow => p.allow(),
        Screen::Session => p.session(),
        Screen::Settings => p.settings(),
        Screen::Rename => p.rename(),
    }
    Ok(p.frame)
}

/// QR modules for a link, or None if it doesn't fit.
pub fn qr(text: &str) -> Option<(Vec<bool>, usize)> {
    let code = qrcode::QrCode::with_error_correction_level(text, qrcode::EcLevel::M).ok()?;
    let side = code.width();
    let modules = code.to_colors().into_iter().map(|c| c == qrcode::Color::Dark).collect();
    Some((modules, side))
}

/// Writes each screen with sample data to `<dir>/<screen>.png` at 2x, for checking the design.
pub fn render_samples(dir: &std::path::Path) -> Result<()> {
    use windows::Win32::Graphics::Dxgi::Common::{DXGI_FORMAT_B8G8R8A8_UNORM, DXGI_FORMAT_UNKNOWN};
    use windows::Win32::Graphics::Imaging::*;
    use windows::Win32::System::Com::*;

    let _ = std::fs::create_dir_all(dir);
    let kit = Kit::new()?;
    unsafe {
        let _ = CoInitializeEx(None, COINIT_MULTITHREADED);
        let wic: IWICImagingFactory = CoCreateInstance(&CLSID_WICImagingFactory, None, CLSCTX_INPROC_SERVER)?;
        for (name, view) in samples() {
            let (pw, ph) = ((WIDTH * 2.0) as u32, (HEIGHT * 2.0) as u32);
            let bitmap = wic.CreateBitmap(pw, ph, &GUID_WICPixelFormat32bppPBGRA, WICBitmapCacheOnLoad)?;
            let props = D2D1_RENDER_TARGET_PROPERTIES {
                r#type: D2D1_RENDER_TARGET_TYPE_DEFAULT,
                pixelFormat: D2D1_PIXEL_FORMAT {
                    format: DXGI_FORMAT_B8G8R8A8_UNORM,
                    alphaMode: D2D1_ALPHA_MODE_PREMULTIPLIED,
                },
                dpiX: 192.0,
                dpiY: 192.0,
                ..Default::default()
            };
            let rt = kit.d2d.CreateWicBitmapRenderTarget(&bitmap, &props)?;
            rt.BeginDraw();
            paint(&kit, &rt, &view)?;
            rt.EndDraw(None, None)?;

            let path = HSTRING::from(dir.join(format!("{name}.png")).as_os_str());
            let stream = wic.CreateStream()?;
            stream.InitializeFromFilename(&path, 0x4000_0000 /* GENERIC_WRITE */)?;
            let encoder = wic.CreateEncoder(&GUID_ContainerFormatPng, std::ptr::null())?;
            encoder.Initialize(&stream, WICBitmapEncoderNoCache)?;
            let mut frame = None;
            encoder.CreateNewFrame(&mut frame, std::ptr::null_mut())?;
            let frame = frame.ok_or_else(windows::core::Error::from_win32)?;
            frame.Initialize(None)?;
            frame.SetSize(pw, ph)?;
            let mut format = GUID_WICPixelFormat32bppPBGRA;
            frame.SetPixelFormat(&mut format)?;
            frame.WriteSource(&bitmap, std::ptr::null())?;
            frame.Commit()?;
            encoder.Commit()?;
            let _ = DXGI_FORMAT_UNKNOWN;
        }
    }
    Ok(())
}

fn samples() -> Vec<(&'static str, View)> {
    let base = View {
        screen: Screen::Home,
        pc_name: "Office PC".into(),
        devices: vec![
            Row { name: "Sam's iPhone".into(), kind: Kind::Phone, status: "Connected now".into(), connected: true },
            Row {
                name: "Dana's MacBook Air".into(),
                kind: Kind::Laptop,
                status: "Last used 3 days ago".into(),
                connected: false,
            },
        ],
        link: None,
        helper: None,
        prompt: None,
        live: None,
        open_at_sign_in: true,
        mac_shortcuts: true,
        auto_update: true,
        update: UpdateView {
            title: "Up to date".into(),
            detail: "Checked today".into(),
            ready: false,
            button: Some("Check now".into()),
        },
        version: env!("CARGO_PKG_VERSION").into(),
        renaming: None,
        field_text: None,
        hover: None,
        focus: None,
        scroll: 0.0,
    };
    let sample_link = "https://open0.dev/pair#v=1&name=Office%20PC&port=7300&tc=sample&t=example";
    let link = LinkView {
        help: true,
        web: Some(sample_link.into()),
        app_link: true,
        qr: qr("porthole://pair?v=1&name=Office%20PC&port=7300&tc=sample&t=example"),
        seconds_left: 287,
        copied: false,
        app_copied: false,
    };
    vec![
        ("1-home", base.clone()),
        ("2-link", View { screen: Screen::Link, link: Some(link), ..base.clone() }),
        (
            "3-allow",
            View {
                screen: Screen::Allow,
                prompt: Some(Prompt {
                    name: "Sam's iPhone".into(),
                    kind: Kind::Phone,
                    code: "4817".into(),
                    help: true,
                    seconds_left: 84,
                }),
                ..base.clone()
            },
        ),
        (
            "4-session",
            View {
                screen: Screen::Session,
                live: Some(Live { name: "Sam's iPhone".into(), kind: Kind::Phone, help: true, minutes: 12 }),
                ..base.clone()
            },
        ),
        (
            "5-settings",
            View {
                screen: Screen::Settings,
                field_text: Some("Office PC".into()),
                update: UpdateView {
                    title: "Open0 0.1.1 is ready".into(),
                    detail: "Installs when no one is connected, or now".into(),
                    ready: true,
                    button: Some("Update now".into()),
                },
                ..base.clone()
            },
        ),
        ("6-waiting", View { screen: Screen::Waiting, helper: Some("Sam's iPhone".into()), ..base.clone() }),
        (
            "7-rename",
            View {
                screen: Screen::Rename,
                renaming: Some("Dana's MacBook Air".into()),
                field_text: Some("Dana's laptop".into()),
                ..base.clone()
            },
        ),
        ("8-welcome", View { screen: Screen::Welcome, ..base.clone() }),
        ("9-empty", View { devices: Vec::new(), focus: Some(0), ..base }),
    ]
}
