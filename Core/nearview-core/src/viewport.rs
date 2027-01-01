//! Canonical mobile viewport. Screen coordinates are points (iOS) or dp
//! (Android). Use the same rectangle for composition and inverse projection.
use crate::{Error, Result};

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Point {
    pub x: f64,
    pub y: f64,
}
impl Point {
    pub fn new(x: f64, y: f64) -> Self {
        Self { x, y }
    }
    fn finite(self) -> bool {
        self.x.is_finite() && self.y.is_finite()
    }
}
/// Fit and Readable use a multiple of aspect fit. Actual maps one coded
/// pixel to one physical display pixel, including when fit is upscaling.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Mode {
    Fit,
    Readable,
    Actual,
}

impl Mode {
    /// Logical points/dp, before keyboard insets. A compact split of a
    /// tablet is still a tablet. Folded phones follow their window width.
    pub fn initial(screen: Point, tablet: bool) -> Self {
        if !tablet
            && (1.0..600.0).contains(&screen.x)
            && screen.y.is_finite()
            && screen.y > screen.x
        {
            Self::Readable
        } else {
            Self::Fit
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Viewport {
    screen: Point,
    video: Point,
    pub scale: f64,
    pub pan: Point,
    pub origin: Point,
    pub size: Point,
}
impl Viewport {
    pub fn new(screen: Point, video: Point, scale: f64, pan: Point) -> Result<Self> {
        if !scale.is_finite() {
            return Err(Error::Malformed);
        }
        Self::presented(screen, video, scale.clamp(1., 4.), pan).map(Self::bounded)
    }

    /// Restore the *presented* transform, including an in-flight keyboard
    /// offset. Clipping this to ordinary pan here would misdirect touch input.
    pub fn presented(screen: Point, video: Point, scale: f64, pan: Point) -> Result<Self> {
        if ![screen.x, screen.y, video.x, video.y]
            .into_iter()
            .all(|v| (1.0..=65536.0).contains(&v))
            || !(1. / 524288.0..=131072.0).contains(&scale)
            || !pan.finite()
        {
            return Err(Error::Malformed);
        }
        let fit = (screen.x / video.x).min(screen.y / video.y);
        let size = Point::new(video.x * fit * scale, video.y * fit * scale);
        let origin = Point::new(
            (screen.x - size.x) / 2. + pan.x,
            (screen.y - size.y) / 2. + pan.y,
        );
        Ok(Self {
            screen,
            video,
            scale,
            pan,
            origin,
            size,
        })
    }

    fn shifted(mut self, pan: Point) -> Self {
        self.pan = pan;
        self.origin = Point::new(
            (self.screen.x - self.size.x) / 2. + pan.x,
            (self.screen.y - self.size.y) / 2. + pan.y,
        );
        self
    }

    fn bounded(self) -> Self {
        let axis = |pan: f64, screen: f64, size: f64| {
            let limit = ((size - screen) / 2.).max(0.);
            pan.clamp(-limit, limit)
        };
        self.shifted(Point::new(
            axis(self.pan.x, self.screen.x, self.size.x),
            axis(self.pan.y, self.screen.y, self.size.y),
        ))
    }

    pub fn preset(self, mode: Mode, density: f64) -> Result<Self> {
        if !(0.5..=8.).contains(&density) {
            return Err(Error::Malformed);
        }
        let sx = self.screen.x / self.video.x;
        let sy = self.screen.y / self.video.y;
        let fit = sx.min(sy);
        let scale = match mode {
            Mode::Fit => 1.,
            Mode::Readable if self.screen.x < self.screen.y => 2.,
            Mode::Readable => (sx.max(sy) / fit).min(2.2),
            Mode::Actual => 1. / (density * fit),
        };
        Self::presented(self.screen, self.video, scale, Point::new(0., 0.))
    }

    fn location(self, unit: Point) -> Result<Point> {
        if !(0.0..=1.).contains(&unit.x) || !(0.0..=1.).contains(&unit.y) {
            return Err(Error::Malformed);
        }
        Ok(Point::new(unit.x * self.size.x, unit.y * self.size.y))
    }

    /// Minimum displacement to put the cursor inside the comfortable band.
    /// No movement at rest, even when a video edge prevents further panning.
    pub fn follow(self, unit: Point, edge: f64) -> Result<Self> {
        let cursor = self.location(unit)?;
        if !(0.0..=0.45).contains(&edge) {
            return Err(Error::Malformed);
        }
        if self.scale <= 1. {
            return Ok(self);
        }
        let offset = |local: f64, span: f64| local.clamp(span * edge, span * (1. - edge)) - local;
        Ok(self
            .shifted(Point::new(
                self.pan.x + offset(self.origin.x + cursor.x, self.screen.x),
                self.pan.y + offset(self.origin.y + cursor.y, self.screen.y),
            ))
            .bounded())
    }

    /// The caller retains this unobscured base for the entire IME lifetime.
    /// Inset includes the accessory. Re-evaluate from the base on every frame
    /// change so changing the candidate bar cannot accumulate offset error.
    pub fn keyboard(self, inset_px: f64, density: f64, unit: Point) -> Result<Self> {
        let focus = self.location(unit)?;
        if !(0.5..=8.).contains(&density) || !inset_px.is_finite() || inset_px < 0. {
            return Err(Error::Malformed);
        }
        if inset_px == 0. {
            return Ok(self);
        }
        let available = (self.screen.y - inset_px / density).max(1.);
        let center = |span: f64, size: f64, at: f64| {
            let slack = span - size;
            (span / 2. - at).clamp(slack.min(0.), slack.max(0.))
        };
        Ok(self.shifted(Point::new(
            center(self.screen.x, self.size.x, focus.x) - (self.screen.x - self.size.x) / 2.,
            center(available, self.size.y, focus.y) - (self.screen.y - self.size.y) / 2.,
        )))
    }

    /// Time-based, monotone convergence. Keep full precision until the last
    /// half physical pixel, then snap exactly so the native clock can sleep.
    pub fn step(self, target: Point, ms: f64, density: f64, reduce_motion: bool) -> Result<Self> {
        if !target.finite() || !ms.is_finite() || ms < 0. || !(0.5..=8.).contains(&density) {
            return Err(Error::Malformed);
        }
        let remaining = if reduce_motion { 0. } else { (-ms / 45.).exp() };
        let next = |a: f64, b: f64| {
            let d = (a - b) * remaining;
            if d.abs() * density <= 0.5 {
                b
            } else {
                b + d
            }
        };
        let pan = Point::new(next(self.pan.x, target.x), next(self.pan.y, target.y));
        if !pan.finite() {
            return Err(Error::Malformed);
        }
        Ok(self.shifted(pan))
    }

    /// Focus is the previous centroid, translation is its displacement.
    pub fn adjusted(self, factor: f64, focus: Point, translation: Point) -> Result<Self> {
        if !factor.is_finite() || factor <= 0. || !focus.finite() || !translation.finite() {
            return Err(Error::Malformed);
        }
        let scale = if factor == 1. {
            self.scale
        } else {
            (self.scale * factor).clamp(1., 4.)
        };
        let ratio = scale / self.scale;
        let x = focus.x - self.screen.x / 2.;
        let y = focus.y - self.screen.y / 2.;
        let pan = Point::new(
            x - (x - self.pan.x) * ratio + translation.x,
            y - (y - self.pan.y) * ratio + translation.y,
        );
        Self::presented(self.screen, self.video, scale, pan).map(Self::bounded)
    }
    /// Reject bars, including the letterboxed axis of a partially zoomed view.
    pub fn project(self, p: Point) -> Option<Point> {
        if !(0.0..=self.screen.x).contains(&p.x) || !(0.0..=self.screen.y).contains(&p.y) {
            return None;
        }
        let unit = Point::new(
            (p.x - self.origin.x) / self.size.x,
            (p.y - self.origin.y) / self.size.y,
        );
        ((0.0..=1.).contains(&unit.x) && (0.0..=1.).contains(&unit.y)).then_some(unit)
    }
    /// Return logical Mac point deltas. Acceleration depends on speed, not
    /// display refresh rate. Zooming in gives proportionately finer control.
    pub fn trackpad(
        self,
        delta: Point,
        elapsed_ms: f64,
        sensitivity: f64,
        logical_width: f64,
    ) -> Result<Point> {
        if !delta.finite()
            || !elapsed_ms.is_finite()
            || elapsed_ms <= 0.
            || !(0.1..=5.).contains(&sensitivity)
            || !(1.0..=16384.).contains(&logical_width)
        {
            return Err(Error::Malformed);
        }
        let speed = delta.x.hypot(delta.y) / elapsed_ms.max(1.);
        let gain = (1. + 0.35 * speed.min(2.)) * sensitivity * logical_width / self.size.x;
        let result = Point::new(delta.x * gain, delta.y * gain);
        if !result.finite() || result.x.abs() > 16384. || result.y.abs() > 16384. {
            return Err(Error::Malformed);
        }
        Ok(result)
    }
}
