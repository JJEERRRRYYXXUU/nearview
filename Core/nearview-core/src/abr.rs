//! Delay controller shared with PathController.swift and VideoBudget.swift.
//! RTT, loss and thermal samples come from a single local clock. All times passed
//! to the controller and pacer are monotonic nanoseconds, all rates decimal kb/s.

use std::collections::VecDeque;

pub const PAYLOAD: u32 = 1200;
pub const FLOOR: u32 = 1200;
pub const INITIAL: u32 = 7000;
pub const CEILING: u32 = 20_000;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Link {
    Lan,
    Wan,
}

#[derive(Clone, Debug)]
pub struct PathEstimator {
    bins: VecDeque<(u64, f64)>,
    last: Option<u64>,
    high: Option<u64>,
    clear: Option<u64>,
    overlay: bool,
    loopback: bool,
    pub link: Link,
    pub minimum: f64,
    pub smoothed: f64,
    pub latest: f64,
    pub jitter: f64,
}

impl PathEstimator {
    pub fn new(overlay: bool, loopback: bool) -> Self {
        Self {
            bins: VecDeque::new(),
            last: None,
            high: None,
            clear: None,
            overlay,
            loopback,
            link: if overlay { Link::Wan } else { Link::Lan },
            minimum: 0.,
            smoothed: 0.,
            latest: 0.,
            jitter: 0.,
        }
    }

    pub fn queue_delay(&self) -> f64 {
        (self.smoothed - self.minimum).max(0.)
    }

    pub fn record(&mut self, ms: f64, now: u64) -> bool {
        if !ms.is_finite() || ms <= 0. || ms > 30_000. || self.last.is_some_and(|t| now < t) {
            return false;
        }
        let second = now / 1_000_000_000;
        while self.bins.front().is_some_and(|(t, _)| second - t >= 20) {
            self.bins.pop_front();
        }
        if self.bins.is_empty() {
            self.latest = 0.;
            self.jitter = 0.;
            self.high = None;
            self.clear = None;
        }
        match self.bins.back_mut() {
            Some((bin, value)) if *bin == second => *value = value.min(ms),
            _ => self.bins.push_back((second, ms)),
        }
        self.minimum = self.bins.iter().fold(ms, |a, b| a.min(b.1));
        if self.latest > 0. {
            self.jitter += ((ms - self.latest).abs().min(100.) - self.jitter) / 8.;
            self.smoothed = self.minimum.max(self.smoothed + (ms - self.smoothed) / 5.);
        } else {
            self.smoothed = ms;
        }
        self.latest = ms;
        self.last = Some(now);
        if self.overlay || self.loopback {
            return true;
        }
        if ms >= 18. && (self.smoothed >= 18. || self.jitter > 9.) {
            let start = *self.high.get_or_insert(now);
            if self.minimum >= 28. || now - start >= 120_000_000 {
                self.link = Link::Wan;
            }
        } else {
            self.high = None;
        }
        if self.minimum < 10. && self.smoothed < 12. && self.jitter < 5. {
            if now - *self.clear.get_or_insert(now) >= 2_000_000_000 {
                self.link = Link::Lan;
            }
        } else {
            self.clear = None;
        }
        true
    }
}

#[derive(Clone, Copy, Debug, Default)]
pub struct Feedback {
    pub rtt_ms: f64,
    pub age_ms: f64,
    pub loss: f64,
    pub thermal: u8,
}

#[derive(Clone, Debug)]
struct Ladder {
    ceiling: u32,
    rate: u32,
    loss: f64,
    minimum: f64,
    last: Option<u64>,
    steady: Option<u64>,
}
impl Ladder {
    fn new(mbps: u32) -> Self {
        let ceiling = mbps.clamp(2, 30);
        Self {
            ceiling,
            rate: ceiling,
            loss: 0.,
            minimum: f64::INFINITY,
            last: None,
            steady: None,
        }
    }
    fn observe(&mut self, s: Feedback, now: u64) -> u32 {
        if self
            .last
            .is_some_and(|t| now.saturating_sub(t) < 250_000_000)
        {
            return self.rate;
        }
        self.last = Some(now);
        let valid = s.rtt_ms.is_finite()
            && s.rtt_ms >= 0.
            && s.age_ms.is_finite()
            && s.age_ms >= 0.
            && (0.0..=1.).contains(&s.loss)
            && s.thermal <= 3;
        if valid && s.rtt_ms > 0. {
            self.minimum = self.minimum.min(s.rtt_ms);
        }
        let growth = (s.rtt_ms - self.minimum).max(0.);
        self.loss = if valid {
            0.8 * self.loss + 0.2 * s.loss
        } else {
            1.
        };
        let mut steps = [2, 4, 6, 10, 15, 20, 30]
            .into_iter()
            .filter(|x| *x <= self.ceiling);
        let severe = !valid
            || s.thermal >= 3
            || s.age_ms >= 80.
            || self.loss >= 0.025
            || s.loss >= 0.08
            || growth >= 40.;
        if severe || s.thermal >= 2 || self.loss >= 0.008 || growth >= 15. || s.age_ms >= 35. {
            let target = self.rate as f64 * if severe { 0.55 } else { 0.83 };
            self.rate = steps.rfind(|v| (*v as f64) <= target).unwrap_or(2);
            self.steady = None;
        } else if growth < 6. && s.age_ms < 14. && self.loss < 0.004 && s.thermal < 2 {
            if now - *self.steady.get_or_insert(now) >= 5_000_000_000 {
                self.rate = steps.find(|v| *v > self.rate).unwrap_or(self.ceiling);
                self.steady = Some(now);
            }
        } else {
            self.steady = None;
        }
        self.rate
    }
}

#[derive(Clone, Debug)]
pub struct PathController {
    pub rtt: PathEstimator,
    lan: Ladder,
    ceiling: u32,
    fps: u32,
    target: u32,
    backoff: Option<u64>,
    clear: Option<u64>,
    last_signal: Option<u64>,
    last_queue: f64,
    gradient: f64,
    noise: f64,
    elevated_since: Option<u64>,
    congested: bool,
}
impl PathController {
    pub fn new(mbps: u32, overlay: bool, fps: u32, loopback: bool) -> Self {
        let lan = Ladder::new(mbps);
        let ceiling = CEILING.min(lan.ceiling * 1000);
        let target = if overlay {
            ceiling.min(INITIAL)
        } else {
            lan.ceiling * 1000
        };
        Self {
            rtt: PathEstimator::new(overlay, loopback),
            lan,
            ceiling,
            fps: if fps == 30 { 30 } else { 60 },
            target,
            backoff: None,
            clear: None,
            last_signal: None,
            last_queue: 0.,
            gradient: 0.,
            noise: 0.,
            elevated_since: None,
            congested: false,
        }
    }
    pub fn kbps(&self) -> u32 {
        self.target
    }
    pub fn budget(&self) -> Option<Budget> {
        (self.rtt.link == Link::Wan).then(|| Budget::new(self.target))
    }
    pub fn require_overlay(&mut self) {
        if self.rtt.link != Link::Wan {
            self.target = self.ceiling.min(INITIAL);
        }
        self.rtt.overlay = true;
        self.rtt.link = Link::Wan;
    }
    pub fn sample(&mut self, ms: f64, now: u64, active: bool) -> bool {
        let previous = self.rtt.link;
        if !self.rtt.record(ms, now) {
            return false;
        }
        if previous != self.rtt.link {
            self.clear = None;
            self.backoff = None;
            self.elevated_since = None;
            self.congested = false;
            self.last_queue = 0.;
            self.gradient = 0.;
            self.lan = Ladder::new(self.lan.ceiling);
            self.target = if self.rtt.link == Link::Wan {
                INITIAL.min(self.ceiling)
            } else {
                self.lan.ceiling * 1000
            };
            self.noise = 0.;
        } else {
            self.noise = (self.noise * 0.965).max((self.rtt.jitter * 2.25).min(36.));
        }
        let delay = self.rtt.queue_delay();
        self.gradient = 0.65 * self.gradient + 0.35 * (delay - self.last_queue);
        self.last_queue = delay;
        if self.rtt.link == Link::Wan {
            // Only fresh RTT samples can establish a sustained queue.
            // Feedback for subsequent capture jobs must not count it twice.
            let raw = self.rtt.latest - self.rtt.minimum;
            let excess = self.inflation();
            let elevated = raw > (self.noise + 16.).max(self.noise * 1.7)
                && (excess >= 16. || (self.gradient > 2.5 && excess >= 10.));
            if elevated {
                let start = *self.elevated_since.get_or_insert(now);
                self.congested = now.saturating_sub(start) >= 35_000_000;
            } else {
                self.elevated_since = None;
                self.congested = false;
            }
            self.update(now, active, true, Feedback::default());
        }
        true
    }
    pub fn backlog(&self, waiting_ms: f64, overdue_ms: f64, fallback_rtt: f64) -> f64 {
        let baseline = if self.rtt.minimum > 0. {
            self.rtt.minimum + (self.noise * 1.75).min(50.)
        } else {
            100.
        };
        overdue_ms.max(0.).max(
            waiting_ms
                - if self.rtt.link == Link::Lan {
                    fallback_rtt
                } else {
                    baseline
                },
        )
    }
    pub fn pressure(&mut self, feedback: Feedback, now: u64) {
        if self.rtt.link == Link::Lan {
            self.target = 1000 * self.lan.observe(feedback, now);
        } else {
            self.update(now, true, false, feedback);
        }
    }
    fn inflation(&self) -> f64 {
        (self.rtt.queue_delay() - self.noise).max(0.)
    }
    fn update(&mut self, now: u64, active: bool, probe: bool, s: Feedback) {
        if self.last_signal.is_some_and(|t| now < t) {
            return;
        }
        self.last_signal = Some(now);
        if !active {
            self.clear = None;
            return;
        }
        let queue = probe && self.congested;
        let severe = s.age_ms >= 35.
            || (queue && self.inflation() >= 36.)
            || s.thermal >= 3
            || s.loss >= 0.06;
        if severe || queue || s.age_ms >= 16. || s.thermal >= 2 || s.loss >= 0.018 {
            self.clear = None;
            let hold = ((self.rtt.smoothed + 15.).clamp(75., 240.) * 1e6) as u64;
            if self.backoff.is_some_and(|t| now - t < hold) {
                return;
            }
            self.target = FLOOR.max(self.target * (if severe { 50 } else { 64 }) / 100 / 25 * 25);
            self.backoff = Some(now);
        } else if self.elevated_since.is_some() || s.age_ms >= 10. || s.loss >= 0.005 {
            self.clear = None;
        } else if probe
            && self.backoff.is_none_or(|t| now - t >= 600_000_000)
            && now - *self.clear.get_or_insert(now) >= 400_000_000
        {
            self.target = self
                .ceiling
                .min(self.target + 250.max(self.target / 300 * 25));
            self.clear = Some(now);
        }
    }
    pub fn allows_refinement(&self) -> bool {
        self.rtt.link == Link::Lan || !self.congested
    }
    pub fn can_send(&mut self, in_flight_bytes: u32) -> bool {
        // Only excess delay vetoes probes in a broad jitter envelope.
        // Keep the hard flight limit even when jitter explains the delay.
        let probe_delay = if self.noise >= 24. {
            self.inflation()
        } else {
            self.rtt.queue_delay()
        };
        if in_flight_bytes > 0
            && probe_delay > 4.
            && in_flight_bytes.saturating_add(self.target * 1500 / (8 * self.fps)) > 40 * PAYLOAD
        {
            self.clear = None;
        }
        if in_flight_bytes == 0
            || in_flight_bytes.saturating_add(self.target * 1000 / (8 * self.fps))
                <= Budget::new(self.target).flight_bytes()
        {
            return true;
        }
        if probe_delay > 3. {
            self.clear = None;
        }
        false
    }
    pub fn flight_limit(&self) -> u32 {
        if self.rtt.link == Link::Lan {
            return 3;
        }
        if self.inflation() >= 35. {
            return 1;
        }
        if self.inflation() >= 16. {
            return 2;
        }
        let cap = if self.rtt.minimum < 40. { 3 } else { 5 };
        (((self.rtt.minimum + self.noise + 6.) * self.fps as f64 / 1000.).ceil() as u32)
            .clamp(2, cap)
    }

    /// Additionally cap live traffic, including writes accepted by QUIC
    /// that have not yet reached the far end of a constrained path.
    pub fn send_limit(&self) -> u32 {
        self.flight_limit().min(2)
    }
    /// Only an unencoded capture can be replaced. A failed coded reference
    /// needs a refresh and is never silently skipped on the decode path.
    pub fn permits(&mut self, job: Capture, pacer: &mut Pacer, now: u64) -> bool {
        if job.frame == 0 || job.newest == 0 || job.writing || job.newest != job.frame {
            return false;
        }
        if let Some(budget) = self.budget() {
            if job.pending >= self.send_limit()
                || job.queue_ms >= 35.
                || !self.can_send(job.in_flight)
                || !pacer.available(budget, now, job.needs_sync)
                || (job.needs_sync && job.pending > 0)
            {
                return false;
            }
        } else if job.pending >= self.send_limit() {
            return false;
        }
        job.reason != Reason::Refine
            || (self.allows_refinement() && (self.budget().is_some() == job.applied_wan))
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Reason {
    #[default]
    Capture,
    Refine,
    Recovery,
}
#[derive(Clone, Copy, Debug, Default)]
pub struct Capture {
    pub frame: u64,
    pub newest: u64,
    pub reason: Reason,
    pub writing: bool,
    pub pending: u32,
    pub queue_ms: f64,
    pub in_flight: u32,
    pub needs_sync: bool,
    pub applied_wan: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Budget(u32);
impl Budget {
    pub fn new(kbps: u32) -> Self {
        Self(kbps.clamp(FLOOR, CEILING))
    }
    pub fn kbps(self) -> u32 {
        self.0
    }
    pub fn window_bytes(self) -> u32 {
        self.0 * 15 / PAYLOAD * PAYLOAD
    }
    pub fn picture_bytes(self) -> u32 {
        self.window_bytes().clamp(40 * PAYLOAD, 160 * PAYLOAD)
    }
    pub fn flight_bytes(self) -> u32 {
        (40 * PAYLOAD).max(self.0 * 8)
    }
    pub fn admits(self, bytes: u32, outstanding: u32) -> bool {
        bytes > 0
            && bytes <= self.picture_bytes()
            && (outstanding == 0
                || outstanding.saturating_add(bytes) <= self.flight_bytes() + 5 * PAYLOAD)
    }
    pub fn refinement_bytes(self) -> u32 {
        (self.0 * 60 / (8 * PAYLOAD)).clamp(15, 80) * PAYLOAD
    }
    pub fn quantum(self) -> u32 {
        (self.0 * 6 / (8 * PAYLOAD)).clamp(1, 7) * PAYLOAD
    }
    pub fn duration_ns(self, bytes: u32) -> u64 {
        u64::from(bytes.min(8 * 1024 * 1024)) * 8_000_000 / u64::from(self.0)
    }
}

#[derive(Default, Debug)]
pub struct Pacer {
    next: u64,
    drain_until: u64,
    history: VecDeque<(u64, u32)>,
}
impl Pacer {
    pub fn remaining(&mut self, budget: Budget, now: u64) -> u32 {
        self.history
            .retain(|(t, _)| now.saturating_sub(*t) < 100_000_000);
        budget
            .window_bytes()
            .saturating_sub(self.history.iter().map(|x| x.1).sum())
    }
    pub fn available(&mut self, budget: Budget, now: u64, recovery: bool) -> bool {
        if now < self.drain_until || now.saturating_add(budget.duration_ns(PAYLOAD)) < self.next {
            return false;
        }
        let free = self.remaining(budget, now);
        if recovery {
            free == budget.window_bytes()
        } else {
            free >= PAYLOAD.max(budget.0 * 2)
        }
    }
    pub fn charge(&mut self, bytes: u32, budget: Budget, now: u64, sync: bool) -> bool {
        let free = self.remaining(budget, now);
        if bytes == 0
            || bytes > budget.picture_bytes()
            || (bytes > free && !(sync && now >= self.next && free == budget.window_bytes()))
        {
            return false;
        }
        self.next = self.next.max(now).saturating_add(budget.duration_ns(bytes));
        if sync && bytes > budget.window_bytes() / 4 {
            self.drain_until = now.saturating_add(100_000_000);
        }
        self.history.push_back((now, bytes));
        true
    }
}

/// Only one smaller aspect-fit rung is legal. Motion never changes the
/// authorized display mapping or raises the negotiated bandwidth ceiling.
pub fn motion_size(
    preset: crate::quality::Preset,
    view: crate::wire::Geometry,
) -> Option<crate::wire::Geometry> {
    use crate::quality::Preset;
    let limit = match preset {
        Preset::SharpText => Preset::Balanced,
        Preset::Balanced => Preset::DataSaver,
        Preset::DataSaver => return None,
    };
    let (width, height) = limit.fitted(view.width, view.height).ok()?;
    let scaled = crate::wire::Geometry::new(view.generation, width, height).ok()?;
    (scaled != view).then_some(scaled)
}

impl Budget {
    pub fn motion(self, preset: crate::quality::Preset, constrained: bool) -> Self {
        if !constrained {
            return self;
        }
        use crate::quality::Preset;
        let percent = match preset {
            Preset::SharpText => 85,
            Preset::Balanced => 75,
            Preset::DataSaver => 65,
        };
        Self::new(self.kbps() * percent / 100)
    }
}

#[test]
fn motion_budget_restores_full_still_ceiling_and_mapping() {
    use crate::{quality::Preset, wire::Geometry};
    let g = Geometry::new(31, 2476, 1600).unwrap();
    let scaled = motion_size(Preset::SharpText, g).unwrap();
    assert_eq!(
        (scaled.generation, scaled.width, scaled.height),
        (31, 1672, 1080)
    );
    assert!(motion_size(Preset::DataSaver, g).is_none());
    let b = Budget::new(7000);
    for (preset, rate) in [
        (Preset::SharpText, 5950),
        (Preset::Balanced, 5250),
        (Preset::DataSaver, 4550),
    ] {
        assert_eq!(b.motion(preset, true).kbps(), rate);
        assert!(b.motion(preset, true).picture_bytes() < b.picture_bytes());
        assert_eq!(b.motion(preset, false).kbps(), 7000);
    }
}
