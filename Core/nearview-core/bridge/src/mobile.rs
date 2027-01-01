use super::ViewerError;
use nearview_core::{
    display::{DisplayInventory, DisplaySwitched, SelectDisplay},
    input::{Action, Control, Cutoff, Ledger},
    viewport::{Mode, Point, Viewport},
};
use std::sync::{Arc, Mutex};

#[derive(uniffi::Record)]
pub struct Monitor {
    pub display_id: u32,
    pub label: String,
    pub pixel_width: u16,
    pub pixel_height: u16,
    pub logical_width: u16,
    pub logical_height: u16,
    pub scale_factor: f64,
    pub is_primary: bool,
    pub is_active: bool,
    pub is_built_in: bool,
}
pub(super) fn monitors(list: DisplayInventory) -> Vec<Monitor> {
    list.0
        .into_iter()
        .enumerate()
        .map(|(index, d)| Monitor {
            display_id: d.id,
            label: format!(
                "Display {}{}",
                index + 1,
                if d.built_in { " (Built-in)" } else { "" }
            ),
            pixel_width: d.pixel_width,
            pixel_height: d.pixel_height,
            logical_width: d.logical_width,
            logical_height: d.logical_height,
            scale_factor: f64::from(d.scale_milli) / 1000.,
            is_primary: d.primary,
            is_active: d.active,
            is_built_in: d.built_in,
        })
        .collect()
}
#[uniffi::export]
pub fn display_inventory(bytes: Vec<u8>) -> Result<Vec<Monitor>, ViewerError> {
    Ok(monitors(DisplayInventory::decode(&bytes)?))
}
#[uniffi::export]
pub fn select_display_payload(display_id: u32) -> Result<Vec<u8>, ViewerError> {
    Ok(SelectDisplay(display_id).encode()?.to_vec())
}
#[derive(uniffi::Record)]
pub struct SwitchedMonitor {
    pub display_id: u32,
    pub width: u16,
    pub height: u16,
    pub scale_factor: f64,
}
impl From<DisplaySwitched> for SwitchedMonitor {
    fn from(d: DisplaySwitched) -> Self {
        Self {
            display_id: d.id,
            width: d.width,
            height: d.height,
            scale_factor: f64::from(d.scale_milli) / 1000.,
        }
    }
}
#[uniffi::export]
pub fn display_switched(bytes: Vec<u8>) -> Result<SwitchedMonitor, ViewerError> {
    Ok(DisplaySwitched::decode(&bytes)?.into())
}

#[derive(uniffi::Record)]
pub struct MobileViewport {
    pub width: f64,
    pub height: f64,
    pub video_width: f64,
    pub video_height: f64,
    pub scale: f64,
    pub pan_x: f64,
    pub pan_y: f64,
}
impl MobileViewport {
    fn resolve(self) -> Result<Viewport, ViewerError> {
        Ok(Viewport::presented(
            Point::new(self.width, self.height),
            Point::new(self.video_width, self.video_height),
            self.scale,
            Point::new(self.pan_x, self.pan_y),
        )?)
    }
}
#[derive(uniffi::Record)]
pub struct MobileFrame {
    pub scale: f64,
    pub pan_x: f64,
    pub pan_y: f64,
    pub left: f64,
    pub top: f64,
    pub width: f64,
    pub height: f64,
}
#[derive(uniffi::Record)]
pub struct MobilePoint {
    pub x: f64,
    pub y: f64,
}
impl From<Point> for MobilePoint {
    fn from(p: Point) -> Self {
        Self { x: p.x, y: p.y }
    }
}
impl From<Viewport> for MobileFrame {
    fn from(v: Viewport) -> Self {
        Self {
            scale: v.scale,
            pan_x: v.pan.x,
            pan_y: v.pan.y,
            left: v.origin.x,
            top: v.origin.y,
            width: v.size.x,
            height: v.size.y,
        }
    }
}

#[derive(uniffi::Enum)]
pub enum ViewportMode {
    Fit,
    Readable,
    Actual,
}
#[uniffi::export]
pub fn initial_viewport_mode(width: f64, height: f64, tablet: bool) -> ViewportMode {
    match Mode::initial(Point::new(width, height), tablet) {
        Mode::Fit => ViewportMode::Fit,
        Mode::Readable => ViewportMode::Readable,
        Mode::Actual => ViewportMode::Actual,
    }
}

#[uniffi::export]
pub fn frame_for_mode(
    view: MobileViewport,
    mode: ViewportMode,
    density: f64,
) -> Result<MobileFrame, ViewerError> {
    let preset = match mode {
        ViewportMode::Fit => Mode::Fit,
        ViewportMode::Readable => Mode::Readable,
        ViewportMode::Actual => Mode::Actual,
    };
    Ok(view.resolve()?.preset(preset, density)?.into())
}
#[uniffi::export]
pub fn follow_cursor(
    view: MobileViewport,
    unit_x: f64,
    unit_y: f64,
    edge: f64,
) -> Result<MobileFrame, ViewerError> {
    Ok(view
        .resolve()?
        .follow(Point::new(unit_x, unit_y), edge)?
        .into())
}
#[uniffi::export]
pub fn keyboard_frame(
    view: MobileViewport,
    keyboard_inset_px: f64,
    density: f64,
    unit_x: f64,
    unit_y: f64,
) -> Result<MobileFrame, ViewerError> {
    Ok(view
        .resolve()?
        .keyboard(keyboard_inset_px, density, Point::new(unit_x, unit_y))?
        .into())
}
#[uniffi::export]
pub fn step_pan(
    view: MobileViewport,
    target_x: f64,
    target_y: f64,
    elapsed_ms: f64,
    density: f64,
    reduce_motion: bool,
) -> Result<MobileFrame, ViewerError> {
    Ok(view
        .resolve()?
        .step(
            Point::new(target_x, target_y),
            elapsed_ms,
            density,
            reduce_motion,
        )?
        .into())
}

#[uniffi::export]
pub fn adjust_viewport(
    view: MobileViewport,
    factor: f64,
    focus_x: f64,
    focus_y: f64,
    dx: f64,
    dy: f64,
) -> Result<MobileFrame, ViewerError> {
    let v = view
        .resolve()?
        .adjusted(factor, Point::new(focus_x, focus_y), Point::new(dx, dy))?;
    Ok(v.into())
}
#[uniffi::export]
pub fn project_touch(
    view: MobileViewport,
    x: f64,
    y: f64,
) -> Result<Option<MobilePoint>, ViewerError> {
    Ok(view.resolve()?.project(Point::new(x, y)).map(Into::into))
}
#[uniffi::export]
pub fn trackpad_delta(
    view: MobileViewport,
    dx: f64,
    dy: f64,
    elapsed_ms: f64,
    sensitivity: f64,
    logical_width: f64,
) -> Result<MobilePoint, ViewerError> {
    Ok(view
        .resolve()?
        .trackpad(Point::new(dx, dy), elapsed_ms, sensitivity, logical_width)?
        .into())
}

/// Apple uses the Swift QUIC sender. Apply the exact same ordered edge
/// validator as the Rust viewer before submitting physical controls to it.
/// Positive values are HID usages, negative values are mouse buttons.
#[derive(uniffi::Object, Default)]
pub struct MobileLedger {
    inner: Mutex<Ledger>,
}
#[uniffi::export]
impl MobileLedger {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::new(Self::default())
    }
    pub fn transition(&self, code: i32, down: bool) -> bool {
        let control = match code {
            -3..=-1 => Control::Button((-code) as u8),
            1..=231 => Control::Key(code as u16),
            _ => return false,
        };
        self.inner
            .lock()
            .is_ok_and(|mut ledger| ledger.apply(&Action::Change(control, down)).is_ok())
    }
    pub fn release_all(&self) -> Vec<i32> {
        self.inner
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .cutoff(Cutoff::Background)
            .into_iter()
            .map(|key| match key {
                Control::Key(u) => i32::from(u),
                Control::Button(b) => -i32::from(b),
            })
            .collect()
    }
}

/// This object is never reachable from the viewer's command decoder.
#[derive(uniffi::Object, Default)]
pub struct ArmedApproval {
    inner: Mutex<nearview_core::approval::InteractiveLease>,
}
#[uniffi::export]
impl ArmedApproval {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::new(Self::default())
    }
    pub fn remember(&self, generation: u64, peer: String) -> bool {
        let Ok(pin) = peer.parse() else { return false };
        self.inner
            .lock()
            .is_ok_and(|mut lease| lease.remember(generation, pin))
    }
    pub fn permits(&self, generation: u64, peer: String) -> bool {
        let Ok(pin) = peer.parse() else {
            self.forget();
            return false;
        };
        self.inner
            .lock()
            .is_ok_and(|mut lease| lease.permits(generation, pin))
    }
    pub fn set_paused(&self, generation: u64, peer: String, paused: bool) -> bool {
        let Ok(pin) = peer.parse() else { return false };
        self.inner
            .lock()
            .is_ok_and(|mut lease| lease.set_paused(generation, pin, paused))
    }
    pub fn paused(&self) -> bool {
        self.inner.lock().map_or(true, |lease| lease.paused())
    }
    pub fn forget(&self) {
        self.inner
            .lock()
            .unwrap_or_else(|err| err.into_inner())
            .forget();
    }
    pub fn finish(&self) {
        self.inner
            .lock()
            .unwrap_or_else(|err| err.into_inner())
            .finish();
    }
}

/// Keyboard validation stays separate from the stricter, single-line macro API.
#[uniffi::export]
pub fn compose_valid(text: String) -> bool {
    nearview_core::typing::compose(&text).is_ok()
}

#[uniffi::export]
pub fn shortcut_usage(text: String) -> Option<u16> {
    nearview_core::typing::usage(&text)
}

#[uniffi::export]
pub fn compose_parts(text: String) -> Result<Vec<String>, ViewerError> {
    Ok(nearview_core::typing::parts(&text)?)
}

#[uniffi::export]
pub fn sticky_tap(held: bool, locked: bool, interval_ms: u64) -> u8 {
    nearview_core::typing::sticky_tap(held, locked, interval_ms) as u8
}
