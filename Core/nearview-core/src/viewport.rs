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
        if ![screen.x, screen.y, video.x, video.y]
            .into_iter()
            .all(|v| (1.0..=65536.0).contains(&v))
            || !scale.is_finite()
            || !pan.finite()
        {
            return Err(Error::Malformed);
        }
        let scale = scale.clamp(1., 4.);
        let fit = (screen.x / video.x).min(screen.y / video.y);
        let size = Point::new(video.x * fit * scale, video.y * fit * scale);
        let margin = Point::new((screen.x - size.x) / 2., (screen.y - size.y) / 2.);
        let clamp = |p: f64, m: f64| p.clamp(m.min(0.), (-m).max(0.));
        let pan = Point::new(clamp(pan.x, margin.x), clamp(pan.y, margin.y));
        let origin = Point::new(margin.x + pan.x, margin.y + pan.y);
        Ok(Self {
            screen,
            video,
            scale,
            pan,
            origin,
            size,
        })
    }
    /// Focus is the previous centroid, translation is its displacement.
    pub fn adjusted(self, factor: f64, focus: Point, translation: Point) -> Result<Self> {
        if !factor.is_finite() || factor <= 0. || !focus.finite() || !translation.finite() {
            return Err(Error::Malformed);
        }
        let scale = (self.scale * factor).clamp(1., 4.);
        let ratio = scale / self.scale;
        let x = focus.x - self.screen.x / 2.;
        let y = focus.y - self.screen.y / 2.;
        let pan = Point::new(
            x - (x - self.pan.x) * ratio + translation.x,
            y - (y - self.pan.y) * ratio + translation.y,
        );
        Self::new(self.screen, self.video, scale, pan)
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
