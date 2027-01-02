//! Bindings carry commands and presentation effects only. Session, grant,
//! sequence and geometry are added by the existing authenticated sender.
use super::{MobilePoint, ViewerError};
use nearview_core::{
    input::{Control, Cutoff},
    pairing::HostPlatform,
    trackpad::{
        Direction, Effect, Mapper, Operation, Options, Phase, Recognizer, Snap, ThreeTap, Trackpad,
    },
    viewport::Point,
};
use std::sync::{Arc, Mutex};

#[derive(uniffi::Enum)]
pub enum PadTap {
    Middle,
    Keyboard,
    Search,
}
#[derive(uniffi::Record)]
pub struct PadSettings {
    pub natural: bool,
    pub local_pinch: bool,
    pub switch_windows: bool,
    pub three_tap: PadTap,
    pub reduced_motion: bool,
}
impl From<PadSettings> for Options {
    fn from(v: PadSettings) -> Self {
        Self {
            natural: v.natural,
            local_pinch: v.local_pinch,
            switch_windows: v.switch_windows,
            three_tap: match v.three_tap {
                PadTap::Middle => ThreeTap::Middle,
                PadTap::Keyboard => ThreeTap::Keyboard,
                PadTap::Search => ThreeTap::Search,
            },
            reduced_motion: v.reduced_motion,
        }
    }
}

#[derive(uniffi::Enum)]
pub enum PadEffect {
    Click,
    Keyboard,
    Move {
        x: f64,
        y: f64,
        elapsed_ms: f64,
    },
    LocalZoom {
        factor: f64,
        x: f64,
        y: f64,
        dx: f64,
        dy: f64,
    },
    Send {
        payload: Vec<u8>,
        haptic: bool,
    },
}
impl From<Effect> for PadEffect {
    fn from(e: Effect) -> Self {
        match e {
            Effect::Primary => Self::Click,
            Effect::Keyboard => Self::Keyboard,
            Effect::Move(p, elapsed_ms) => Self::Move {
                x: p.x,
                y: p.y,
                elapsed_ms,
            },
            Effect::LocalZoom {
                factor,
                focus,
                offset,
            } => Self::LocalZoom {
                factor,
                x: focus.x,
                y: focus.y,
                dx: offset.x,
                dy: offset.y,
            },
            Effect::Remote(g) => Self::Send {
                payload: g.encode().expect("bounded recognizer output"),
                haptic: matches!(
                    g,
                    Trackpad::TapDrag(Phase::Began)
                        | Trackpad::SecondaryClick
                        | Trackpad::MiddleClick
                ),
            },
        }
    }
}
#[derive(uniffi::Record)]
pub struct PadFrame {
    pub effects: Vec<PadEffect>,
    pub needs_frame: bool,
}
#[derive(Default, uniffi::Object)]
pub struct PadContacts(Mutex<Recognizer>);
fn points(p: Vec<MobilePoint>) -> Vec<Point> {
    p.into_iter().map(|v| Point::new(v.x, v.y)).collect()
}
impl PadContacts {
    fn run(&self, f: impl FnOnce(&mut Recognizer) -> Vec<Effect>) -> PadFrame {
        let mut state = self.0.lock().unwrap_or_else(|poison| poison.into_inner());
        let effects = f(&mut state).into_iter().map(PadEffect::from).collect();
        PadFrame {
            effects,
            needs_frame: state.needs_frame(),
        }
    }
}
#[uniffi::export]
impl PadContacts {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::new(Self::default())
    }
    pub fn begin(&self, contacts: Vec<MobilePoint>, time: f64, options: PadSettings) -> PadFrame {
        self.run(|s| s.begin(&points(contacts), time, options.into()))
    }
    pub fn update(&self, contacts: Vec<MobilePoint>, time: f64) -> PadFrame {
        self.run(|s| s.update(&points(contacts), time))
    }
    pub fn end(&self, time: f64) -> PadFrame {
        self.run(|s| s.end(time))
    }
    pub fn frame(&self, time: f64) -> PadFrame {
        self.run(|s| s.frame(time))
    }
    pub fn cancel(&self) -> PadFrame {
        self.run(Recognizer::cancel)
    }
}

#[derive(uniffi::Enum)]
pub enum PadShortcut {
    SnapLeft,
    SnapRight,
    Maximize,
    AllWindows,
    Desktop,
    Notifications,
    Search,
    Expose,
    SpaceLeft,
    SpaceRight,
}
#[uniffi::export]
pub fn pad_shortcut(action: PadShortcut) -> Vec<u8> {
    use PadShortcut::*;
    match action {
        SnapLeft => Trackpad::WindowsSnap(Snap::Left),
        SnapRight => Trackpad::WindowsSnap(Snap::Right),
        Maximize => Trackpad::WindowsSnap(Snap::Maximize),
        AllWindows => Trackpad::ShowAllWindows,
        Desktop => Trackpad::ShowDesktop,
        Notifications => Trackpad::NotificationCenter,
        Search => Trackpad::WindowsSearch,
        Expose => Trackpad::AppExposeOrShowDesktop,
        SpaceLeft => Trackpad::SwitchSpace(Direction::Left),
        SpaceRight => Trackpad::SwitchSpace(Direction::Right),
    }
    .encode()
    .expect("discrete gestures have no numeric fields")
}

#[derive(uniffi::Enum)]
pub enum PadOperation {
    Key { usage: u16, down: bool },
    Button { number: u8, down: bool },
    Pixels { x: f64, y: f64 },
    Wheel { x: i32, y: i32 },
    MacNotificationCenter,
    MacZoom { increase: bool },
}
impl From<Operation> for PadOperation {
    fn from(op: Operation) -> Self {
        match op {
            Operation::Edge(Control::Key(usage), down) => Self::Key { usage, down },
            Operation::Edge(Control::Button(number), down) => Self::Button { number, down },
            Operation::Pixels(x, y) => Self::Pixels { x, y },
            Operation::Wheel(x, y) => Self::Wheel { x, y },
            Operation::MacNotificationCenter => Self::MacNotificationCenter,
            Operation::MacZoom(increase) => Self::MacZoom { increase },
        }
    }
}
#[derive(uniffi::Object)]
pub struct PadMapper {
    host: HostPlatform,
    state: Mutex<Mapper>,
}
#[uniffi::export]
impl PadMapper {
    #[uniffi::constructor]
    pub fn new(platform: String) -> Arc<Self> {
        let host = match platform.as_str() {
            "windows" => HostPlatform::Windows,
            "linux" => HostPlatform::Linux,
            "macos" => HostPlatform::Macos,
            _ => HostPlatform::Unknown,
        };
        Arc::new(Self {
            host,
            state: Mutex::default(),
        })
    }
    pub fn active(&self) -> bool {
        self.state
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .active()
    }
    pub fn translate(&self, payload: Vec<u8>) -> Result<Vec<PadOperation>, ViewerError> {
        let g = Trackpad::decode(&payload)?;
        let mut state = self.state.lock().map_err(|_| ViewerError::Ended)?;
        Ok(state
            .apply(self.host, g)?
            .into_iter()
            .map(PadOperation::from)
            .collect())
    }
    pub fn reset(&self) -> Vec<PadOperation> {
        self.state
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .clear(Cutoff::Pause)
            .into_iter()
            .map(|control| Operation::Edge(control, false).into())
            .collect()
    }
}
