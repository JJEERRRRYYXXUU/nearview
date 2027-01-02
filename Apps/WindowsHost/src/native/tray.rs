//! Thread-affine HWND integration. Only the dashboard can grant control.
//! Tray commands can revoke input, stop a share or open a pairing request.
use super::input::{desktop_available, MARKER};
use crate::{
    dashboard::{Command, Shell},
    screen::Bounds,
    stream::Access,
};
use nearview_core::input::Cutoff;
use raw_window_handle::{HasWindowHandle, RawWindowHandle};
use std::{
    cell::{Cell, RefCell},
    time::{Duration, Instant},
};
use windows::{
    core::{w, Result as WinResult},
    Win32::{
        Foundation::*,
        Graphics::Gdi::*,
        System::RemoteDesktop::*,
        UI::{
            HiDpi::GetDpiForWindow,
            Input::{
                GetCurrentInputMessageSource, IMO_HARDWARE, IMO_INJECTED, INPUT_MESSAGE_SOURCE,
            },
            Shell::*,
            WindowsAndMessaging::*,
        },
    },
};
const CALLBACK: u32 = WM_APP + 54;
const STOP: usize = 2;
const MAIN: usize = 1;
struct Context {
    window: HWND,
    tray: NOTIFYICONDATAW,
    created: u32,
    input: Access,
    ctx: eframe::egui::Context,
}
thread_local! {
    static LOCAL:Cell<Option<Instant>>=const{Cell::new(None)};
    static COMMANDS:RefCell<Vec<Command>>=const{RefCell::new(Vec::new())};
    static CONTEXT:RefCell<Option<Context>>=const{RefCell::new(None)};
}
fn command(c: Command) {
    let Some((window, input, ctx)) = CONTEXT.with(|v| {
        v.borrow()
            .as_ref()
            .map(|app| (app.window, app.input.clone(), app.ctx.clone()))
    }) else {
        return;
    };
    if matches!(
        c,
        Command::Revoke | Command::Stop | Command::Pair | Command::DisplayChanged
    ) {
        if let Ok(mut auth) = input.lock() {
            if matches!(c, Command::Stop | Command::DisplayChanged) {
                auth.detach(Cutoff::HostStop);
            } else {
                auth.revoke(Cutoff::Revoke);
            }
        }
    }
    COMMANDS.with(|q| q.borrow_mut().push(c));
    if !matches!(c, Command::DisplayChanged) {
        unsafe {
            if IsIconic(window).as_bool() {
                let _ = ShowWindow(window, SW_RESTORE);
            }
            let _ = SetForegroundWindow(window);
        }
    }
    ctx.request_repaint();
}
fn menu(hwnd: HWND) -> WinResult<()> {
    unsafe {
        let mut point = POINT::default();
        GetCursorPos(&mut point)?;
        let menu = CreatePopupMenu()?;
        let _ = AppendMenuW(menu, MF_STRING, 1, w!("Open Host"));
        let _ = AppendMenuW(menu, MF_STRING, 2, w!("View Only"));
        let _ = AppendMenuW(menu, MF_STRING, 3, w!("Pair Device"));
        let _ = AppendMenuW(menu, MF_SEPARATOR, 0, None);
        let _ = AppendMenuW(menu, MF_STRING, 4, w!("Stop Sharing"));
        let _ = SetForegroundWindow(hwnd);
        let id = TrackPopupMenu(
            menu,
            TPM_RETURNCMD | TPM_RIGHTBUTTON | TPM_NONOTIFY,
            point.x,
            point.y,
            None,
            hwnd,
            None,
        )
        .0;
        let _ = DestroyMenu(menu);
        let _ = PostMessageW(Some(hwnd), WM_NULL, WPARAM(0), LPARAM(0));
        match id {
            1 => command(Command::Open),
            2 => command(Command::Revoke),
            3 => command(Command::Pair),
            4 => command(Command::Stop),
            _ => {}
        }
    }
    Ok(())
}
fn paint(hwnd: HWND) {
    unsafe {
        let mut paint = PAINTSTRUCT::default();
        let dc = BeginPaint(hwnd, &mut paint);
        let mut rc = RECT::default();
        let _ = GetClientRect(hwnd, &mut rc);
        let brush = CreateSolidBrush(COLORREF(0x003526bb));
        FillRect(dc, &rc, brush);
        let _ = DeleteObject(brush.into());
        let old = SelectObject(dc, GetStockObject(DEFAULT_GUI_FONT));
        SetBkMode(dc, TRANSPARENT);
        SetTextColor(dc, COLORREF(0x00ffffff));
        let mut text: Vec<_> = "■  Stop Sharing".encode_utf16().collect();
        DrawTextW(
            dc,
            &mut text,
            &mut rc,
            DT_CENTER | DT_VCENTER | DT_SINGLELINE,
        );
        SelectObject(dc, old);
        let _ = EndPaint(hwnd, &paint);
    }
}
unsafe extern "system" fn procedure(
    hwnd: HWND,
    msg: u32,
    w: WPARAM,
    l: LPARAM,
    which: usize,
    _: usize,
) -> LRESULT {
    // winit consumes the message later in its own window procedure. Filter
    // this host's synthetic input before it can become an egui button event.
    unsafe {
        if (WM_MOUSEFIRST..=WM_MOUSELAST).contains(&msg)
            || (WM_KEYFIRST..=WM_KEYLAST).contains(&msg)
            || (WM_POINTERUPDATE..=WM_POINTERUP).contains(&msg)
        {
            let mut src = INPUT_MESSAGE_SOURCE::default();
            let origin = GetCurrentInputMessageSource(&mut src).is_ok();
            if GetMessageExtraInfo().0 as usize == MARKER || origin && src.originId == IMO_INJECTED
            {
                return LRESULT(0);
            }
            if which == MAIN
                && origin
                && src.originId == IMO_HARDWARE
                && matches!(msg, WM_LBUTTONUP | WM_POINTERUP | WM_KEYDOWN | WM_KEYUP)
            {
                LOCAL.with(|v| v.set(Some(Instant::now())));
            }
        }
        if which == STOP {
            match msg {
                WM_PAINT => {
                    paint(hwnd);
                    return LRESULT(0);
                }
                WM_LBUTTONUP | WM_CLOSE => {
                    command(Command::Stop);
                    return LRESULT(0);
                }
                _ => {}
            }
        } else if msg == CALLBACK {
            match l.0 as u32 {
                WM_LBUTTONUP => command(Command::Open),
                WM_RBUTTONUP | WM_CONTEXTMENU => {
                    let _ = menu(hwnd);
                }
                _ => {}
            }
            return LRESULT(0);
        } else if msg == WM_DISPLAYCHANGE
            || msg == WM_WTSSESSION_CHANGE
                && matches!(
                    w.0 as u32,
                    WTS_SESSION_LOCK | WTS_CONSOLE_DISCONNECT | WTS_SESSION_LOGOFF
                )
        {
            command(Command::DisplayChanged);
        } else if msg == WM_CLOSE || msg == WM_ENDSESSION {
            command(Command::Stop);
        } else if msg >= 0xc000 {
            CONTEXT.with(|v| {
                if let Some(c) = v.borrow().as_ref().filter(|c| c.created == msg) {
                    let _ = Shell_NotifyIconW(NIM_ADD, &c.tray);
                }
            });
        }
        DefSubclassProc(hwnd, msg, w, l)
    }
}

pub struct Tray {
    hwnd: HWND,
    chip: HWND,
    icon: HICON,
    position: Option<Bounds>,
    private: bool,
}
impl Tray {
    pub fn new(cc: &eframe::CreationContext<'_>, input: Access) -> WinResult<Self> {
        let RawWindowHandle::Win32(handle) = cc
            .window_handle()
            .map_err(|_| windows::core::Error::from(E_FAIL))?
            .as_raw()
        else {
            return Err(E_FAIL.into());
        };
        let hwnd = HWND(handle.hwnd.get() as *mut _);
        let pixels = crate::dashboard::icon();
        let mut bgra = pixels.rgba;
        for p in bgra.as_chunks_mut::<4>().0 {
            p.swap(0, 2);
        }
        let mask = [0u8; 128];
        unsafe {
            let icon = CreateIcon(None, 32, 32, 1, 32, mask.as_ptr(), bgra.as_ptr())?;
            let mut tray = NOTIFYICONDATAW {
                cbSize: std::mem::size_of::<NOTIFYICONDATAW>() as u32,
                hWnd: hwnd,
                uID: 1,
                uFlags: NIF_ICON | NIF_MESSAGE | NIF_TIP,
                uCallbackMessage: CALLBACK,
                hIcon: icon,
                ..Default::default()
            };
            for (dst, unit) in tray.szTip.iter_mut().zip("Nearview Host".encode_utf16()) {
                *dst = unit;
            }
            let chip = CreateWindowExW(
                WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE,
                w!("STATIC"),
                w!("Stop Sharing"),
                WS_POPUP | SS_NOTIFY_STYLE,
                0,
                0,
                1,
                1,
                None,
                None,
                None,
                None,
            )?;
            let private = SetWindowDisplayAffinity(hwnd, WDA_EXCLUDEFROMCAPTURE)
                .or_else(|_| SetWindowDisplayAffinity(hwnd, WDA_MONITOR))
                .is_ok();
            let t = Self {
                hwnd,
                chip,
                icon,
                position: None,
                private,
            };
            let _ = SetWindowDisplayAffinity(chip, WDA_EXCLUDEFROMCAPTURE);
            let created = RegisterWindowMessageW(w!("TaskbarCreated"));
            CONTEXT.with(|value| {
                *value.borrow_mut() = Some(Context {
                    window: hwnd,
                    tray,
                    created,
                    input,
                    ctx: cc.egui_ctx.clone(),
                });
            });
            SetWindowSubclass(hwnd, Some(procedure), MAIN, 0).ok()?;
            SetWindowSubclass(chip, Some(procedure), STOP, 0).ok()?;
            WTSRegisterSessionNotification(hwnd, NOTIFY_FOR_THIS_SESSION)?;
            Shell_NotifyIconW(NIM_ADD, &tray).ok()?;
            Ok(t)
        }
    }
}
const SS_NOTIFY_STYLE: WINDOW_STYLE = WINDOW_STYLE(0x0100);
impl Shell for Tray {
    fn commands(&mut self) -> Vec<Command> {
        COMMANDS.with(|v| v.take())
    }
    fn local(&self) -> bool {
        desktop_available()
            && LOCAL.with(|stamp| {
                stamp
                    .take()
                    .is_some_and(|at| at.elapsed() < Duration::from_millis(750))
            })
    }
    fn private(&self) -> bool {
        self.private
    }
    fn indicator(&mut self, screen: Option<Bounds>) {
        if screen == self.position {
            return;
        }
        self.position = screen;
        unsafe {
            if let Some(bounds) = screen {
                let dpi = GetDpiForWindow(self.hwnd).max(96) as i32;
                let (w, h) = (148 * dpi / 96, 38 * dpi / 96);
                let region = CreateRoundRectRgn(0, 0, w + 1, h + 1, h, h);
                if SetWindowRgn(self.chip, Some(region), true) == 0 {
                    let _ = DeleteObject(region.into());
                }
                let left = bounds.left + (bounds.width as i32 - w) / 2;
                if SetWindowPos(
                    self.chip,
                    Some(HWND_TOPMOST),
                    left,
                    bounds.top + 12,
                    w,
                    h,
                    SWP_SHOWWINDOW | SWP_NOACTIVATE,
                )
                .is_err()
                {
                    command(Command::Stop);
                }
            } else {
                let _ = ShowWindow(self.chip, SW_HIDE);
            }
        }
    }
}
impl Drop for Tray {
    fn drop(&mut self) {
        unsafe {
            if let Some(context) = CONTEXT.with(|v| v.take()) {
                let _ = Shell_NotifyIconW(NIM_DELETE, &context.tray);
            }
            let _ = WTSUnRegisterSessionNotification(self.hwnd);
            let _ = RemoveWindowSubclass(self.hwnd, Some(procedure), MAIN);
            let _ = RemoveWindowSubclass(self.chip, Some(procedure), STOP);
            let _ = DestroyWindow(self.chip);
            let _ = DestroyIcon(self.icon);
        }
    }
}
