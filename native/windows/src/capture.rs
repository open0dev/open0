// SPDX-License-Identifier: Apache-2.0
//! The primary display's picture and pointer, through DXGI Desktop Duplication.
//!
//! Desktop Duplication rather than Windows Graphics Capture (docs/WINDOWS.md): it draws no
//! yellow border on Windows 10, needs no WinRT, and hands over the pointer shape, which the
//! picture must include (the Mac host's does). The frame is copied to a CPU buffer, since the
//! encoder takes NV12 from memory for now.
//!
//! Duplication stops when the desktop switches (a UAC prompt, the lock screen, a mode change):
//! `next` then reports `Lost`, and the caller makes a new `Capture` once the desktop is back.

use open0_host::pixels::CursorShape;
use windows::core::Interface;
use windows::Win32::Foundation::{HMODULE, RECT};
use windows::Win32::Graphics::Direct3D::D3D_DRIVER_TYPE_UNKNOWN;
use windows::Win32::Graphics::Direct3D11::*;
use windows::Win32::Graphics::Dxgi::Common::DXGI_SAMPLE_DESC;
use windows::Win32::Graphics::Dxgi::*;

pub struct Capture {
    device: ID3D11Device,
    context: ID3D11DeviceContext,
    duplication: IDXGIOutputDuplication,
    staging: Option<ID3D11Texture2D>,
    pub width: u32,
    pub height: u32,
    /// The last picture, BGRA, `width * 4` bytes a row.
    pub image: Vec<u8>,
    pub has_image: bool,
    pub pointer_visible: bool,
    /// Top left of the pointer image, in display pixels.
    pub pointer_at: (i32, i32),
    pub pointer: Option<CursorShape>,
}

pub enum Update {
    /// Nothing changed within the wait.
    Nothing,
    /// The picture or the pointer changed.
    Changed,
    /// Duplication ended; make a new `Capture`.
    Lost,
}

fn primary_output() -> windows::core::Result<(IDXGIAdapter1, IDXGIOutput)> {
    unsafe {
        let factory: IDXGIFactory1 = CreateDXGIFactory1()?;
        let mut first = None;
        let mut i = 0;
        while let Ok(adapter) = factory.EnumAdapters1(i) {
            let mut j = 0;
            while let Ok(output) = adapter.EnumOutputs(j) {
                let desc = output.GetDesc()?;
                let RECT { left, top, .. } = desc.DesktopCoordinates;
                if desc.AttachedToDesktop.as_bool() {
                    if left == 0 && top == 0 {
                        return Ok((adapter, output));
                    }
                    first.get_or_insert((adapter.clone(), output));
                }
                j += 1;
            }
            i += 1;
        }
        first.ok_or_else(|| windows::core::Error::new(DXGI_ERROR_NOT_FOUND, "no display attached to the desktop"))
    }
}

impl Capture {
    pub fn new() -> windows::core::Result<Self> {
        let (adapter, output) = primary_output()?;
        unsafe {
            let mut device = None;
            let mut context = None;
            D3D11CreateDevice(
                &adapter,
                D3D_DRIVER_TYPE_UNKNOWN,
                HMODULE::default(),
                D3D11_CREATE_DEVICE_BGRA_SUPPORT,
                None,
                D3D11_SDK_VERSION,
                Some(&mut device),
                None,
                Some(&mut context),
            )?;
            let device = device.ok_or_else(windows::core::Error::empty)?;
            let context = context.ok_or_else(windows::core::Error::empty)?;
            let output1: IDXGIOutput1 = output.cast()?;
            let duplication = output1.DuplicateOutput(&device)?;
            let desc = duplication.GetDesc();
            let (width, height) = (desc.ModeDesc.Width, desc.ModeDesc.Height);
            Ok(Capture {
                device,
                context,
                duplication,
                staging: None,
                width,
                height,
                image: vec![0; width as usize * height as usize * 4],
                has_image: false,
                pointer_visible: false,
                pointer_at: (0, 0),
                pointer: None,
            })
        }
    }

    /// Waits up to `timeout_ms` for the next change.
    pub fn next(&mut self, timeout_ms: u32) -> Update {
        let mut info = DXGI_OUTDUPL_FRAME_INFO::default();
        let mut resource = None;
        match unsafe { self.duplication.AcquireNextFrame(timeout_ms, &mut info, &mut resource) } {
            Ok(()) => {}
            Err(e) if e.code() == DXGI_ERROR_WAIT_TIMEOUT => return Update::Nothing,
            Err(_) => return Update::Lost, // DXGI_ERROR_ACCESS_LOST and anything else: start over
        }
        let mut changed = false;
        if info.LastPresentTime != 0 {
            if let Some(texture) = resource.as_ref().and_then(|r| r.cast::<ID3D11Texture2D>().ok()) {
                changed |= self.copy(&texture).is_ok();
            }
        }
        if info.LastMouseUpdateTime != 0 {
            self.pointer_visible = info.PointerPosition.Visible.as_bool();
            self.pointer_at = (info.PointerPosition.Position.x, info.PointerPosition.Position.y);
            changed = true;
        }
        if info.PointerShapeBufferSize > 0 {
            self.read_pointer_shape(info.PointerShapeBufferSize);
            changed = true;
        }
        drop(resource);
        if unsafe { self.duplication.ReleaseFrame() }.is_err() {
            return Update::Lost;
        }
        if changed {
            Update::Changed
        } else {
            Update::Nothing
        }
    }

    fn copy(&mut self, texture: &ID3D11Texture2D) -> windows::core::Result<()> {
        unsafe {
            let mut desc = D3D11_TEXTURE2D_DESC::default();
            texture.GetDesc(&mut desc);
            if desc.Width != self.width || desc.Height != self.height {
                return Err(windows::core::Error::empty()); // a mode change; Lost follows
            }
            if self.staging.is_none() {
                let staging_desc = D3D11_TEXTURE2D_DESC {
                    Width: desc.Width,
                    Height: desc.Height,
                    MipLevels: 1,
                    ArraySize: 1,
                    Format: desc.Format,
                    SampleDesc: DXGI_SAMPLE_DESC { Count: 1, Quality: 0 },
                    Usage: D3D11_USAGE_STAGING,
                    BindFlags: 0,
                    CPUAccessFlags: D3D11_CPU_ACCESS_READ.0 as u32,
                    MiscFlags: 0,
                };
                let mut staging = None;
                self.device.CreateTexture2D(&staging_desc, None, Some(&mut staging))?;
                self.staging = staging;
            }
            let Some(staging) = &self.staging else { return Err(windows::core::Error::empty()) };
            self.context.CopyResource(staging, texture);
            let mut mapped = D3D11_MAPPED_SUBRESOURCE::default();
            self.context.Map(staging, 0, D3D11_MAP_READ, 0, Some(&mut mapped))?;
            let row = self.width as usize * 4;
            let pitch = mapped.RowPitch as usize;
            let src = std::slice::from_raw_parts(mapped.pData as *const u8, pitch * self.height as usize);
            for y in 0..self.height as usize {
                self.image[y * row..(y + 1) * row].copy_from_slice(&src[y * pitch..y * pitch + row]);
            }
            self.context.Unmap(staging, 0);
            self.has_image = true;
            Ok(())
        }
    }

    fn read_pointer_shape(&mut self, size: u32) {
        let mut buf = vec![0u8; size as usize];
        let mut needed = 0;
        let mut info = DXGI_OUTDUPL_POINTER_SHAPE_INFO::default();
        let ok =
            unsafe { self.duplication.GetFramePointerShape(size, buf.as_mut_ptr().cast(), &mut needed, &mut info) };
        if ok.is_err() {
            return;
        }
        let (width, pitch) = (info.Width, info.Pitch as usize);
        self.pointer = Some(match DXGI_OUTDUPL_POINTER_SHAPE_TYPE(info.Type as i32) {
            DXGI_OUTDUPL_POINTER_SHAPE_TYPE_MONOCHROME => {
                CursorShape::Monochrome { width, height: info.Height / 2, pitch, data: buf }
            }
            DXGI_OUTDUPL_POINTER_SHAPE_TYPE_MASKED_COLOR => {
                CursorShape::MaskedColor { width, height: info.Height, pitch, data: buf }
            }
            _ => CursorShape::Color { width, height: info.Height, pitch, data: buf },
        });
    }
}
