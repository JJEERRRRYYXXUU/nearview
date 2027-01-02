//! Use standard-user SendInput on the active local desktop. Do not enter a
//! secure desktop, elevate privileges, or try to bypass Windows UIPI.
use crate::{
    control::{scan, Sink, Stroke},
    screen::Bounds,
};
use nearview_core::input::Control;
use windows::Win32::{
    Foundation::{HANDLE, POINT},
    System::{
        RemoteDesktop::{ProcessIdToSessionId, WTSGetActiveConsoleSessionId},
        StationsAndDesktops::*,
        Threading::GetCurrentProcessId,
    },
    UI::{Input::KeyboardAndMouse::*, WindowsAndMessaging::*},
};

pub const MARKER: usize = 0x4e56_5750;
pub fn desktop_available() -> bool {
    // A locked or disconnected desktop cannot attest current attendance.
    unsafe {
        let mut session = 0;
        if ProcessIdToSessionId(GetCurrentProcessId(), &mut session).is_err()
            || WTSGetActiveConsoleSessionId() != session
        {
            return false;
        }
        let Ok(desk) = OpenInputDesktop(DESKTOP_CONTROL_FLAGS(0), false, DESKTOP_READOBJECTS)
        else {
            return false;
        };
        let mut name = [0_u16; 64];
        let ok = GetUserObjectInformationW(
            HANDLE(desk.0),
            UOI_NAME,
            Some(name.as_mut_ptr().cast()),
            std::mem::size_of_val(&name) as u32,
            None,
        )
        .is_ok();
        let _ = CloseDesktop(desk);
        let n = name.iter().position(|v| *v == 0).unwrap_or(name.len());
        ok && String::from_utf16_lossy(&name[..n]).eq_ignore_ascii_case("Default")
    }
}

fn mouse(flags: MOUSE_EVENT_FLAGS, dx: i32, dy: i32, data: i32) -> INPUT {
    INPUT {
        r#type: INPUT_MOUSE,
        Anonymous: INPUT_0 {
            mi: MOUSEINPUT {
                dx,
                dy,
                mouseData: data as u32,
                dwFlags: flags,
                dwExtraInfo: MARKER,
                ..Default::default()
            },
        },
    }
}
fn key(code: u16, mut flags: KEYBD_EVENT_FLAGS, down: bool) -> INPUT {
    if !down {
        flags |= KEYEVENTF_KEYUP
    }
    INPUT {
        r#type: INPUT_KEYBOARD,
        Anonymous: INPUT_0 {
            ki: KEYBDINPUT {
                wScan: code,
                dwFlags: flags,
                dwExtraInfo: MARKER,
                ..Default::default()
            },
        },
    }
}
fn inputs(
    s: Stroke,
    area: Bounds,
    desktop: Bounds,
    position: Option<(i32, i32)>,
) -> Option<Vec<INPUT>> {
    let mut result = Vec::with_capacity(4);
    let point = |x, y| {
        let (x, y) = desktop.normalized(x, y).ok()?;
        Some(mouse(
            MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK,
            x,
            y,
            0,
        ))
    };
    match s {
        Stroke::Point(x, y) if area.contains(x, y) => result.push(point(x, y)?),
        Stroke::Move(dx, dy) => {
            let (x, y) = position?;
            let (x, y) = area.clamp(x.saturating_add(dx), y.saturating_add(dy));
            result.push(point(x, y)?);
        }
        Stroke::Wheel(x, y) => {
            let (cx, cy) = position?;
            if !area.contains(cx, cy) {
                return None;
            }
            if x != 0 {
                result.push(mouse(MOUSEEVENTF_HWHEEL, 0, 0, x));
            }
            if y != 0 {
                result.push(mouse(MOUSEEVENTF_WHEEL, 0, 0, y));
            }
        }
        Stroke::Scalar(c) => {
            for &unit in c.encode_utf16(&mut [0; 2]).iter() {
                result.push(key(unit, KEYEVENTF_UNICODE, true));
                result.push(key(unit, KEYEVENTF_UNICODE, false));
            }
        }
        Stroke::Edge(Control::Key(usage), down) => {
            let (code, extended) = scan(usage)?;
            let mut flags = KEYEVENTF_SCANCODE;
            if extended {
                flags |= KEYEVENTF_EXTENDEDKEY;
            }
            result.push(key(code, flags, down));
        }
        Stroke::Edge(Control::Button(b), down) => {
            if down && !position.is_some_and(|(x, y)| area.contains(x, y)) {
                return None;
            }
            let flag = match (b, down) {
                (1, true) => MOUSEEVENTF_LEFTDOWN,
                (1, false) => MOUSEEVENTF_LEFTUP,
                (2, true) => MOUSEEVENTF_RIGHTDOWN,
                (2, false) => MOUSEEVENTF_RIGHTUP,
                (3, true) => MOUSEEVENTF_MIDDLEDOWN,
                (3, false) => MOUSEEVENTF_MIDDLEUP,
                _ => return None,
            };
            result.push(mouse(flag, 0, 0, 0));
        }
        _ => return None,
    }
    Some(result)
}

#[derive(Default)]
pub struct WinInput;
impl Sink for WinInput {
    fn permitted(&self) -> bool {
        desktop_available()
    }
    fn position(&self) -> Option<(i32, i32)> {
        let mut p = POINT::default();
        unsafe { GetCursorPos(&mut p) }.ok()?;
        Some((p.x, p.y))
    }
    fn post(&mut self, area: Bounds, s: Stroke) -> bool {
        if !desktop_available() {
            return false;
        }
        let desktop = unsafe {
            let left = GetSystemMetrics(SM_XVIRTUALSCREEN);
            let top = GetSystemMetrics(SM_YVIRTUALSCREEN);
            Bounds::edges(
                left,
                top,
                left + GetSystemMetrics(SM_CXVIRTUALSCREEN),
                top + GetSystemMetrics(SM_CYVIRTUALSCREEN),
            )
        };
        // Releases must remain possible after an output has disappeared.
        let Some(events) = inputs(s, area, desktop.unwrap_or(area), self.position()) else {
            return false;
        };
        let size = std::mem::size_of::<INPUT>() as i32;
        let sent = unsafe { SendInput(&events, size) } as usize;
        if matches!(s, Stroke::Scalar(_)) && sent % 2 == 1 && sent < events.len() {
            // A partial Unicode injection may have ended on a key down.
            unsafe {
                SendInput(&events[sent..=sent], size);
            }
        }
        sent == events.len()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn exact_win32_records_without_posting_to_a_real_desktop() {
        let b = Bounds::edges(-1080, 0, 1920, 1920).unwrap();
        let plan = |s| inputs(s, b, b, Some((20, 20))).unwrap();
        unsafe {
            let a = plan(Stroke::Edge(Control::Key(227), false))[0].Anonymous.ki;
            assert_eq!(a.wScan, 91);
            assert_eq!(
                a.dwFlags,
                KEYEVENTF_EXTENDEDKEY | KEYEVENTF_SCANCODE | KEYEVENTF_KEYUP
            );
            assert_eq!(a.dwExtraInfo, MARKER);
            let w = plan(Stroke::Wheel(-9, 6));
            assert_eq!(w[0].Anonymous.mi.dwFlags, MOUSEEVENTF_HWHEEL);
            assert_eq!(w[0].Anonymous.mi.mouseData as i32, -9);
            assert_eq!(w[1].Anonymous.mi.mouseData, 6);
            assert_eq!(w[1].Anonymous.mi.dwFlags, MOUSEEVENTF_WHEEL);
            assert_eq!(plan(Stroke::Scalar('🚲')).len(), 4);
            let drag = plan(Stroke::Move(-2000, 0))[0].Anonymous.mi;
            assert!(drag.dwFlags.contains(MOUSEEVENTF_VIRTUALDESK));
            for (b, flag) in [
                (1, MOUSEEVENTF_LEFTUP),
                (2, MOUSEEVENTF_RIGHTUP),
                (3, MOUSEEVENTF_MIDDLEUP),
            ] {
                assert_eq!(
                    plan(Stroke::Edge(Control::Button(b), false))[0]
                        .Anonymous
                        .mi
                        .dwFlags,
                    flag
                );
            }
        }
    }
}
