//! Native adapters pass logical points, monotonic seconds and the complete
//! set of contacts. A lift ends the chord. Ignore survivors until all lift.
use super::{Direction, Phase, Trackpad, PINCH_IDLE, PINCH_STEP};
use crate::viewport::Point;

#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub enum ThreeTap {
    #[default]
    Middle,
    Keyboard,
    Search,
}
#[derive(Clone, Copy, Debug)]
pub struct Options {
    pub natural: bool,
    pub local_pinch: bool,
    pub switch_windows: bool,
    pub three_tap: ThreeTap,
    pub reduced_motion: bool,
}
impl Default for Options {
    fn default() -> Self {
        Self {
            natural: true,
            local_pinch: false,
            switch_windows: false,
            three_tap: ThreeTap::Middle,
            reduced_motion: false,
        }
    }
}
#[derive(Debug, Copy, Clone, PartialEq)]
pub enum Effect {
    Primary,
    Keyboard,
    Move(Point, f64),
    LocalZoom {
        factor: f64,
        focus: Point,
        offset: Point,
    },
    Remote(Trackpad),
}
#[derive(Default, Clone, Copy, PartialEq)]
enum Lock {
    #[default]
    Idle,
    Candidate,
    Move,
    Drag,
    Scroll,
    Momentum,
    Pinch,
    Switch(Direction),
    Discrete,
}
#[derive(Clone, Copy)]
struct Sample {
    center: Point,
    span: f64,
    time: f64,
}
impl Default for Sample {
    fn default() -> Self {
        Self {
            center: Point::new(0., 0.),
            span: 0.,
            time: 0.,
        }
    }
}
fn difference(a: Point, b: Point) -> Point {
    Point::new(a.x - b.x, a.y - b.y)
}
fn length(v: Point) -> f64 {
    v.x.hypot(v.y)
}

// Log ratios telescope. Measuring from the last *sent* span retains slow
// movement, while reversals between two dispatches cancel out exactly.
const PINCH_DEADZONE: i32 = 4_000;
const PINCH_INTERVAL: f64 = 1. / 60.;
fn pinch_delta(from: f64, to: f64) -> i32 {
    let log_scale = (to.max(8.) / from.max(8.)).ln();
    ((log_scale * 1e6).round() as i32).clamp(-PINCH_STEP, PINCH_STEP)
}
impl Sample {
    fn from(contacts: &[Point], time: f64) -> Option<Self> {
        if !(1..=4).contains(&contacts.len())
            || !time.is_finite()
            || time < 0.
            || contacts.iter().any(|p| {
                !p.x.is_finite() || !p.y.is_finite() || p.x.abs() > 65536. || p.y.abs() > 65536.
            })
        {
            return None;
        }
        let n = contacts.len() as f64;
        let center = Point::new(
            contacts.iter().map(|p| p.x).sum::<f64>() / n,
            contacts.iter().map(|p| p.y).sum::<f64>() / n,
        );
        // Twice the mean radius is the two-finger span and is independent
        // of UITouch set iteration order or Android pointer index changes.
        let span = 2.
            * contacts
                .iter()
                .map(|p| length(difference(*p, center)))
                .sum::<f64>()
            / n;
        Some(Self { center, span, time })
    }
}
#[derive(Default)]
pub struct Recognizer {
    options: Options,
    mode: Lock,
    count: usize,
    first: Sample,
    last: Sample,
    start: f64,
    last_tap: Option<Sample>,
    can_drag: bool,
    velocity: (f64, f64),
    inertial_start: f64,
    pending: Option<Trackpad>,
    sent: f64,
    pinch_base: f64,
    pinch_direction: i32,
    pinch_turn: Option<Sample>,
    step_x: f64,
    starts: Vec<Point>,
}

impl Recognizer {
    pub fn needs_frame(&self) -> bool {
        self.mode == Lock::Momentum
            || self.pending.is_some()
            || (self.mode == Lock::Pinch
                && !self.options.local_pinch
                && self.pinch_turn.is_none()
                && pinch_delta(self.pinch_base, self.last.span).abs() >= PINCH_DEADZONE)
    }
    pub fn begin(&mut self, points: &[Point], time: f64, options: Options) -> Vec<Effect> {
        let Some(s) = Sample::from(points, time) else {
            return self.cancel();
        };
        let mut out = Vec::new();
        if self.mode == Lock::Momentum {
            out = self.cancel()
        }
        if self.mode == Lock::Idle {
            self.options = options;
            self.start = time;
            self.can_drag = points.len() == 1
                && self.last_tap.is_some_and(|tap| {
                    (0.0..=0.220).contains(&(time - tap.time))
                        && length(difference(s.center, tap.center)) <= 28.
                });
        } else {
            if self.mode != Lock::Candidate
                || points.len() <= self.count
                || time < self.last.time
                || time - self.start > 0.22
            {
                return self.cancel();
            }
            self.can_drag = false;
        }
        self.last_tap = None;
        self.starts = points.to_vec();
        self.mode = Lock::Candidate;
        self.count = points.len();
        self.first = s;
        self.last = s;
        out
    }
    fn flush(&mut self, out: &mut Vec<Effect>, time: f64) {
        if let Some(g) = self.pending.take() {
            out.push(Effect::Remote(g));
            self.sent = time;
        }
    }
    fn emit(&mut self, out: &mut Vec<Effect>, g: Trackpad, time: f64) {
        if !self
            .pending
            .as_mut()
            .is_some_and(|pending| pending.merge(g))
        {
            self.flush(out, time);
            self.pending = Some(g);
        }
        if !g.continuous() || time - self.sent >= 1. / 90. {
            self.flush(out, time)
        }
    }
    fn scroll(&mut self, out: &mut Vec<Effect>, d: Point, phase: Phase, time: f64) {
        let ticks = |v: f64| (v * 64.).round().clamp(-262144., 262144.) as i32;
        self.emit(
            out,
            Trackpad::TrackpadScroll {
                dx_px: ticks(d.x),
                dy_px: ticks(d.y),
                phase,
                natural_scroll: self.options.natural,
            },
            time,
        );
    }
    fn pinch(&mut self, out: &mut Vec<Effect>, sample: Sample, time: f64, began: bool) {
        if time < sample.time {
            return;
        }
        if time - sample.time > PINCH_IDLE.as_secs_f64() {
            self.pinch_base = sample.span;
            self.pinch_turn = None;
            return;
        }
        if began || sample.time - self.last.time > PINCH_IDLE.as_secs_f64() {
            self.pinch_base = self.last.span;
            self.pinch_direction = 0;
            self.pinch_turn = None;
        }
        let elapsed = time - if began { self.last.time } else { self.sent };
        let scale_delta = pinch_delta(self.pinch_base, sample.span);
        // Batched touch input can repeat one side of a spike for several
        // display frames. Require fresh travel in the new direction over
        // two sampling intervals. A display tick alone cannot confirm it.
        if scale_delta.abs() >= PINCH_DEADZONE && self.pinch_direction == -scale_delta.signum() {
            if pinch_delta(self.last.span, sample.span) * self.pinch_direction >= PINCH_DEADZONE {
                self.pinch_turn = Some(sample);
            }
            let turn = self.pinch_turn.get_or_insert(sample);
            if sample.time - turn.time + 1e-9 < 2. * PINCH_INTERVAL
                || pinch_delta(turn.span, sample.span) * scale_delta.signum() < PINCH_DEADZONE
            {
                return;
            }
        }
        self.pinch_turn = None;
        if !began && (elapsed + 1e-9 < PINCH_INTERVAL || scale_delta.abs() < PINCH_DEADZONE) {
            return;
        }
        let rate = f64::from(scale_delta) / (1000. * elapsed.clamp(0.004, 0.1));
        out.push(Effect::Remote(Trackpad::TrackpadPinch {
            scale_delta,
            velocity: rate.round().clamp(-32_000., 32_000.) as i32,
            phase: if began { Phase::Began } else { Phase::Changed },
        }));
        self.pinch_base = sample.span;
        self.pinch_direction = scale_delta.signum();
        self.sent = time;
    }
    pub fn update(&mut self, points: &[Point], time: f64) -> Vec<Effect> {
        use Effect::Remote;
        use Lock::*;
        use Trackpad::*;
        if matches!(self.mode, Idle | Momentum | Discrete) {
            return Vec::new();
        }
        let Some(s) = Sample::from(points, time) else {
            return self.cancel();
        };
        if self.count != points.len() || time < self.last.time {
            return self.cancel();
        }
        let mut out = Vec::new();
        let total = difference(s.center, self.first.center);
        let dist = length(total);
        let span = (s.span - self.first.span).abs();
        let fresh = self.mode == Candidate;
        let direction = |x: f64| {
            if x < 0. {
                Direction::Left
            } else {
                Direction::Right
            }
        };
        if fresh {
            // Lock the dominant motion once. A diagonal scroll can never
            // become a pinch and local scale is never consulted for scroll.
            self.mode = match self.count {
                1 if dist >= 3. && self.can_drag => {
                    out.push(Remote(TapDrag(Phase::Began)));
                    Drag
                }
                1 if dist >= 3. => Move,
                // Closely placed fingers can begin below the nominal span.
                // Stabilize the scale denominator, not the initial contact gap.
                2 if span >= 6. && span > dist * 1.35 => Pinch,
                2 if dist >= 5. && dist * 1.35 >= span => Scroll,
                3 | 4 if span >= 26. && span > dist * 1.5 => {
                    out.push(Remote(ShowDesktop));
                    Discrete
                }
                3 | 4
                    if dist >= 30.
                        && dist * 1.5 >= span
                        && total.x.abs().max(total.y.abs())
                            >= 1.15 * total.x.abs().min(total.y.abs()) =>
                {
                    let d = direction(total.x);
                    if total.y.abs() > total.x.abs() {
                        out.push(Remote(if total.y < 0. {
                            ShowAllWindows
                        } else {
                            AppExposeOrShowDesktop
                        }));
                        Discrete
                    } else if self.count == 4 || time - self.start >= 0.45 {
                        out.push(Remote(SwitchVirtualDesktop(d)));
                        Discrete
                    } else if self.options.switch_windows {
                        self.step_x = s.center.x;
                        out.push(Remote(SwitchWindow(d, Phase::Began)));
                        Switch(d)
                    } else {
                        out.push(Remote(SwitchSpace(d)));
                        Discrete
                    }
                }
                _ => {
                    // Rotation or a single wandering contact suppresses taps,
                    // even when centroid and radius are unchanged.
                    if points
                        .iter()
                        .any(|p| !self.starts.iter().any(|q| length(difference(*p, *q)) < 10.))
                    {
                        self.starts.clear();
                    }
                    return out;
                }
            };
        }
        let d = difference(s.center, self.last.center);
        let dt = (time - self.last.time).clamp(0.004, 0.1);
        let phase = if fresh { Phase::Began } else { Phase::Changed };
        match self.mode {
            Move | Drag if length(d) > 0. => out.push(Effect::Move(d, 1000. * dt)),
            Scroll if length(d) == 0. => return out,
            Scroll => {
                let velocity =
                    |v: f64, prior: f64| (0.65 * v / dt + 0.35 * prior).clamp(-3600., 3600.);
                self.velocity = (
                    velocity(d.x, self.velocity.0),
                    velocity(d.y, self.velocity.1),
                );
                self.scroll(&mut out, d, phase, time);
            }
            Pinch if self.options.local_pinch => out.push(Effect::LocalZoom {
                factor: (s.span.max(8.) / self.last.span.max(8.)).clamp(0.61, 1.64),
                focus: self.last.center,
                offset: d,
            }),
            Pinch => self.pinch(&mut out, s, time, fresh),
            Switch(_) if (s.center.x - self.step_x).abs() >= 48. => {
                let dir = direction(s.center.x - self.step_x);
                self.mode = Switch(dir);
                self.step_x = s.center.x;
                out.push(Remote(SwitchWindow(dir, Phase::Changed)));
            }
            _ => {}
        }
        self.last = s;
        out
    }
    pub fn end(&mut self, time: f64) -> Vec<Effect> {
        if !time.is_finite() || time < self.last.time {
            return self.cancel();
        }
        let mut out = Vec::new();
        self.flush(&mut out, time);
        match self.mode {
            Lock::Candidate
                if self.count == 3
                    && !self.starts.is_empty()
                    && (0.45..=0.90).contains(&(time - self.start)) =>
            {
                *self = Self::default();
                out.push(Effect::Remote(Trackpad::NotificationCenter));
            }
            Lock::Candidate if time - self.start <= 0.35 && !self.starts.is_empty() => {
                let mut tap = self.first;
                tap.time = time;
                let effect = match self.count {
                    1 => Effect::Primary,
                    2 => Effect::Remote(Trackpad::SecondaryClick),
                    3 => match self.options.three_tap {
                        ThreeTap::Keyboard => Effect::Keyboard,
                        ThreeTap::Search => Effect::Remote(Trackpad::WindowsSearch),
                        ThreeTap::Middle => Effect::Remote(Trackpad::MiddleClick),
                    },
                    _ => Effect::Remote(Trackpad::NotificationCenter),
                };
                let remember = self.count == 1 && !self.can_drag;
                *self = Self::default();
                if remember {
                    self.last_tap = Some(tap)
                }
                out.push(effect);
            }
            Lock::Scroll
                if !self.options.reduced_motion
                    && time - self.last.time < 0.065
                    && self.velocity.0.hypot(self.velocity.1) > 120. =>
            {
                self.mode = Lock::Momentum;
                self.inertial_start = time;
                self.last.time = time;
            }
            _ => out.extend(self.finish(Phase::Ended)),
        }
        out
    }
    pub fn frame(&mut self, time: f64) -> Vec<Effect> {
        if !time.is_finite() {
            return self.cancel();
        }
        let mut out = Vec::new();
        if self.mode == Lock::Pinch && !self.options.local_pinch {
            self.pinch(&mut out, self.last, time, false);
            return out;
        }
        if self.mode == Lock::Momentum && time > self.last.time {
            let dt = time - self.last.time;
            if dt > 0.1
                || time - self.inertial_start > 0.85
                || self.velocity.0.hypot(self.velocity.1) < 30.
            {
                return self.finish(Phase::Ended);
            }
            // Integral of exponentially decaying velocity, independent of refresh rate.
            let attenuation = (-6.8 * dt).exp();
            let gain = (1. - attenuation) / 6.8;
            let d = Point::new(self.velocity.0 * gain, self.velocity.1 * gain);
            self.velocity.0 *= attenuation;
            self.velocity.1 *= attenuation;
            self.last.time = time;
            self.scroll(&mut out, d, Phase::Momentum, time);
        }
        if time - self.sent >= 1. / 90. {
            self.flush(&mut out, time)
        }
        out
    }
    fn finish(&mut self, p: Phase) -> Vec<Effect> {
        let mut out = Vec::new();
        if p == Phase::Ended {
            self.flush(&mut out, self.last.time);
        }
        let g = match self.mode {
            Lock::Scroll | Lock::Momentum => Some(Trackpad::TrackpadScroll {
                dx_px: 0,
                dy_px: 0,
                phase: p,
                natural_scroll: self.options.natural,
            }),
            Lock::Pinch if !self.options.local_pinch => Some(Trackpad::TrackpadPinch {
                scale_delta: 0,
                velocity: 0,
                phase: p,
            }),
            Lock::Drag => Some(Trackpad::TapDrag(p)),
            Lock::Switch(dir) => Some(Trackpad::SwitchWindow(dir, p)),
            _ => None,
        };
        *self = Self::default();
        if let Some(g) = g {
            out.push(Effect::Remote(g))
        }
        out
    }
    pub fn cancel(&mut self) -> Vec<Effect> {
        self.finish(Phase::Cancelled)
    }
}
