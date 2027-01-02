//! One authenticated viewer. All packet reads own their stream until close.
//! Bounded writers keep a blocked video stream off the control and audio paths.
use crate::{
    audio::Audio,
    control::{Authority, Scope},
    nonce,
    packets::{Format, Frame},
    screen::{inventory, Monitor},
};
use nearview_core::{
    abr::{Feedback, PathController},
    display::{DisplaySwitched, SelectDisplay},
    input::Cutoff,
    p2p::{Destination, Lane, PathKind, Pipes},
    pipeline::{self, Movement, Sample},
    quality::Preset,
    trackpad,
    wire::{capability as cap, Kind, Packet, Revision},
    Error, Result,
};
use std::{
    collections::VecDeque,
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc, Mutex,
    },
    time::{Duration, Instant},
};
use tokio::{
    sync::{mpsc, watch},
    task::JoinSet,
    time::{interval, timeout, MissedTickBehavior},
};

pub type Preview = (usize, usize, Vec<u8>);
pub trait Platform: Send + Sync {
    fn available(&self) -> bool;
    fn monitors(&self) -> Result<Vec<Monitor>>;
    fn preview(&self, m: &Monitor) -> Result<Preview>;
    fn video(&self, m: &Monitor, f: Format) -> Result<Box<dyn Video>>;
    fn audio(&self) -> Result<Box<dyn Listen>>;
}
pub trait Video {
    fn next(&mut self, refresh: bool, kbps: u32) -> Result<Option<Frame>>;
}
pub trait Listen {
    fn read(&mut self, pcm: &mut Vec<i16>) -> Result<bool>;
}
#[derive(Clone)]
pub struct Source {
    pub platform: Arc<dyn Platform>,
    pub monitors: Vec<Monitor>,
    pub selected: u32,
    pub switch: bool,
    pub audio: bool,
}
#[derive(Clone, Default)]
pub struct Progress {
    pub viewer: Option<Destination>,
    pub ready: Option<Scope>,
    pub display: Option<u32>,
    pub encoder: Option<(bool, bool)>,
    pub route: Option<PathKind>,
    pub kbps: u32,
    pub audio: bool,
    pub audio_failed: bool,
    muted: Arc<AtomicBool>,
}
impl Progress {
    // A one-way switch for this connection. The next connection has its
    // own switch and negotiates from the host's current audio setting.
    pub(crate) fn mute(&mut self) {
        self.muted.store(true, Ordering::Release);
        self.audio = false;
    }
}
pub type Access = Arc<Mutex<Authority>>;
pub struct Link {
    pub generation: u64,
    pub io: Arc<Pipes>,
    pub input: Access,
    pub source: Source,
    pub progress: watch::Sender<Progress>,
    pub select: watch::Receiver<u32>,
}
struct Cut {
    connection: u64,
    input: Access,
    io: Arc<Pipes>,
    done: Arc<AtomicBool>,
}
impl Drop for Cut {
    fn drop(&mut self) {
        self.done.store(true, Ordering::Release);
        self.io.close();
        if let Ok(mut a) = self.input.lock() {
            if a.scope().is_some_and(|s| s.connection == self.connection) {
                a.detach(Cutoff::Disconnect);
            }
        }
    }
}

struct Demand {
    monitor: Monitor,
    format: Format,
    key: bool,
    kbps: u32,
}
enum Inbound {
    Wire(Packet),
    Pointer(Movement),
    Captured(u64, Result<Option<Frame>>),
    AudioFailed,
}
type Tasks = JoinSet<Result<()>>;
fn reader(tasks: &mut Tasks, io: Arc<Pipes>, lane: Lane, session: u64, tx: mpsc::Sender<Inbound>) {
    tasks.spawn(async move {
        loop {
            let p = io.receive(lane).await?;
            if p.session != session {
                return Err(Error::Trust);
            }
            tx.send(Inbound::Wire(p))
                .await
                .map_err(|_| Error::Stopped)?;
        }
    });
}
type Batch = (Vec<Packet>, u32);
fn writer(tasks: &mut Tasks, io: Arc<Pipes>, lane: Lane, capacity: usize) -> mpsc::Sender<Batch> {
    let (tx, mut rx) = mpsc::channel::<Batch>(capacity);
    tasks.spawn(async move {
        while let Some((packets, rate)) = rx.recv().await {
            for p in packets {
                timeout(Duration::from_secs(5), io.write(lane, &p.encode()?, rate))
                    .await
                    .map_err(|_| Error::Timeout)??;
            }
        }
        Ok(())
    });
    tx
}

fn capture(
    platform: Arc<dyn Platform>,
    bus: mpsc::Sender<Inbound>,
    done: Arc<AtomicBool>,
) -> Result<std::sync::mpsc::SyncSender<Demand>> {
    let (tx, rx) = std::sync::mpsc::sync_channel::<Demand>(1);
    std::thread::Builder::new()
        .name("Desktop video".into())
        .spawn(move || {
            let mut current = None;
            let mut worker: Option<Box<dyn Video>> = None;
            while let Ok(request) = rx.recv() {
                if done.load(Ordering::Acquire) {
                    break;
                }
                let epoch = request.format.view.generation;
                let answer = (|| {
                    if !platform.available() {
                        return Err(Error::ViewOnly);
                    }
                    if current != Some(epoch) {
                        drop(worker.take());
                        current = None;
                        // Re-enumerate after access loss. Never fall through to a
                        // different output if indexes moved while DXGI was down.
                        if !platform.monitors()?.contains(&request.monitor) {
                            return Err(Error::ViewOnly);
                        }
                        worker = Some(platform.video(&request.monitor, request.format)?);
                        current = Some(epoch);
                    }
                    worker
                        .as_mut()
                        .ok_or(Error::State)?
                        .next(request.key, request.kbps)
                })();
                if done.load(Ordering::Acquire)
                    || bus.blocking_send(Inbound::Captured(epoch, answer)).is_err()
                {
                    break;
                }
            }
        })
        .map_err(|_| Error::Media)?;
    Ok(tx)
}
fn start_audio(
    tasks: &mut Tasks,
    link: &Link,
    session: u64,
    tx: mpsc::Sender<Inbound>,
    done: Arc<AtomicBool>,
    start: Instant,
) -> Result<()> {
    let (audio, mut rx) = mpsc::channel::<Packet>(2);
    let platform = link.source.platform.clone();
    let io = link.io.clone();
    let muted = link.progress.borrow().muted.clone();
    let stop = muted.clone();
    let failed = tx.clone();
    std::thread::Builder::new()
        .name("Loopback Opus".into())
        .stack_size(12 << 20)
        .spawn(move || {
            let result = (|| {
                if done.load(Ordering::Acquire) || muted.load(Ordering::Acquire) {
                    return Ok(());
                }
                let mut tap = platform.audio()?;
                let mut buffer = Vec::new();
                let mut opus = Audio::new()?;
                while !done.load(Ordering::Acquire)
                    && !muted.load(Ordering::Acquire)
                    && !audio.is_closed()
                {
                    if !tap.read(&mut buffer)? {
                        std::thread::sleep(Duration::from_millis(2));
                        continue;
                    }
                    opus.push(
                        session,
                        &buffer,
                        start.elapsed().as_nanos() as u64,
                        |packet| {
                            // Drop on a slow path. Never build an unbounded reliable audio tail.
                            if !done.load(Ordering::Acquire) && !muted.load(Ordering::Acquire) {
                                let _ = audio.try_send(packet);
                            }
                        },
                    )?;
                }
                Ok::<_, Error>(())
            })();
            if result.is_err() {
                let _ = tx.blocking_send(Inbound::AudioFailed);
            }
        })
        .map_err(|_| Error::Media)?;
    tasks.spawn(async move {
        while let Some(packet) = rx.recv().await {
            if stop.load(Ordering::Acquire) {
                break;
            }
            match timeout(Duration::from_millis(250), io.send(&packet)).await {
                Ok(Ok(())) => {}
                _ => {
                    rx.close();
                    let _ = failed.send(Inbound::AudioFailed).await;
                    break;
                }
            }
        }
        drop(rx);
        let _ = timeout(Duration::from_millis(250), io.finish(Lane::Audio)).await;
        // Audio stopping must not end a video or input session.
        std::future::pending::<Result<()>>().await
    });
    Ok(())
}

struct Joined {
    session: u64,
    flags: u16,
    format: Format,
}
async fn handshake(link: &Link, m: &Monitor) -> Result<Joined> {
    let io = &link.io;
    let first = io.receive(Lane::Primary).await?;
    if first.kind != Kind::Hello {
        return Err(Error::Malformed);
    }
    let session = first.session;
    let rev = Revision::V3;
    let offered = rev.capabilities(&first.body)?;
    let mut supported = cap::REQUIRED
        | cap::HEVC
        | cap::INPUT
        | cap::FEEDBACK
        | cap::SESSION
        | cap::REFINE
        | cap::IDLE;
    if link.source.audio {
        supported |= cap::AUDIO;
    }
    if link.source.switch && link.source.monitors.len() > 1 {
        supported |= cap::MULTI_DISPLAY_V1;
    }
    let flags = rev.negotiate(offered, supported, false, false)?;
    if flags & (cap::SESSION | cap::FEEDBACK) != cap::SESSION | cap::FEEDBACK {
        return Err(Error::Unsupported);
    }
    let share = Packet::new(Kind::Sharing, session, 1, link.generation.to_be_bytes())?;
    io.send(&share).await?;
    if io.receive(Lane::Primary).await? != share {
        return Err(Error::Trust);
    }
    let format = Format::fit(m, nonce()?, None, flags & cap::HEVC != 0)?;
    io.send(&rev.reply(session, format.view, flags)?).await?;
    let join = Packet::new(Kind::FeedbackJoin, session, 1, [])?;
    if io.receive(Lane::Control).await? != join {
        return Err(Error::Trust);
    }
    io.send(&join).await?;
    Ok(Joined {
        session,
        flags,
        format,
    })
}

/// Includes the current encode reservation, queued writes and sent pictures
/// waiting for a decoder ACK. Never give a third frame to capture.
#[derive(Default)]
struct Flight {
    busy: bool,
    pending: Vec<(u64, u64, usize, Instant)>,
}
impl Flight {
    fn depth(&self) -> usize {
        self.pending.len() + usize::from(self.busy)
    }
    fn take(&mut self, policy: &mut PathController) -> bool {
        let size = self.pending.iter().map(|x| x.2 as u32).sum();
        if self.busy
            || self.depth() >= policy.send_limit().min(2) as usize
            || !policy.can_send(size)
        {
            return false;
        }
        self.busy = true;
        true
    }
    fn ack(&mut self, id: u64) -> Result<u64> {
        let n = self
            .pending
            .iter()
            .position(|item| item.0 == id)
            .ok_or(Error::State)?;
        Ok(self.pending.remove(n).1)
    }
}

struct Session {
    link: Link,
    session: u64,
    connection: u64,
    flags: u16,
    monitor: Monitor,
    format: Format,
    primary: mpsc::Sender<Batch>,
    control: mpsc::Sender<Batch>,
    video: std::sync::mpsc::SyncSender<Demand>,
    flight: Flight,
    policy: PathController,
    next: u64,
    need_idr: bool,
    inventory_id: u64,
    active: bool,
    pipeline: bool,
    gestures: bool,
    datagrams: bool,
    audio: bool,
    audio_failed: bool,
    muted: Arc<AtomicBool>,
    start: Instant,
    last_probe: Instant,
    last_sample: Instant,
    next_capture: Instant,
    last_frame: Instant,
    last_change: Option<Instant>,
    refined: bool,
    last_loss: Option<Instant>,
    pointer_marks: VecDeque<Instant>,
    frame_marks: VecDeque<Instant>,
    thermal: u8,
}
impl Session {
    fn flag(&self, mask: u16) -> bool {
        self.flags & mask == mask
    }
    fn scope(&self) -> Scope {
        Scope {
            generation: self.link.generation,
            connection: self.connection,
            peer: self.link.io.authenticated_peer().fingerprint(),
            session: self.session,
            geometry: self.format.view.generation,
            bounds: self.monitor.bounds,
            dpi: self.monitor.dpi,
        }
    }
    fn output(&self, p: Packet) -> Result<()> {
        let queue = if Lane::for_kind(p.kind) == Lane::Control {
            &self.control
        } else {
            &self.primary
        };
        queue.try_send((vec![p], 0)).map_err(|_| Error::Transport)
    }
    fn send(&self, kind: Kind, id: u64, body: impl Into<Vec<u8>>) -> Result<()> {
        self.output(Packet::new(kind, self.session, id, body)?)
    }
    fn displays(&self) -> Result<()> {
        if self.flag(cap::MULTI_DISPLAY_V1) {
            let list = inventory(&self.link.source.monitors, self.monitor.id)?;
            self.send(Kind::DisplayInventory, self.inventory_id, list.encode()?)?;
        }
        Ok(())
    }
    fn mark(window: &mut VecDeque<Instant>, now: Instant, limit: usize) {
        if window.len() >= limit {
            window.pop_front();
        }
        window.push_back(now);
    }
    fn pipeline(&mut self, id: u64) -> Result<()> {
        let now = Instant::now();
        for times in [&mut self.frame_marks, &mut self.pointer_marks] {
            while times
                .front()
                .is_some_and(|t| now.duration_since(*t) >= Duration::from_secs(1))
            {
                times.pop_front();
            }
        }
        let s = Sample {
            datagram: self.datagrams,
            queue: self.flight.depth() as u8,
            kbps: self.policy.kbps(),
            fps: self.frame_marks.len().min(240) as u16,
            pointer_hz: self.pointer_marks.len().min(1000) as u16,
            ..Default::default()
        };
        self.send(Kind::Pipeline, id, s.wire())
    }
    fn ready(&mut self) -> Result<()> {
        if !self.active {
            let scope = self.scope();
            if self.flag(cap::INPUT) {
                self.link
                    .input
                    .lock()
                    .map_err(|_| Error::State)?
                    .bind(scope);
            }
            self.active = true;
            let input = self.flag(cap::INPUT);
            self.link
                .progress
                .send_modify(|p| p.ready = input.then_some(scope));
        }
        Ok(())
    }

    fn change(&mut self, target: u32, preset: Option<Preset>) -> Result<()> {
        let monitor = self
            .link
            .source
            .monitors
            .iter()
            .find(|m| m.id == target)
            .ok_or(Error::State)?
            .clone();
        let switched = target != self.monitor.id;
        if !switched && preset == self.format.preset {
            return Ok(());
        }
        self.reset_output(monitor, preset, switched)
    }
    fn reset_output(
        &mut self,
        monitor: Monitor,
        preset: Option<Preset>,
        switched: bool,
    ) -> Result<()> {
        let target = monitor.id;
        {
            let mut auth = self.link.input.lock().map_err(|_| Error::State)?;
            auth.revoke(Cutoff::Geometry);
            for revoke in auth.tick(Instant::now())? {
                self.output(revoke)?;
            }
            auth.detach(Cutoff::Geometry);
        }
        self.active = false;
        self.monitor = monitor;
        self.format = Format::fit(&self.monitor, nonce()?, preset, self.flag(cap::HEVC))?;
        self.policy = path(&self.link.io, self.format.mbps);
        let g = self.format.view;
        self.link.progress.send_modify(|p| {
            p.ready = None;
            p.display = Some(target);
            p.encoder = None;
        });
        if preset.is_some() {
            self.output(self.format.report(&self.monitor, self.session)?)?;
        }
        self.send(Kind::Geometry, g.generation, g.encode()?)?;
        if switched && self.flag(cap::MULTI_DISPLAY_V1) {
            self.inventory_id = nonce()?;
            let inventory = inventory(&self.link.source.monitors, target)?;
            let d = inventory.0.iter().find(|d| d.active).ok_or(Error::State)?;
            let report = DisplaySwitched {
                id: target,
                width: g.width,
                height: g.height,
                scale_milli: d.scale_milli,
            };
            self.send(Kind::DisplaySwitched, g.generation, report.encode()?)?;
            self.displays()?;
        }
        self.need_idr = true;
        self.refined = false;
        self.last_change = None;
        self.next_capture = Instant::now();
        Ok(())
    }
    fn elapsed(&self) -> u64 {
        (self.start.elapsed().as_nanos() as u64).max(1)
    }
    fn receive(&mut self, p: Packet) -> Result<()> {
        let now = Instant::now();
        match p.kind {
            Kind::Close => return Err(Error::Stopped),
            Kind::Probe => {
                self.last_probe = now;
                let mut body = p.body;
                let t = self.elapsed();
                body.extend(t.to_be_bytes());
                body.extend(t.to_be_bytes());
                self.send(Kind::Echo, p.id, body)?;
                if self.flag(cap::REFINE) || self.flag(cap::AUDIO) || self.flag(cap::IDLE) {
                    let mut stats = vec![0; 36];
                    stats[0] = 1;
                    stats[18] = u8::from(self.audio_failed || self.muted.load(Ordering::Acquire));
                    stats[28..].fill(255);
                    self.send(Kind::FeatureStats, p.id, stats)?;
                }
                if self.pipeline {
                    self.pipeline(p.id)?;
                }
            }
            Kind::FeatureStats => {
                if p.body[0] != 1 || p.body[17] > 60 || p.body[18] > 1 || p.body[19] > 1 {
                    return Err(Error::Malformed);
                }
                if self.flag(cap::AUDIO) && p.body[18] == 1 {
                    self.link.progress.send_modify(Progress::mute);
                    self.audio = false;
                }
                if self.flag(cap::SESSION | cap::REFINE | cap::FEEDBACK) {
                    if !self.pipeline && (p.id & !1) == pipeline::OFFER {
                        self.pipeline = true;
                        self.datagrams = self.link.io.pointer_supported() && p.id & 1 == 1;
                        self.pipeline(pipeline::MIDDLE_BUTTON_REPLY | (p.id & 1))?;
                    }
                    if self.format.preset.is_none() {
                        if let Some(q) = [Preset::SharpText, Preset::Balanced, Preset::DataSaver]
                            .into_iter()
                            .find(|q| q.offer_id() == p.id)
                        {
                            self.change(self.monitor.id, Some(q))?;
                        }
                    }
                }
            }
            Kind::AudioStats if self.flag(cap::AUDIO) => {}
            Kind::Pipeline if self.pipeline => {
                let sample = Sample::decode(&p.body)?;
                self.datagrams &= sample.datagram;
                if p.id == trackpad::OFFER && !self.gestures && self.flag(cap::INPUT) {
                    self.gestures = true;
                    self.pipeline(trackpad::OFFER | 2)?;
                }
            }
            Kind::Refresh => self.need_idr = true,
            Kind::Ack => {
                if p.body[0] > 3 {
                    return Err(Error::Malformed);
                }
                let generation = self.flight.ack(p.id)?;
                self.thermal = p.body[0];
                if self.format.preset.is_none() && generation == self.format.view.generation {
                    self.ready()?;
                }
            }
            Kind::PictureReady if self.format.preset.is_some() => {
                if p.id == self.format.view.generation
                    && self.link.progress.borrow().encoder.is_some()
                {
                    self.ready()?;
                }
            }
            Kind::SelectDisplay if self.flag(cap::MULTI_DISPLAY_V1) => {
                if p.id == self.inventory_id {
                    let select = SelectDisplay::decode(&p.body)?;
                    inventory(&self.link.source.monitors, self.monitor.id)?.selection(select.0)?;
                    self.change(select.0, self.format.preset)?;
                }
            }
            Kind::SelectQuality if self.format.preset.is_some() => {
                if p.id == self.format.view.generation {
                    self.change(self.monitor.id, Some(Preset::try_from(p.body[0])?))?;
                }
            }
            Kind::Heartbeat | Kind::Release | Kind::Motion | Kind::Input | Kind::ViewerInput
                if self.flag(cap::INPUT) =>
            {
                if p.kind == Kind::ViewerInput && !self.pipeline {
                    return Err(Error::Unsupported);
                }
                let mut a = self.link.input.lock().map_err(|_| Error::State)?;
                if a.scope() == Some(self.scope())
                    && a.receive(&p, self.gestures, now)
                    && p.kind == Kind::Motion
                {
                    Self::mark(&mut self.pointer_marks, now, 1000);
                }
            }
            _ => return Err(Error::Unsupported),
        }
        Ok(())
    }
    fn captured(&mut self, generation: u64, result: Result<Option<Frame>>) -> Result<()> {
        self.flight.busy = false;
        if generation != self.format.view.generation {
            return Ok(());
        }
        if matches!(result, Err(Error::State)) {
            // DXGI_ERROR_ACCESS_LOST. Cut input first. A single transient
            // loss can re-open the same normal desktop, in View Only with
            // a new generation, fresh keyframe and new readiness barrier.
            self.link
                .input
                .lock()
                .map_err(|_| Error::State)?
                .revoke(Cutoff::Geometry);
            if !self.link.source.platform.available()
                || self
                    .last_loss
                    .is_some_and(|at| at.elapsed() < Duration::from_secs(4))
            {
                return Err(Error::ViewOnly);
            }
            self.last_loss = Some(Instant::now());
            self.reset_output(self.monitor.clone(), self.format.preset, false)?;
            self.next_capture = Instant::now() + Duration::from_millis(140);
            return Ok(());
        }
        let Some(frame) = result? else { return Ok(()) };
        if frame.format.view != self.format.view
            || frame.format.mbps != self.format.mbps
            || (frame.format.hevc && !self.flag(cap::HEVC))
        {
            return Err(Error::Media);
        }
        let now = Instant::now();
        self.next = self.next.checked_add(1).ok_or(Error::State)?;
        let n = frame.data.len();
        let encoder = (frame.format.hevc, frame.hardware);
        if frame.sync {
            self.need_idr = false;
        }
        if self.refined && frame.sync {
            self.last_change = None;
        } else {
            self.refined = false;
            self.last_change = Some(now);
        }
        let bytes = frame.wire(self.session, self.next)?;
        let kbps = self.policy.budget().map_or(0, |v| v.kbps());
        self.primary
            .try_send((bytes, kbps))
            .map_err(|_| Error::Transport)?;
        self.flight.pending.push((self.next, generation, n, now));
        Self::mark(&mut self.frame_marks, now, 240);
        self.last_frame = now;
        self.link.progress.send_if_modified(|p| {
            if p.encoder == Some(encoder) {
                return false;
            }
            p.encoder = Some(encoder);
            true
        });
        Ok(())
    }
    fn tick(&mut self) -> Result<()> {
        let now = Instant::now();
        if now.duration_since(self.last_probe) > Duration::from_secs(8)
            || self
                .flight
                .pending
                .iter()
                .any(|f| now.duration_since(f.3) > Duration::from_secs(8))
            || (!self.active && now.duration_since(self.last_frame) > Duration::from_secs(12))
        {
            return Err(Error::Timeout);
        }
        if !self.link.source.platform.available() {
            return Err(Error::ViewOnly);
        }
        let events = self
            .link
            .input
            .lock()
            .map_err(|_| Error::State)?
            .tick(now)?;
        for e in events {
            if e.kind != Kind::Cursor || self.pipeline {
                self.output(e)?;
            }
        }
        if now.duration_since(self.last_sample) >= Duration::from_millis(100) {
            self.last_sample = now;
            if let Some(s) = self.link.io.sample() {
                let ns = self.elapsed();
                if s.kind != PathKind::Lan {
                    self.policy.require_overlay();
                }
                self.policy.sample(
                    s.rtt_ms,
                    ns,
                    now.duration_since(self.last_frame) < Duration::from_millis(250),
                );
                self.policy.pressure(
                    Feedback {
                        rtt_ms: s.rtt_ms,
                        loss: s.loss,
                        thermal: self.thermal,
                        age_ms: s.queue_ms,
                    },
                    ns,
                );
                self.link.progress.send_if_modified(|p| {
                    let rate = self.policy.kbps();
                    let changed = p.kbps != rate || p.route != Some(s.kind);
                    p.kbps = rate;
                    p.route = Some(s.kind);
                    changed
                });
            }
        }
        // The timer rounds wakeups to milliseconds. Keep an absolute 60 Hz
        // grid so the rounding error doesn't cost a full tick each frame.
        if now + Duration::from_millis(1) < self.next_capture || !self.flight.take(&mut self.policy)
        {
            return Ok(());
        }
        let idle = self
            .last_change
            .is_some_and(|t| now.duration_since(t) >= Duration::from_millis(220));
        if idle
            && !self.refined
            && self.flag(cap::REFINE)
            && self.format.preset != Some(Preset::DataSaver)
            && self.policy.allows_refinement()
        {
            self.refined = true;
            self.need_idr = true;
        }
        self.video
            .try_send(Demand {
                monitor: self.monitor.clone(),
                format: self.format,
                key: self.need_idr,
                kbps: self.policy.kbps(),
            })
            .map_err(|_| Error::Media)?;
        let period = Duration::from_nanos(1_000_000_000 / if self.thermal >= 2 { 30 } else { 60 });
        self.next_capture += period;
        if self.next_capture <= now + period / 2 {
            self.next_capture = now + period;
        }
        Ok(())
    }
}
fn path(io: &Pipes, ceiling: u8) -> PathController {
    let overlay = io.sample().is_none_or(|s| s.kind != PathKind::Lan);
    PathController::new(u32::from(ceiling), overlay, 60, false)
}

pub async fn run(link: Link) -> Result<()> {
    let connection = nonce()?;
    let done = Arc::new(AtomicBool::new(false));
    let _cut = Cut {
        connection,
        input: link.input.clone(),
        io: link.io.clone(),
        done: done.clone(),
    };
    let monitor = link
        .source
        .monitors
        .iter()
        .find(|m| m.id == link.source.selected)
        .ok_or(Error::State)?
        .clone();
    let mut stopped = link.select.clone();
    let Joined {
        session,
        flags,
        format,
    } = tokio::select! {
        _=stopped.wait_for(|id|*id==0)=>return Err(Error::Stopped),
        hello=timeout(Duration::from_secs(8),handshake(&link,&monitor))=>hello.map_err(|_|Error::Timeout)??,
    };
    let mut tasks = Tasks::new();
    let (tx, mut rx) = mpsc::channel(64);
    for lane in [Lane::Primary, Lane::Control] {
        reader(&mut tasks, link.io.clone(), lane, session, tx.clone());
    }
    if link.io.pointer_supported() {
        let io = link.io.clone();
        let channel = tx.clone();
        tasks.spawn(async move {
            loop {
                let m = Movement::decode(&io.read_pointer().await?)?;
                // Drop a stale pointer instead of queuing a backlog behind reliable input.
                let _ = channel.try_send(Inbound::Pointer(m));
            }
        });
    }
    if flags & cap::AUDIO != 0 {
        let io = link.io.clone();
        let channel = tx.clone();
        tasks.spawn(async move {
            let join = Packet::new(Kind::AudioJoin, session, 1, [])?;
            match timeout(Duration::from_secs(5), io.receive(Lane::Audio)).await {
                Ok(Ok(p)) if p == join => channel.send(Inbound::Wire(p)).await,
                _ => channel.send(Inbound::AudioFailed).await,
            }
            .map_err(|_| Error::Stopped)?;
            std::future::pending::<Result<()>>().await
        });
    }
    let primary = writer(&mut tasks, link.io.clone(), Lane::Primary, 8);
    let control = writer(&mut tasks, link.io.clone(), Lane::Control, 48);
    let policy = path(&link.io, format.mbps);
    let video = capture(link.source.platform.clone(), tx.clone(), done.clone())?;
    let now = Instant::now();
    link.progress.send_modify(|p| {
        p.viewer = Some(link.io.authenticated_peer());
        p.display = Some(monitor.id);
    });
    let muted = link.progress.borrow().muted.clone();
    let mut s = Session {
        link,
        connection,
        session,
        flags,
        monitor,
        format,
        primary,
        control,
        video,
        flight: Flight::default(),
        policy,
        next: 0,
        need_idr: true,
        inventory_id: nonce()?,
        active: false,
        pipeline: false,
        gestures: false,
        datagrams: false,
        audio: false,
        audio_failed: false,
        muted,
        start: now,
        last_probe: now,
        last_sample: now,
        next_capture: now + Duration::from_millis(70),
        last_frame: now,
        last_change: None,
        refined: false,
        last_loss: None,
        pointer_marks: VecDeque::new(),
        frame_marks: VecDeque::new(),
        thermal: 0,
    };
    s.displays()?;
    let mut clock = interval(Duration::from_nanos(1_000_000_000 / 120));
    clock.set_missed_tick_behavior(MissedTickBehavior::Skip);
    loop {
        tokio::select! {
            biased;
            request=s.link.select.changed()=>{
                let id=*s.link.select.borrow_and_update();
                if request.is_err() || id==0{
                    done.store(true,Ordering::Release);
                    tasks.abort_all();
                    {
                        let mut auth=s.link.input.lock().map_err(|_|Error::State)?;
                        if auth.scope().is_some_and(|v|v.connection==connection){auth.detach(Cutoff::HostStop);}
                    }
                    let io=&s.link.io;
                    let _=timeout(Duration::from_millis(250),async{
                        io.send(&Packet::new(Kind::EndSharing,session,1,[])?).await?;
                        io.finish(Lane::Control).await
                    }).await;
                    return Ok(())
                }
                s.change(id,s.format.preset)?;
            }
            _=tasks.join_next()=>return Err(Error::Transport),
            _=clock.tick()=>s.tick()?,
            incoming=rx.recv()=>match incoming.ok_or(Error::Transport)? {
                Inbound::Wire(p) if p.kind==Kind::AudioJoin=>{
                    if s.audio || !s.flag(cap::AUDIO){return Err(Error::State)}
                    if s.muted.load(Ordering::Acquire){continue}
                    s.audio=start_audio(&mut tasks,&s.link,session,tx.clone(),done.clone(),s.start).is_ok();
                    s.audio_failed = !s.audio;
                    s.link.progress.send_modify(|p|{p.audio=s.audio && !s.muted.load(Ordering::Acquire);p.audio_failed=s.audio_failed;});
                }
                Inbound::AudioFailed=>{
                    s.audio=false;
                    s.audio_failed=true;
                    s.link.progress.send_modify(|p|{p.audio_failed=true;p.audio=false;});
                }
                Inbound::Wire(p)=>s.receive(p)?,
                Inbound::Captured(epoch,answer)=>s.captured(epoch,answer)?,
                Inbound::Pointer(m) if s.datagrams=>{
                    let mut auth=s.link.input.lock().map_err(|_|Error::State)?;
                    if auth.scope()==Some(s.scope()) && auth.pointer(m,Instant::now()){
                        Session::mark(&mut s.pointer_marks,Instant::now(),1000);
                    }
                }
                Inbound::Pointer(_)=>{},
            }
        }
    }
}

#[test]
fn admission_reserves_an_encoder_slot_and_caps_all_pending_frames() {
    let mut q = Flight::default();
    let mut policy = PathController::new(20, false, 60, false);
    for i in 1..=2 {
        assert!(q.take(&mut policy));
        assert!(!q.take(&mut policy));
        q.busy = false;
        q.pending.push((i, 1, 3000, Instant::now()));
    }
    for _ in 0..100 {
        assert!(!q.take(&mut policy));
    }
    assert!(q.ack(3).is_err());
    assert_eq!(q.ack(1).unwrap(), 1);
    assert!(q.take(&mut policy));
    assert_eq!(q.depth(), 2);
}
