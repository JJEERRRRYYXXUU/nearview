//! Win32 adapters. No service, elevation, auto-start or persistent listener.
mod capture;
mod encode;
mod input;
mod loopback;
mod tray;
mod vault;

use crate::{
    dashboard::{options, Dashboard},
    host::Host,
    packets::{nv12, Format, Frame},
    roster::Roster,
    screen::Monitor,
    stream::{Listen, Platform, Preview, Video},
};
use nearview_core::{Error, Result};
use std::{sync::Arc, time::Duration};
use windows::{
    core::w,
    Win32::{
        Foundation::{CloseHandle, GetLastError, ERROR_ALREADY_EXISTS, HANDLE},
        System::{
            Com::{CoInitializeEx, CoUninitialize, COINIT_MULTITHREADED},
            Threading::CreateMutexW,
        },
        UI::{
            HiDpi::{SetProcessDpiAwarenessContext, DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2},
            WindowsAndMessaging::{MessageBoxW, MB_ICONWARNING, MB_OK},
        },
    },
};

struct Com;
impl Com {
    fn enter() -> Result<Self> {
        unsafe { CoInitializeEx(None, COINIT_MULTITHREADED) }
            .ok()
            .map_err(|_| Error::Media)?;
        Ok(Self)
    }
}
impl Drop for Com {
    fn drop(&mut self) {
        unsafe {
            CoUninitialize();
        }
    }
}

struct Single(HANDLE);
impl Drop for Single {
    fn drop(&mut self) {
        unsafe {
            let _ = CloseHandle(self.0);
        }
    }
}
struct Windows;
impl Platform for Windows {
    fn available(&self) -> bool {
        input::desktop_available()
    }
    fn monitors(&self) -> Result<Vec<Monitor>> {
        capture::enumerate()
    }
    fn preview(&self, m: &Monitor) -> Result<Preview> {
        capture::preview(m)
    }
    fn video(&self, m: &Monitor, format: Format) -> Result<Box<dyn Video>> {
        let apartment = Com::enter()?;
        let media = encode::Media::enter()?;
        let capture = capture::Capture::open(m)?;
        let encoder = encode::Encoder::new(capture.device(), format)?;
        Ok(Box::new(Desktop {
            encoder,
            capture,
            format,
            bgra: vec![],
            nv12: vec![],
            _media: media,
            _apartment: apartment,
        }))
    }
    fn audio(&self) -> Result<Box<dyn Listen>> {
        Ok(Box::new(loopback::Loopback::open()?))
    }
}
struct Desktop {
    encoder: encode::Encoder,
    capture: capture::Capture,
    format: Format,
    bgra: Vec<u8>,
    nv12: Vec<u8>,
    _media: encode::Media,
    _apartment: Com,
}
impl Video for Desktop {
    fn next(&mut self, refresh: bool, kbps: u32) -> Result<Option<Frame>> {
        let view = self.format.view;
        let (w, h) = (usize::from(view.width), usize::from(view.height));
        // An unchanged desktop needs no re-encode unless the viewer lost a
        // reference or the static-detail pass is due.
        let changed = self.capture.next(w, h, &mut self.bgra, 8)?;
        if !changed && (!refresh || self.bgra.is_empty()) {
            return Ok(None);
        }
        if changed {
            nv12(&self.bgra, view, &mut self.nv12)?;
        }
        let frame = self.encoder.encode(&self.nv12, refresh, kbps)?;
        if !input::desktop_available() {
            return Err(Error::ViewOnly);
        }
        Ok(Some(frame))
    }
}
fn launch() -> std::result::Result<(), Box<dyn std::error::Error>> {
    unsafe {
        let _ = SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    }
    let _instance = unsafe {
        let handle = Single(CreateMutexW(None, false, w!("Local\\Nearview.Host.Owner"))?);
        if GetLastError() == ERROR_ALREADY_EXISTS {
            let _ = MessageBoxW(
                None,
                w!("Nearview Host is already open. Use Open Host in the tray."),
                w!("Nearview Host"),
                MB_OK,
            );
            return Ok(());
        }
        handle
    };
    let book = Roster::open(vault::Store::open()?)?;
    let host = Host::new(book, Arc::new(Windows), input::WinInput)?;
    eframe::run_native(
        "Nearview Host",
        options(),
        Box::new(move |cc| {
            let tray = tray::Tray::new(cc, host.access())?;
            cc.egui_ctx.request_repaint_after(Duration::from_millis(50));
            Ok(Box::new(Dashboard::new(
                &cc.egui_ctx,
                host,
                Box::new(tray),
            )?))
        }),
    )?;
    Ok(())
}
pub fn run() {
    if launch().is_err() {
        unsafe {
            let _=MessageBoxW(None,w!("Nearview couldn’t open its local store or desktop. Check the current Windows account and graphics support. Sharing is off."),
            w!("Nearview Host"),MB_OK|MB_ICONWARNING);
        }
    }
}
