//! The enumerated output, D3D device, duplication, staging map and MFT stay
//! on a dedicated thread. COM resources never cross to the network reactor.
use super::input::desktop_available;
use crate::screen::{inventory, Bounds, Monitor, Rotation, Surface};
use nearview_core::{Error, Result};
use windows::{
    core::Interface,
    Win32::{
        Foundation::HMODULE,
        Graphics::{
            Direct3D::D3D_DRIVER_TYPE_UNKNOWN,
            Direct3D11::*,
            Dxgi::{Common::*, *},
        },
        UI::HiDpi::{GetDpiForMonitor, MDT_EFFECTIVE_DPI},
    },
};

fn describe(out: &IDXGIOutput, adapter: u32, output: u32, id: u32) -> Result<Option<Monitor>> {
    let desc = unsafe { out.GetDesc() }.map_err(|_| Error::Media)?;
    if !desc.AttachedToDesktop.as_bool() {
        return Ok(None);
    }
    let r = desc.DesktopCoordinates;
    let bounds = Bounds::edges(r.left, r.top, r.right, r.bottom)?;
    let rotation = match desc.Rotation {
        DXGI_MODE_ROTATION_ROTATE90 => Rotation::Right,
        DXGI_MODE_ROTATION_ROTATE180 => Rotation::Inverted,
        DXGI_MODE_ROTATION_ROTATE270 => Rotation::Left,
        _ => Rotation::Normal,
    };
    let (mut dpi, mut y) = (96, 96);
    if unsafe { GetDpiForMonitor(desc.Monitor, MDT_EFFECTIVE_DPI, &mut dpi, &mut y) }.is_err() {
        dpi = 96;
    }
    Ok(Some(Monitor {
        id,
        adapter,
        output,
        bounds,
        dpi,
        rotation,
        primary: r.left == 0 && r.top == 0,
    }))
}

pub fn enumerate() -> Result<Vec<Monitor>> {
    let factory: IDXGIFactory1 = unsafe { CreateDXGIFactory1() }.map_err(|_| Error::Media)?;
    let mut list = vec![];
    for index in 0..32 {
        let adapter = match unsafe { factory.EnumAdapters1(index) } {
            Ok(a) => a,
            Err(e) if e.code() == DXGI_ERROR_NOT_FOUND => break,
            Err(_) => return Err(Error::Media),
        };
        for n in 0..32 {
            let out = match unsafe { adapter.EnumOutputs(n) } {
                Ok(o) => o,
                Err(e) if e.code() == DXGI_ERROR_NOT_FOUND => break,
                Err(_) => return Err(Error::Media),
            };
            if let Some(m) = describe(&out, index, n, list.len() as u32 + 1)? {
                // Mirrored outputs share a desktop rectangle.
                if !list.iter().any(|other: &Monitor| other.bounds == m.bounds) {
                    list.push(m);
                }
            }
        }
    }
    let primary = list.iter().find(|m| m.primary).ok_or(Error::Media)?;
    inventory(&list, primary.id)?;
    Ok(list)
}

#[derive(Default)]
struct Pointer {
    buffer: Vec<u8>,
    shape: DXGI_OUTDUPL_POINTER_SHAPE_INFO,
    location: DXGI_OUTDUPL_POINTER_POSITION,
}
impl Pointer {
    fn update(&mut self, dup: &IDXGIOutputDuplication, info: &DXGI_OUTDUPL_FRAME_INFO) {
        if info.LastMouseUpdateTime != 0 {
            self.location = info.PointerPosition;
        }
        let n = info.PointerShapeBufferSize;
        if n == 0 {
            return;
        }
        if n > 4 * 1024 * 1024 {
            self.buffer.clear();
            return;
        }
        self.buffer.resize(n as usize, 0);
        let mut written = 0;
        if unsafe {
            dup.GetFramePointerShape(
                n,
                self.buffer.as_mut_ptr().cast(),
                &mut written,
                &mut self.shape,
            )
        }
        .is_err()
            || written > n
        {
            self.buffer.clear();
        } else {
            self.buffer.truncate(written as usize);
        }
    }
    fn draw(&self, buf: &mut [u8], w: usize, h: usize, screen: Bounds) {
        if self.buffer.is_empty() || !self.location.Visible.as_bool() {
            return;
        }
        let s = self.shape;
        let mono = s.Type == DXGI_OUTDUPL_POINTER_SHAPE_TYPE_MONOCHROME.0 as u32;
        let masked = s.Type == DXGI_OUTDUPL_POINTER_SHAPE_TYPE_MASKED_COLOR.0 as u32;
        if !mono && !masked && s.Type != DXGI_OUTDUPL_POINTER_SHAPE_TYPE_COLOR.0 as u32 {
            return;
        }
        let (width, pitch) = (s.Width as usize, s.Pitch as usize);
        let height = s.Height as usize / if mono { 2 } else { 1 };
        if width > 1024
            || height > 1024
            || pitch < if mono { width.div_ceil(8) } else { 4 * width }
            || pitch
                .checked_mul(s.Height as usize)
                .is_none_or(|n| n > self.buffer.len())
        {
            return;
        }
        let p = self.location.Position;
        let scale = |n: i32, to: usize, from: u32| {
            (i64::from(n) * to as i64 / i64::from(from)).clamp(0, to as i64) as usize
        };
        let rx =
            scale(p.x, w, screen.width)..scale(p.x.saturating_add(width as i32), w, screen.width);
        let ry = scale(p.y, h, screen.height)
            ..scale(p.y.saturating_add(height as i32), h, screen.height);
        for y in ry {
            let sy = (y * screen.height as usize / h) as i64 - i64::from(p.y);
            if !(0..height as i64).contains(&sy) {
                continue;
            }
            for x in rx.clone() {
                let sx = (x * screen.width as usize / w) as i64 - i64::from(p.x);
                if !(0..width as i64).contains(&sx) {
                    continue;
                }
                let (sx, sy) = (sx as usize, sy as usize);
                let start = 4 * (y * w + x);
                let dest = &mut buf[start..start + 3];
                if mono {
                    let offset = sy * pitch + sx / 8;
                    let bit = 128 >> (sx % 8);
                    let mask = if self.buffer[offset] & bit == 0 {
                        0
                    } else {
                        255
                    };
                    let xor = if self.buffer[offset + height * pitch] & bit == 0 {
                        0
                    } else {
                        255
                    };
                    for v in dest {
                        *v = (*v & mask) ^ xor;
                    }
                } else {
                    let offset = sy * pitch + 4 * sx;
                    let a = u32::from(self.buffer[offset + 3]);
                    for (i, v) in dest.iter_mut().enumerate() {
                        let src = self.buffer[offset + i];
                        *v = if masked {
                            if a != 0 {
                                *v ^ src
                            } else {
                                src
                            }
                        } else {
                            ((u32::from(src) * a + u32::from(*v) * (255 - a) + 127) / 255) as u8
                        };
                    }
                }
            }
        }
    }
}

pub struct Capture {
    monitor: Monitor,
    device: ID3D11Device,
    ctx: ID3D11DeviceContext,
    dup: IDXGIOutputDuplication,
    staging: Option<ID3D11Texture2D>,
    pointer: Pointer,
}
struct Held<'a>(&'a IDXGIOutputDuplication);
impl Drop for Held<'_> {
    fn drop(&mut self) {
        unsafe {
            let _ = self.0.ReleaseFrame();
        }
    }
}
struct Mapping<'a>(&'a ID3D11DeviceContext, &'a ID3D11Texture2D);
impl Drop for Mapping<'_> {
    fn drop(&mut self) {
        unsafe {
            self.0.Unmap(self.1, 0);
        }
    }
}

impl Capture {
    pub fn device(&self) -> &ID3D11Device {
        &self.device
    }
    pub fn open(m: &Monitor) -> Result<Self> {
        if !desktop_available() {
            return Err(Error::ViewOnly);
        }
        // DuplicateOutput requires a D3D device created on this exact adapter.
        unsafe {
            let factory: IDXGIFactory1 = CreateDXGIFactory1().map_err(|_| Error::Media)?;
            let adapter = factory.EnumAdapters1(m.adapter).map_err(|_| Error::Media)?;
            let out = adapter.EnumOutputs(m.output).map_err(|_| Error::Media)?;
            if describe(&out, m.adapter, m.output, m.id)?.as_ref() != Some(m) {
                return Err(Error::State);
            }
            let adapter: IDXGIAdapter = adapter.cast().map_err(|_| Error::Media)?;
            let out: IDXGIOutput1 = out.cast().map_err(|_| Error::Media)?;
            let (mut device, mut ctx) = (None, None);
            D3D11CreateDevice(
                &adapter,
                D3D_DRIVER_TYPE_UNKNOWN,
                HMODULE::default(),
                D3D11_CREATE_DEVICE_BGRA_SUPPORT | D3D11_CREATE_DEVICE_VIDEO_SUPPORT,
                None,
                D3D11_SDK_VERSION,
                Some(&mut device),
                None,
                Some(&mut ctx),
            )
            .map_err(|_| Error::Media)?;
            let device = device.ok_or(Error::Media)?;
            let ctx = ctx.ok_or(Error::Media)?;
            let dup = out.DuplicateOutput(&device).map_err(|_| Error::Media)?;
            Ok(Self {
                monitor: m.clone(),
                device,
                ctx,
                dup,
                staging: None,
                pointer: Pointer::default(),
            })
        }
    }
    // Timeout means an unchanged desktop. Access loss discards the complete
    // duplicator. The supervisor re-enumerates before creating a replacement.
    pub fn next(&mut self, w: usize, h: usize, dst: &mut Vec<u8>, timeout_ms: u32) -> Result<bool> {
        if !desktop_available() {
            return Err(Error::ViewOnly);
        }
        let mut info = DXGI_OUTDUPL_FRAME_INFO::default();
        let mut resource = None;
        match unsafe {
            self.dup
                .AcquireNextFrame(timeout_ms, &mut info, &mut resource)
        } {
            Err(e) if e.code() == DXGI_ERROR_WAIT_TIMEOUT => return Ok(false),
            Err(e) if e.code() == DXGI_ERROR_ACCESS_LOST => return Err(Error::State),
            Err(_) => return Err(Error::Media),
            Ok(()) => {}
        }
        let held = Held(&self.dup);
        self.pointer.update(&self.dup, &info);
        let frame: ID3D11Texture2D = resource
            .ok_or(Error::Media)?
            .cast()
            .map_err(|_| Error::Media)?;
        let mut desc = D3D11_TEXTURE2D_DESC::default();
        unsafe { frame.GetDesc(&mut desc) };
        let m = &self.monitor;
        let (sw, sh) = match m.rotation {
            Rotation::Left | Rotation::Right => (m.bounds.height, m.bounds.width),
            _ => (m.bounds.width, m.bounds.height),
        };
        if desc.Width != sw || desc.Height != sh || desc.Format != DXGI_FORMAT_B8G8R8A8_UNORM {
            return Err(Error::State);
        }
        if self.staging.is_none() {
            desc.Usage = D3D11_USAGE_STAGING;
            desc.BindFlags = 0;
            desc.MiscFlags = 0;
            desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ.0 as u32;
            unsafe {
                self.device
                    .CreateTexture2D(&desc, None, Some(&mut self.staging))
            }
            .map_err(|_| Error::Media)?;
        }
        let texture = self.staging.as_ref().ok_or(Error::Media)?;
        unsafe { self.ctx.CopyResource(texture, &frame) };
        drop(held);
        let mut mapped = D3D11_MAPPED_SUBRESOURCE::default();
        unsafe {
            self.ctx
                .Map(texture, 0, D3D11_MAP_READ, 0, Some(&mut mapped))
        }
        .map_err(|_| Error::Media)?;
        let mapping = Mapping(&self.ctx, texture);
        let pitch = mapped.RowPitch as usize;
        if mapped.pData.is_null() || pitch > 1 << 20 || pitch < sw as usize * 4 {
            return Err(Error::Media);
        }
        // The successful map guarantees a row at every RowPitch until Unmap.
        let data =
            unsafe { std::slice::from_raw_parts(mapped.pData.cast::<u8>(), pitch * sh as usize) };
        Surface {
            data,
            pitch,
            width: sw as usize,
            height: sh as usize,
            rotation: m.rotation,
        }
        .sample(w, h, dst)?;
        drop(mapping);
        self.pointer.draw(dst, w, h, m.bounds);
        if !desktop_available() {
            dst.clear();
            return Err(Error::ViewOnly);
        }
        Ok(true)
    }
}

pub fn preview(m: &Monitor) -> Result<(usize, usize, Vec<u8>)> {
    let mut capture = Capture::open(m)?;
    let f = (880. / f64::from(m.bounds.width))
        .min(480. / f64::from(m.bounds.height))
        .min(1.);
    let w = (f * f64::from(m.bounds.width)).round() as usize;
    let h = (f * f64::from(m.bounds.height)).round() as usize;
    let mut pixels = Vec::new();
    for _ in 0..6 {
        if capture.next(w, h, &mut pixels, 100)? {
            for p in pixels.as_chunks_mut::<4>().0 {
                p.swap(0, 2);
                p[3] = 255;
            }
            return Ok((w, h, pixels));
        }
    }
    Err(Error::Timeout)
}
