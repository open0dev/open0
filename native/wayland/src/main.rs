// SPDX-License-Identifier: Apache-2.0
//! `open0-wayland`: shares a Wayland desktop (GNOME, KDE and others with xdg-desktop-portal) for
//! `open0d`, which starts it for each screen session. It opens one RemoteDesktop portal session
//! with a ScreenCast source, so one dialog covers the picture and input, asks to keep the choice
//! (a restore token, saved in ~/.config/open0/portal-token), takes the picture from PipeWire,
//! encodes it with OpenH264 and writes the protocol's video messages to stdout. Input and requests
//! come in on stdin. See `open0_linux::desktop::helper` and docs/LINUX.md.

#[cfg(not(target_os = "linux"))]
fn main() {
    eprintln!("open0-wayland only runs on Linux.");
    std::process::exit(1);
}

#[cfg(target_os = "linux")]
fn main() {
    std::process::exit(linux::run());
}

#[cfg(target_os = "linux")]
mod cursor;

#[cfg(target_os = "linux")]
mod linux {
    use crate::cursor::{self, Pointer};
    use ashpd::desktop::remote_desktop::{Axis, DeviceType, KeyState, RemoteDesktop, SelectDevicesOptions};
    use ashpd::desktop::screencast::{CursorMode, Screencast, SelectSourcesOptions, SourceType};
    use ashpd::desktop::{PersistMode, Session};
    use open0_host::h264::H264Stream;
    use open0_host::pixels::{self, Bgra};
    use open0_host::Out;
    use open0_linux::desktop::encoder::{self, Encoder};
    use open0_linux::desktop::helper::{self, Command, Ready};
    use open0_linux::desktop::wayland::{asks_path, token_path};
    use open0_linux::screen::APP_ID;
    use open0_proto::keymap::evdev_code;
    use open0_proto::{InputEvent, MessageType, MouseButton, QualityLevel};
    use pipewire as pw;
    use pw::spa;
    use std::collections::HashSet;
    use std::io::{self, BufRead, Write};
    use std::os::fd::OwnedFd;
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::sync::{Arc, Condvar, Mutex};
    use std::thread;
    use std::time::{Duration, Instant};

    type Writer = Arc<Mutex<io::Stdout>>;

    fn send(w: &Writer, kind: u8, payload: &[u8]) -> bool {
        let mut out = w.lock().unwrap_or_else(|e| e.into_inner());
        helper::write_frame(&mut *out, kind, payload).is_ok()
    }

    fn log(w: &Writer, line: &str) {
        send(w, helper::HELPER_LOG, line.as_bytes());
    }

    fn save_token(token: &str) {
        use std::os::unix::fs::OpenOptionsExt;
        let Some(path) = token_path() else { return };
        if let Some(dir) = path.parent() {
            let _ = std::fs::create_dir_all(dir);
        }
        let file = std::fs::OpenOptions::new().write(true).create(true).truncate(true).mode(0o600).open(&path);
        if let Ok(mut f) = file {
            let _ = f.write_all(token.as_bytes());
        }
    }

    /// The portal session: keep it, and the proxy, for as long as the screen is shared.
    struct Portal {
        rd: RemoteDesktop,
        session: Session<RemoteDesktop>,
        node: u32,
        /// The stream's size in the compositor's logical pixels, which absolute pointer positions use.
        logical: Option<(f64, f64)>,
        fd: OwnedFd,
    }

    /// Asks once, keeping the choice when the desktop allows that.
    async fn open_portal(w: &Writer) -> ashpd::Result<Portal> {
        // Newer portals know apps outside a sandbox only by a registered id. Older ones lack the
        // registry and use the process instead, so a failure here is fine.
        if let Ok(id) = ashpd::AppID::try_from(APP_ID) {
            if let Err(e) = ashpd::register_host_app(id).await {
                eprintln!("open0-wayland: no portal app registry ({e}); going on without it");
            }
        }
        let token = token_path().and_then(|p| std::fs::read_to_string(p).ok()).filter(|t| !t.trim().is_empty());
        let first = open_portal_with(w, true, token.as_deref().map(str::trim)).await;
        match first {
            // Some desktops won't keep a choice for apps outside a sandbox: ask once more, without.
            // A kept choice is never thrown away here: a refusal while it's in use (a locked
            // desktop, a busy portal) mustn't cost the yes given at the computer.
            Err(ashpd::Error::Response(ashpd::desktop::ResponseError::Other)) if token.is_none() => {
                eprintln!("open0-wayland: the portal won't keep the choice; asking without keeping it");
                open_portal_with(w, false, None).await
            }
            r => r,
        }
    }

    async fn open_portal_with(w: &Writer, persist: bool, token: Option<&str>) -> ashpd::Result<Portal> {
        let rd = RemoteDesktop::new().await?;
        let sc = Screencast::new().await?;
        let session = rd.create_session(Default::default()).await?;
        let devices = SelectDevicesOptions::default().set_devices(DeviceType::KEYBOARD | DeviceType::POINTER);
        let devices = if persist {
            devices.set_persist_mode(PersistMode::ExplicitlyRevoked).set_restore_token(token)
        } else {
            devices
        };
        rd.select_devices(&session, devices).await?.response()?;
        let modes = sc.available_cursor_modes().await.unwrap_or(CursorMode::HIDDEN);
        // Told apart from the picture, the pointer can be left out while the device draws its own.
        let cursor = [CursorMode::METADATA, CursorMode::EMBEDDED]
            .into_iter()
            .find(|m| modes.contains(*m))
            .unwrap_or(CursorMode::HIDDEN);
        sc.select_sources(
            &session,
            SelectSourcesOptions::default()
                .set_cursor_mode(cursor)
                .set_sources(SourceType::MONITOR)
                .set_multiple(false),
        )
        .await?
        .response()?;
        if token.is_none() {
            log(w, "Asking at the computer to share the screen (the desktop shows a dialog).");
        }
        let selected = rd.start(&session, None, Default::default()).await?.response()?;
        match selected.restore_token() {
            Some(t) => save_token(t),
            None if persist && token.is_some() => {}
            None => {
                log(w, "This desktop can't remember the choice, so it asks at the computer each time.");
                if let Some(p) = asks_path() {
                    if let Some(dir) = p.parent() {
                        let _ = std::fs::create_dir_all(dir);
                    }
                    let _ = std::fs::write(p, "");
                }
            }
        }
        let stream = selected.streams().first().ok_or(ashpd::Error::NoResponse)?;
        let node = stream.pipe_wire_node_id();
        let logical = stream.size().map(|(w, h)| (w as f64, h as f64));
        let fd = sc.open_pipe_wire_remote(&session, Default::default()).await?;
        Ok(Portal { rd, session, node, logical, fd })
    }

    /// The latest picture from PipeWire, BGRA, tightly packed, and the pointer to draw on it.
    #[derive(Default)]
    struct Frame {
        /// Counts changes to either, from the first picture on.
        seq: u64,
        width: u32,
        height: u32,
        data: Vec<u8>,
        pointer: Pointer,
    }

    #[derive(Default)]
    struct Shared {
        frame: Mutex<Frame>,
        ready: Condvar,
        keyframe: AtomicBool,
        quality: Mutex<Option<QualityLevel>>,
    }

    impl Shared {
        fn show_pointer(&self, shown: bool) {
            let mut frame = self.frame.lock().unwrap_or_else(|e| e.into_inner());
            if frame.pointer.shown != shown {
                frame.pointer.shown = shown;
                self.pointer_changed(&mut frame);
            }
        }

        /// Has the same picture encoded again, if there is one yet.
        fn pointer_changed(&self, frame: &mut Frame) {
            if frame.seq > 0 {
                frame.seq += 1;
                self.ready.notify_all();
            }
        }
    }

    /// A buffer from the stream, given back when dropped. `pw::buffer::Buffer` doesn't say how
    /// long a piece of metadata is, which reading the pointer's picture safely needs.
    struct Buffer<'s> {
        raw: *mut pw::sys::pw_buffer,
        stream: &'s pw::stream::Stream,
    }

    impl<'s> Buffer<'s> {
        fn next(stream: &'s pw::stream::Stream) -> Option<Self> {
            // SAFETY: the buffer goes back to the same stream, once, in drop.
            let raw = unsafe { stream.dequeue_raw_buffer() };
            (!raw.is_null()).then_some(Buffer { raw, stream })
        }

        /// The cursor metadata's bytes.
        fn cursor(&self) -> Option<&[u8]> {
            // SAFETY: PipeWire keeps the buffer, its list of metadata and each piece's `size`
            // bytes mapped until the buffer is given back.
            unsafe {
                let b = (*self.raw).buffer.as_ref()?;
                if b.metas.is_null() {
                    return None;
                }
                let metas = std::slice::from_raw_parts(b.metas, b.n_metas as usize);
                let m = metas.iter().find(|m| m.type_ == spa::sys::SPA_META_Cursor && !m.data.is_null())?;
                Some(std::slice::from_raw_parts(m.data as *const u8, m.size as usize))
            }
        }

        fn data(&mut self) -> Option<&mut spa::buffer::Data> {
            // SAFETY: as above. `Data` is a transparent wrapper of `spa_data`.
            unsafe {
                let b = (*self.raw).buffer.as_ref()?;
                if b.n_datas == 0 {
                    return None;
                }
                (b.datas as *mut spa::buffer::Data).as_mut()
            }
        }
    }

    impl Drop for Buffer<'_> {
        fn drop(&mut self) {
            // SAFETY: taken from this stream in `next`.
            unsafe { self.stream.queue_raw_buffer(self.raw) }
        }
    }

    fn pod(object: spa::pod::Object) -> Option<Vec<u8>> {
        let value = spa::pod::Value::Object(object);
        let done = spa::pod::serialize::PodSerializer::serialize(io::Cursor::new(Vec::new()), &value).ok()?;
        Some(done.0.into_inner())
    }

    /// Asks for the pointer beside each picture.
    fn cursor_param() -> Option<Vec<u8>> {
        use spa::pod::{ChoiceValue, Property, Value};
        use spa::utils::{Choice, ChoiceEnum, ChoiceFlags, Id};
        let (default, min, max) = cursor::META_SIZE;
        let size = ChoiceEnum::Range { default: default as i32, min: min as i32, max: max as i32 };
        pod(spa::pod::Object {
            type_: spa::utils::SpaTypes::ObjectParamMeta.as_raw(),
            id: spa::param::ParamType::Meta.as_raw(),
            properties: vec![
                Property::new(spa::sys::SPA_PARAM_META_type, Value::Id(Id(spa::sys::SPA_META_Cursor))),
                Property::new(
                    spa::sys::SPA_PARAM_META_size,
                    Value::Choice(ChoiceValue::Int(Choice(ChoiceFlags::empty(), size))),
                ),
            ],
        })
    }

    /// Runs PipeWire on this thread, keeping `shared.frame` up to date. Returns if it can't connect.
    fn pipewire(fd: OwnedFd, node: u32, shared: Arc<Shared>, w: Writer) -> Result<(), pw::Error> {
        pw::init();
        let mainloop = pw::main_loop::MainLoopRc::new(None)?;
        let context = pw::context::ContextRc::new(&mainloop, None)?;
        let core = context.connect_fd_rc(fd, None)?;
        let stream = pw::stream::StreamBox::new(
            &core,
            "open0-screen",
            pw::properties::properties! {
                *pw::keys::MEDIA_TYPE => "Video",
                *pw::keys::MEDIA_CATEGORY => "Capture",
                *pw::keys::MEDIA_ROLE => "Screen",
            },
        )?;
        let format: Arc<Mutex<spa::param::video::VideoInfoRaw>> = Arc::default();
        let (f1, f2, w1) = (format.clone(), format.clone(), w.clone());
        let _listener = stream
            .add_local_listener_with_user_data(())
            .param_changed(move |stream, _, id, param| {
                let Some(param) = param else { return };
                if id != spa::param::ParamType::Format.as_raw() {
                    return;
                }
                let mut f = f1.lock().unwrap_or_else(|e| e.into_inner());
                if f.parse(param).is_ok() {
                    log(&w1, &format!("Screen stream: {}x{} {:?}", f.size().width, f.size().height, f.format()));
                }
                let meta = cursor_param();
                if let Some(meta) = meta.as_deref().and_then(spa::pod::Pod::from_bytes) {
                    if let Err(e) = stream.update_params(&mut [meta]) {
                        log(&w1, &format!("Can't ask for the pointer: {e}"));
                    }
                }
            })
            .process(move |stream, _| {
                let Some(mut buffer) = Buffer::next(stream) else { return };
                if let Some(meta) = buffer.cursor() {
                    let mut frame = shared.frame.lock().unwrap_or_else(|e| e.into_inner());
                    if frame.pointer.update(meta) {
                        shared.pointer_changed(&mut frame);
                    }
                }
                let Some(d) = buffer.data() else { return };
                let (size, offset, stride) =
                    (d.chunk().size() as usize, d.chunk().offset() as usize, d.chunk().stride() as usize);
                let info = *f2.lock().unwrap_or_else(|e| e.into_inner());
                let (width, height) = (info.size().width, info.size().height);
                let stale = d.chunk().flags().contains(spa::buffer::ChunkFlags::CORRUPTED);
                if size == 0 || stale || width == 0 || height == 0 {
                    return; // no new picture (a pointer-only update)
                }
                let Some(bytes) = d.data() else { return };
                let stride = if stride == 0 { width as usize * 4 } else { stride };
                let row = width as usize * 4;
                if bytes.len() < offset + stride * (height as usize - 1) + row {
                    return;
                }
                use spa::param::video::VideoFormat as F;
                let swap = matches!(info.format(), F::RGBx | F::RGBA);
                let mut frame = shared.frame.lock().unwrap_or_else(|e| e.into_inner());
                frame.data.resize(row * height as usize, 0);
                for y in 0..height as usize {
                    let src = &bytes[offset + y * stride..offset + y * stride + row];
                    let dst = &mut frame.data[y * row..(y + 1) * row];
                    dst.copy_from_slice(src);
                    if swap {
                        for px in dst.as_chunks_mut::<4>().0 {
                            px.swap(0, 2);
                        }
                    }
                }
                frame.width = width;
                frame.height = height;
                frame.seq += 1;
                shared.ready.notify_all();
            })
            .register()?;

        use spa::param::format::{FormatProperties, MediaSubtype, MediaType};
        use spa::param::video::VideoFormat;
        let obj = spa::pod::object!(
            spa::utils::SpaTypes::ObjectParamFormat,
            spa::param::ParamType::EnumFormat,
            spa::pod::property!(FormatProperties::MediaType, Id, MediaType::Video),
            spa::pod::property!(FormatProperties::MediaSubtype, Id, MediaSubtype::Raw),
            spa::pod::property!(
                FormatProperties::VideoFormat,
                Choice,
                Enum,
                Id,
                VideoFormat::BGRx,
                VideoFormat::BGRx,
                VideoFormat::BGRA,
                VideoFormat::RGBx,
                VideoFormat::RGBA
            ),
            spa::pod::property!(
                FormatProperties::VideoSize,
                Choice,
                Range,
                Rectangle,
                spa::utils::Rectangle { width: 1920, height: 1080 },
                spa::utils::Rectangle { width: 1, height: 1 },
                spa::utils::Rectangle { width: 8192, height: 8192 }
            ),
            spa::pod::property!(
                FormatProperties::VideoFramerate,
                Choice,
                Range,
                Fraction,
                spa::utils::Fraction { num: 30, denom: 1 },
                spa::utils::Fraction { num: 0, denom: 1 },
                spa::utils::Fraction { num: 240, denom: 1 }
            ),
        );
        let values = pod(obj).ok_or(pw::Error::CreationFailed)?;
        let mut params = [spa::pod::Pod::from_bytes(&values).ok_or(pw::Error::CreationFailed)?];
        stream.connect(
            spa::utils::Direction::Input,
            Some(node),
            pw::stream::StreamFlags::AUTOCONNECT | pw::stream::StreamFlags::MAP_BUFFERS,
            &mut params,
        )?;
        mainloop.run();
        Ok(())
    }

    /// Encodes the latest picture whenever there is a new one (or a keyframe is asked for), as
    /// the X11 path does. Ends the process when stdout closes (the session is gone).
    fn encode_loop(shared: Arc<Shared>, w: Writer) {
        let started = Instant::now();
        let out: Out = {
            let w = w.clone();
            Arc::new(move |kind: MessageType, payload: Vec<u8>| send(&w, kind as u8, &payload))
        };
        let mut level = QualityLevel::Balanced;
        let mut stream = H264Stream::new();
        let mut encoder: Option<(Encoder, pixels::VideoConfig, u32, u32)> = None;
        let (mut nv12, mut pic) = (Vec::new(), Vec::new());
        let mut seen = 0u64;
        let mut last = Instant::now() - Duration::from_secs(10);
        let mut announced = false;
        loop {
            if let Some(l) = shared.quality.lock().unwrap_or_else(|e| e.into_inner()).take() {
                if l != level {
                    level = l;
                    encoder = None;
                }
            }
            let (width, height, seq) = {
                let frame = shared.frame.lock().unwrap_or_else(|e| e.into_inner());
                let (mut frame, _) = shared
                    .ready
                    .wait_timeout_while(frame, Duration::from_millis(500), |f| {
                        f.seq == seen && !shared.keyframe.load(Ordering::SeqCst)
                    })
                    .unwrap_or_else(|e| e.into_inner());
                if frame.seq == 0 {
                    continue;
                }
                std::mem::swap(&mut pic, &mut frame.data);
                frame.data.clone_from(&pic);
                frame.pointer.draw(&mut pic, frame.width, frame.height);
                (frame.width, frame.height, frame.seq)
            };
            if !announced {
                announced = true;
                let ready = serde_json::to_vec(&Ready { width, height }).unwrap_or_default();
                send(&w, helper::HELPER_READY, &ready);
            }
            let keyframe = shared.keyframe.load(Ordering::SeqCst);
            if seq == seen && !keyframe && last.elapsed() < Duration::from_secs(2) {
                continue;
            }
            seen = seq;
            if encoder.as_ref().is_some_and(|e| (e.2, e.3) != (width, height)) {
                encoder = None;
            }
            let config = pixels::video_config(level, width, height);
            thread::sleep((Duration::from_secs(1) / config.fps).saturating_sub(last.elapsed()));
            if encoder.is_none() {
                match encoder::load().and_then(|api| Encoder::new(api, config)) {
                    Ok(e) => encoder = Some((e, config, width, height)),
                    Err(e) => {
                        send(&w, helper::HELPER_FAILED, format!("Can't start the H.264 encoder: {e}").as_bytes());
                        std::process::exit(1);
                    }
                }
            }
            let (enc, config, _, _) = encoder.as_mut().expect("made above");
            if shared.keyframe.swap(false, Ordering::SeqCst) {
                enc.force_keyframe();
            }
            let stride = width as usize * 4;
            pixels::bgra_to_nv12(&Bgra { data: &pic, width, height, stride }, config.width, config.height, &mut nv12);
            last = Instant::now();
            match enc.encode(&nv12) {
                Ok(a) if a.is_empty() => {}
                Ok(a) => {
                    let pts = started.elapsed().as_micros() as u64;
                    if !stream.push(&a, pts, config.width, config.height, &out) {
                        std::process::exit(0);
                    }
                }
                Err(e) => {
                    log(&w, &format!("Encoding failed: {e}"));
                    encoder = None;
                }
            }
        }
    }

    const BTN_LEFT: i32 = 0x110;
    const BTN_RIGHT: i32 = 0x111;
    const BTN_MIDDLE: i32 = 0x112;
    const POINTS_PER_STEP: f64 = 20.0;

    struct Input {
        portal: Portal,
        keys: HashSet<i32>,
        buttons: HashSet<i32>,
        wheel: (f64, f64),
        frame_size: Arc<Shared>,
    }

    impl Input {
        fn size(&self) -> (f64, f64) {
            self.portal.logical.unwrap_or_else(|| {
                let f = self.frame_size.frame.lock().unwrap_or_else(|e| e.into_inner());
                (f.width.max(1) as f64, f.height.max(1) as f64)
            })
        }

        async fn key(&mut self, code: i32, down: bool) {
            if down {
                self.keys.insert(code);
            } else {
                self.keys.remove(&code);
            }
            let state = if down { KeyState::Pressed } else { KeyState::Released };
            let p = &self.portal;
            let _ = p.rd.notify_keyboard_keycode(&p.session, code, state, Default::default()).await;
        }

        async fn button(&mut self, b: i32, down: bool) {
            if down {
                self.buttons.insert(b);
            } else {
                self.buttons.remove(&b);
            }
            let state = if down { KeyState::Pressed } else { KeyState::Released };
            let p = &self.portal;
            let _ = p.rd.notify_pointer_button(&p.session, b, state, Default::default()).await;
        }

        async fn handle(&mut self, event: InputEvent, command_as_control: bool) {
            let p = &self.portal;
            match event {
                InputEvent::PointerMove { x, y } => {
                    let (w, h) = self.size();
                    let (x, y) = (x.clamp(0.0, 1.0) * (w - 1.0), y.clamp(0.0, 1.0) * (h - 1.0));
                    let _ = p.rd.notify_pointer_motion_absolute(&p.session, p.node, x, y, Default::default()).await;
                }
                InputEvent::PointerDelta { dx, dy } => {
                    let _ = p.rd.notify_pointer_motion(&p.session, dx, dy, Default::default()).await;
                }
                InputEvent::Button { button, down, .. } => {
                    let b = match button {
                        MouseButton::Left => BTN_LEFT,
                        MouseButton::Right => BTN_RIGHT,
                        MouseButton::Middle => BTN_MIDDLE,
                    };
                    self.button(b, down).await;
                }
                InputEvent::Scroll { dx, dy, .. } => {
                    // Fingers down (dy > 0) reveals what's above: scroll up, negative steps.
                    self.wheel.0 += dx / POINTS_PER_STEP;
                    self.wheel.1 += dy / POINTS_PER_STEP;
                    let (h, v) = (self.wheel.0.trunc(), self.wheel.1.trunc());
                    self.wheel.0 -= h;
                    self.wheel.1 -= v;
                    let p = &self.portal;
                    if v != 0.0 {
                        let _ = p
                            .rd
                            .notify_pointer_axis_discrete(&p.session, Axis::Vertical, -v as i32, Default::default())
                            .await;
                    }
                    if h != 0.0 {
                        let _ = p
                            .rd
                            .notify_pointer_axis_discrete(&p.session, Axis::Horizontal, -h as i32, Default::default())
                            .await;
                    }
                }
                InputEvent::Key { hid_usage, down } => {
                    if let Some(code) = evdev_code(hid_usage, command_as_control) {
                        self.key(code as i32, down).await;
                    }
                }
                InputEvent::Text { text } => {
                    for ch in text.chars().take(4096) {
                        let sym = match ch {
                            '\n' | '\r' => 0xFF0D,
                            '\t' => 0xFF09,
                            '\u{8}' => 0xFF08,
                            c if (' '..='~').contains(&c) || ('\u{A0}'..='\u{FF}').contains(&c) => c as i32,
                            c => 0x0100_0000 + c as i32,
                        };
                        let p = &self.portal;
                        let _ =
                            p.rd.notify_keyboard_keysym(&p.session, sym, KeyState::Pressed, Default::default()).await;
                        let _ =
                            p.rd.notify_keyboard_keysym(&p.session, sym, KeyState::Released, Default::default()).await;
                    }
                }
                InputEvent::ReleaseAll {} => {
                    for k in std::mem::take(&mut self.keys) {
                        self.key(k, false).await;
                    }
                    for b in std::mem::take(&mut self.buttons) {
                        self.button(b, false).await;
                    }
                    self.wheel = (0.0, 0.0);
                }
            }
        }
    }

    pub fn run() -> i32 {
        let w: Writer = Arc::new(Mutex::new(io::stdout()));
        let portal = match pollster::block_on(open_portal(&w)) {
            Ok(p) => p,
            Err(e) => {
                let why = match e {
                    ashpd::Error::Response(ashpd::desktop::ResponseError::Cancelled) => {
                        "the request to share the screen was declined or closed at the computer".to_string()
                    }
                    ashpd::Error::Response(_) => {
                        "the desktop refused to share the screen (no dialog was shown, or it failed)".to_string()
                    }
                    e => format!("the screen sharing portal answered: {e}"),
                };
                send(&w, helper::HELPER_FAILED, why.as_bytes());
                return 1;
            }
        };
        let shared = Arc::new(Shared::default());
        let fd = match portal.fd.try_clone() {
            Ok(fd) => fd,
            Err(e) => {
                send(&w, helper::HELPER_FAILED, format!("PipeWire: {e}").as_bytes());
                return 1;
            }
        };
        let (s, w2, node) = (shared.clone(), w.clone(), portal.node);
        thread::spawn(move || {
            if let Err(e) = pipewire(fd, node, s, w2.clone()) {
                send(&w2, helper::HELPER_FAILED, format!("PipeWire: {e}").as_bytes());
            }
            std::process::exit(1);
        });
        let (s, w2) = (shared.clone(), w.clone());
        thread::spawn(move || encode_loop(s, w2));

        let mut input = Input {
            portal,
            keys: HashSet::new(),
            buttons: HashSet::new(),
            wheel: (0.0, 0.0),
            frame_size: shared.clone(),
        };
        for line in io::stdin().lock().lines() {
            let Ok(line) = line else { break };
            match serde_json::from_str::<Command>(&line) {
                Ok(Command::Input { event, command_as_control }) => {
                    pollster::block_on(input.handle(event, command_as_control))
                }
                Ok(Command::Keyframe) => {
                    shared.keyframe.store(true, Ordering::SeqCst);
                    shared.ready.notify_all();
                }
                Ok(Command::Pointer { shown }) => shared.show_pointer(shown),
                Ok(Command::Quality { level }) => {
                    *shared.quality.lock().unwrap_or_else(|e| e.into_inner()) = Some(level)
                }
                Err(_) => {}
            }
        }
        // The service closed stdin: the session ended.
        pollster::block_on(input.handle(InputEvent::ReleaseAll {}, true));
        let _ = pollster::block_on(input.portal.session.close());
        0
    }
}
