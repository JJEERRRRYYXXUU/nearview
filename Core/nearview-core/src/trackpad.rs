//! Trackpad v1. Never extend the frozen hello, pointer datagram or key grammar.
//! The first pipeline echo is an offer. An old host consumes an ordinary sample
//! and a new host replies once with the selected OS in the opaque sample ID.
use crate::{
    input::{Action, Control, Cutoff, Ledger},
    pairing::HostPlatform,
    Error, Result,
};
use std::time::{Duration, Instant};

mod contacts;
pub use contacts::*;

// Trackpad v1 retains its original wire limits. Both the sender and receiver
// independently limit a sample to one ~12% step, even after coalescing.
const PINCH_STEP: i32 = 115_000;
const PINCH_IDLE: Duration = Duration::from_millis(250);
const ZOOM_INTERVAL: Duration = Duration::from_millis(110);

pub const OFFER: u64 = 0x4e56_5041_4401_0000;
pub fn platform(id: u64) -> Option<HostPlatform> {
    if id & !0xff != OFFER {
        return None;
    }
    match id & 0xff {
        1 => Some(HostPlatform::Macos),
        2 => Some(HostPlatform::Windows),
        3 => Some(HostPlatform::Linux),
        _ => None,
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
#[repr(u8)]
pub enum Phase {
    Began = 1,
    Changed,
    Ended,
    Cancelled,
    Momentum,
}
impl Phase {
    pub fn finished(self) -> bool {
        matches!(self, Self::Ended | Self::Cancelled)
    }
}
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
#[repr(u8)]
pub enum Direction {
    Left = 1,
    Right,
}
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
#[repr(u8)]
pub enum Snap {
    Left = 1,
    Right,
    Maximize,
}

/// Scroll is in 1/64 px, pinch is a signed log ratio (millionths) so
/// successive scale changes add without changing the zoom anchor.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Trackpad {
    TrackpadScroll {
        dx_px: i32,
        dy_px: i32,
        phase: Phase,
        natural_scroll: bool,
    },
    TrackpadPinch {
        scale_delta: i32,
        velocity: i32,
        phase: Phase,
    },
    SecondaryClick,
    MiddleClick,
    TapDrag(Phase),
    SwitchSpace(Direction),
    SwitchWindow(Direction, Phase),
    ShowAllWindows,
    AppExposeOrShowDesktop,
    SwitchVirtualDesktop(Direction),
    ShowDesktop,
    NotificationCenter,
    WindowsSnap(Snap),
    WindowsSearch,
}
impl Trackpad {
    pub fn continuous(self) -> bool {
        matches!(
            self,
            Self::TrackpadScroll {
                phase: Phase::Changed | Phase::Momentum,
                ..
            } | Self::TrackpadPinch {
                phase: Phase::Changed,
                ..
            }
        )
    }
    pub fn merge(&mut self, next: Self) -> bool {
        if !self.continuous() {
            return false;
        }
        let merged = match (*self, next) {
            (
                Self::TrackpadScroll {
                    dx_px: x,
                    dy_px: y,
                    phase: p,
                    natural_scroll: n,
                },
                Self::TrackpadScroll {
                    dx_px,
                    dy_px,
                    phase,
                    natural_scroll,
                },
            ) if p == phase && n == natural_scroll => Self::TrackpadScroll {
                dx_px: x.saturating_add(dx_px),
                dy_px: y.saturating_add(dy_px),
                phase,
                natural_scroll,
            },
            (
                Self::TrackpadPinch { scale_delta: a, .. },
                Self::TrackpadPinch {
                    scale_delta,
                    velocity,
                    phase: Phase::Changed,
                },
            ) if a.signum() == scale_delta.signum() && self.valid() && next.valid() => {
                Self::TrackpadPinch {
                    scale_delta: (a + scale_delta).clamp(-PINCH_STEP, PINCH_STEP),
                    velocity,
                    phase: Phase::Changed,
                }
            }
            _ => return false,
        };
        if !merged.valid() {
            return false;
        }
        *self = merged;
        true
    }
    fn valid(self) -> bool {
        use Trackpad::*;
        match self {
            TrackpadScroll {
                dx_px,
                dy_px,
                phase,
                ..
            } => {
                dx_px.unsigned_abs() <= 262_144
                    && dy_px.unsigned_abs() <= 262_144
                    && (!phase.finished() || (dx_px, dy_px) == (0, 0))
            }
            TrackpadPinch {
                scale_delta,
                velocity,
                phase,
            } => {
                phase != Phase::Momentum
                    && scale_delta.unsigned_abs() <= 500_000
                    && velocity.unsigned_abs() <= 32_000
                    && (!phase.finished() || (scale_delta, velocity) == (0, 0))
            }
            TapDrag(phase) | SwitchWindow(_, phase) => phase != Phase::Momentum,
            _ => true,
        }
    }
    pub fn encode(self) -> Result<Vec<u8>> {
        if !self.valid() {
            return Err(Error::Malformed);
        }
        let mut out = vec![7, 1];
        use Trackpad::*;
        match self {
            TrackpadScroll {
                dx_px,
                dy_px,
                phase,
                natural_scroll,
            } => {
                out.extend([1, phase as u8, u8::from(natural_scroll)]);
                out.extend(dx_px.to_be_bytes());
                out.extend(dy_px.to_be_bytes());
            }
            TrackpadPinch {
                scale_delta,
                velocity,
                phase,
            } => {
                out.extend([2, phase as u8]);
                out.extend(scale_delta.to_be_bytes());
                out.extend(velocity.to_be_bytes());
            }
            SecondaryClick => out.push(3),
            MiddleClick => out.push(4),
            TapDrag(p) => out.extend([5, p as u8]),
            SwitchSpace(d) => out.extend([6, d as u8]),
            SwitchWindow(d, p) => out.extend([7, d as u8, p as u8]),
            ShowAllWindows => out.push(8),
            AppExposeOrShowDesktop => out.push(9),
            SwitchVirtualDesktop(d) => out.extend([10, d as u8]),
            ShowDesktop => out.push(11),
            NotificationCenter => out.push(12),
            WindowsSnap(s) => out.extend([13, s as u8]),
            WindowsSearch => out.push(14),
        }
        Ok(out)
    }
    pub fn decode(bytes: &[u8]) -> Result<Self> {
        use Trackpad::*;
        let phase = |n: &u8| match n {
            1 => Ok(Phase::Began),
            2 => Ok(Phase::Changed),
            3 => Ok(Phase::Ended),
            4 => Ok(Phase::Cancelled),
            5 => Ok(Phase::Momentum),
            _ => Err(Error::Malformed),
        };
        let dir = |n: &u8| match n {
            1 => Ok(Direction::Left),
            2 => Ok(Direction::Right),
            _ => Err(Error::Malformed),
        };
        let int = |data: &[u8]| -> Result<i32> {
            Ok(i32::from_be_bytes(
                data.try_into().map_err(|_| Error::Malformed)?,
            ))
        };
        let Some(data) = bytes.strip_prefix(&[7, 1]) else {
            return Err(Error::Unsupported);
        };
        let value = match data {
            [1, p, n @ 0..=1, v @ ..] if v.len() == 8 => TrackpadScroll {
                dx_px: int(&v[..4])?,
                dy_px: int(&v[4..])?,
                phase: phase(p)?,
                natural_scroll: *n != 0,
            },
            [2, p, v @ ..] if v.len() == 8 => TrackpadPinch {
                scale_delta: int(&v[..4])?,
                velocity: int(&v[4..])?,
                phase: phase(p)?,
            },
            [3] => SecondaryClick,
            [4] => MiddleClick,
            [5, p] => TapDrag(phase(p)?),
            [6, d] => SwitchSpace(dir(d)?),
            [7, d, p] => SwitchWindow(dir(d)?, phase(p)?),
            [8] => ShowAllWindows,
            [9] => AppExposeOrShowDesktop,
            [10, d] => SwitchVirtualDesktop(dir(d)?),
            [11] => ShowDesktop,
            [12] => NotificationCenter,
            [13, n] => WindowsSnap(match n {
                1 => Snap::Left,
                2 => Snap::Right,
                3 => Snap::Maximize,
                _ => return Err(Error::Malformed),
            }),
            [14] => WindowsSearch,
            _ => return Err(Error::Malformed),
        };
        if value.valid() {
            Ok(value)
        } else {
            Err(Error::Malformed)
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Operation {
    Edge(Control, bool),
    Pixels(f64, f64),
    /// Signed WM_MOUSEHWHEEL / WM_MOUSEWHEEL units. 120 units per detent.
    Wheel(i32, i32),
    /// One app zoom shortcut. Quartz sets Command on the two key events
    /// directly, so no modifier ever needs a separate global press.
    MacZoom(bool),
    MacNotificationCenter,
}

#[derive(Default, Clone)]
struct Pinch {
    residual: i32,
    travel: i32,
    sample: Option<(Instant, i32)>,
    last_step: Option<Instant>,
}
impl Pinch {
    fn finish(&mut self) {
        // A quick lift, cancel, or pause must not bypass the host cooldown.
        self.residual = 0;
        self.travel = 0;
        self.sample = None;
    }
    fn advance(&mut self, delta: i32, now: Instant) -> Option<i32> {
        if delta == 0 {
            return None;
        }
        let direction = delta.signum();
        let reversing = self.sample.is_some_and(|(t, prior)| {
            prior != direction && now.saturating_duration_since(t) < Duration::from_millis(25)
        });
        if self
            .sample
            .is_some_and(|(t, _)| now.saturating_duration_since(t) > PINCH_IDLE)
        {
            self.residual = 0;
        }
        self.sample = Some((now, direction));
        let sum = self.residual + delta.clamp(-PINCH_STEP, PINCH_STEP);
        // Keep only net movement during a burst. Opposing movement cancels
        // the pending delta. Nothing is scheduled to replay after a lift.
        self.residual = sum.clamp(-PINCH_STEP, PINCH_STEP);
        if self.travel == 6 * direction && self.residual.signum() == direction {
            self.residual = 0;
        }
        if reversing
            || self.residual != direction * PINCH_STEP
            || self
                .last_step
                .is_some_and(|t| now.saturating_duration_since(t) < ZOOM_INTERVAL)
        {
            return None;
        }
        self.last_step = Some(now);
        self.travel += direction;
        self.residual = if self.travel.abs() == 6 {
            0
        } else {
            sum % PINCH_STEP
        };
        Some(direction)
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq)]
enum Active {
    #[default]
    Idle,
    Drag,
    Switch(Direction),
    Scroll(bool),
    Pinch,
}

/// One mapper per grant. Stage a complete plan before any native event is
/// posted. The injector independently records each edge before the OS call.
#[derive(Default, Clone)]
pub struct Mapper {
    active: Active,
    ledger: Ledger,
    pinch: Pinch,
    remainder: (i32, i32),
}
fn chord(out: &mut Vec<Operation>, keys: &[u16]) {
    for &k in keys {
        out.push(Operation::Edge(Control::Key(k), true))
    }
    for &k in keys.iter().rev() {
        out.push(Operation::Edge(Control::Key(k), false))
    }
}
impl Mapper {
    pub fn active(&self) -> bool {
        self.active != Active::Idle
    }
    pub fn held(&self) -> &[Control] {
        self.ledger.held()
    }
    pub fn clear(&mut self, why: Cutoff) -> Vec<Control> {
        let releases = self.ledger.cutoff(why);
        self.active = Active::Idle;
        self.pinch.finish();
        self.remainder = (0, 0);
        releases
    }
    pub fn cancel(&self) -> Option<Trackpad> {
        use Trackpad::*;
        let phase = Phase::Cancelled;
        match self.active {
            Active::Idle => None,
            Active::Drag => Some(TapDrag(phase)),
            Active::Switch(dir) => Some(SwitchWindow(dir, phase)),
            Active::Scroll(natural_scroll) => Some(TrackpadScroll {
                dx_px: 0,
                dy_px: 0,
                phase,
                natural_scroll,
            }),
            Active::Pinch => Some(TrackpadPinch {
                scale_delta: 0,
                velocity: 0,
                phase,
            }),
        }
    }
    pub fn apply(&mut self, host: HostPlatform, g: Trackpad) -> Result<Vec<Operation>> {
        self.apply_at(host, g, Instant::now())
    }
    /// Only the local monotonic dispatch clock can admit a zoom action.
    /// Never derive this time from a packet, its velocity or a viewer clock.
    pub fn apply_at(
        &mut self,
        host: HostPlatform,
        g: Trackpad,
        now: Instant,
    ) -> Result<Vec<Operation>> {
        if !g.valid() {
            return Err(Error::Malformed);
        }
        let mut next = self.clone();
        let output = next.plan(host, g, now)?;
        for op in &output {
            if let Operation::Edge(control, down) = op {
                next.ledger.apply(&Action::Change(*control, *down))?;
            }
        }
        *self = next;
        Ok(output)
    }
    fn plan(&mut self, host: HostPlatform, g: Trackpad, now: Instant) -> Result<Vec<Operation>> {
        use Operation::*;
        use Phase::*;
        use Trackpad::*;
        let mac = host == HostPlatform::Macos;
        let win = host == HostPlatform::Windows;
        if host == HostPlatform::Unknown {
            return Err(Error::Unsupported);
        }
        let mut out = Vec::new();
        let arrow = |dir| if dir == Direction::Left { 80 } else { 79 };
        let idle = self.active == Active::Idle;
        match g {
            TapDrag(Began) if idle => {
                self.active = Active::Drag;
                out.push(Edge(Control::Button(1), true));
            }
            TapDrag(p) if !matches!(p, Began) && self.active == Active::Drag => {
                if p.finished() {
                    self.active = Active::Idle;
                    out.push(Edge(Control::Button(1), false))
                }
            }
            SwitchWindow(dir, p)
                if (idle && p == Began)
                    || (p != Began && matches!(self.active, Active::Switch(_))) =>
            {
                let key = Control::Key(if mac { 227 } else { 226 });
                if p == Began {
                    out.push(Edge(key, true))
                }
                if p.finished() {
                    if p == Cancelled {
                        chord(&mut out, &[41])
                    }
                    out.push(Edge(key, false));
                    self.active = Active::Idle;
                } else {
                    self.active = Active::Switch(dir);
                    if dir == Direction::Left {
                        chord(&mut out, &[225, 43])
                    } else {
                        chord(&mut out, &[43])
                    }
                }
            }
            TrackpadScroll {
                dx_px,
                dy_px,
                phase,
                natural_scroll,
            } if (idle && phase == Began)
                || (phase != Began && self.active == Active::Scroll(natural_scroll)) =>
            {
                if phase.finished() {
                    self.active = Active::Idle;
                    self.remainder = (0, 0);
                } else {
                    self.active = Active::Scroll(natural_scroll);
                    let k = if natural_scroll { 1 } else { -1 };
                    if win {
                        // 48 logical pixels per detent. Win32 horizontal
                        // positive points right. Finger movement moves content.
                        let x = self.remainder.0 - dx_px * k * 5;
                        let y = self.remainder.1 + dy_px * k * 5;
                        self.remainder = (x % 128, y % 128);
                        if x / 128 != 0 || y / 128 != 0 {
                            out.push(Wheel(x / 128, y / 128))
                        }
                    } else if dx_px != 0 || dy_px != 0 {
                        out.push(Pixels(
                            f64::from(k * dx_px) / 64.,
                            f64::from(k * dy_px) / 64.,
                        ))
                    }
                }
            }
            TrackpadPinch {
                scale_delta, phase, ..
            } if (idle && phase == Began) || (phase != Began && self.active == Active::Pinch) => {
                if phase.finished() {
                    self.pinch.finish();
                    self.active = Active::Idle
                } else {
                    self.active = Active::Pinch;
                    if let Some(direction) = self.pinch.advance(scale_delta, now) {
                        if mac {
                            out.push(MacZoom(direction > 0));
                        } else if win {
                            out.extend([
                                Edge(Control::Key(224), true),
                                Wheel(0, direction * 120),
                                Edge(Control::Key(224), false),
                            ])
                        } else {
                            chord(&mut out, &[224, if direction > 0 { 46 } else { 45 }]);
                        }
                    }
                }
            }
            _ if !idle => return Err(Error::State),
            SecondaryClick | MiddleClick => {
                let b = Control::Button(if g == SecondaryClick { 2 } else { 3 });
                out.extend([Edge(b, true), Edge(b, false)]);
            }
            SwitchSpace(d) | SwitchVirtualDesktop(d) => {
                if win {
                    chord(&mut out, &[227, 224, arrow(d)])
                } else if mac {
                    chord(&mut out, &[224, arrow(d)])
                } else {
                    chord(&mut out, &[224, 226, arrow(d)])
                }
            }
            ShowAllWindows if mac => chord(&mut out, &[224, 82]),
            ShowAllWindows => chord(&mut out, &[227, 43]),
            AppExposeOrShowDesktop if mac => chord(&mut out, &[224, 81]),
            ShowDesktop if mac => chord(&mut out, &[68]),
            AppExposeOrShowDesktop | ShowDesktop => chord(&mut out, &[227, 7]),
            NotificationCenter if mac => out.push(MacNotificationCenter),
            NotificationCenter => chord(&mut out, &[227, 17]),
            WindowsSnap(side) if win => chord(
                &mut out,
                &[
                    227,
                    match side {
                        Snap::Left => 80,
                        Snap::Right => 79,
                        Snap::Maximize => 82,
                    },
                ],
            ),
            WindowsSearch if win => chord(&mut out, &[227, 22]),
            WindowsSearch if mac => chord(&mut out, &[227, 44]),
            WindowsSearch => chord(&mut out, &[227]),
            _ => return Err(Error::State),
        }
        Ok(out)
    }
}
