//! One authenticated viewer per handle. Only the owning task can see the wire
//! grant. Polling or queuing a UI action never blocks the network reader.
use crate::{
    display::{DisplayInventory, DisplaySwitched},
    input::{Action, Control, Cutoff, Sender},
    media::{AudioBlock, AudioClock, Config, Continuity, Decision, Picture},
    nonce,
    p2p::{Destination, Node, PathSample},
    pairing::{canonical, Pin},
    quality::{Preset, Status},
    stats::Stats,
    transport::{Identity, Route},
    wire::{capability as cap, Geometry, Kind, Packet},
    Error, Result,
};
use std::{
    sync::{
        atomic::{AtomicBool, AtomicU64, Ordering::SeqCst},
        mpsc as sync, Arc, Mutex,
    },
    time::{Duration, Instant},
};
use tokio::{
    sync::{mpsc, watch},
    time::timeout,
};

#[derive(Clone)]
pub struct Options {
    pub address: String,
    pub port: u16,
    pub peer: Pin,
    pub hevc: bool,
    pub audio: bool,
    pub returning: Option<u64>,
}
impl Options {
    fn offered(&self, overlay: bool) -> u16 {
        let mut flags = cap::REQUIRED
            | cap::FULL_RANGE
            | cap::INPUT
            | cap::OVERLAY
            | cap::REFINE
            | cap::IDLE
            | cap::PATH_STATS
            | cap::FEEDBACK
            | cap::SESSION
            | cap::MULTI_DISPLAY_V1;
        if self.hevc {
            flags |= cap::HEVC;
        }
        if self.audio {
            flags |= cap::AUDIO;
        }
        if overlay {
            flags |= cap::VIA_OVERLAY;
        }
        flags
    }
}

pub enum Event {
    Connected {
        view: Geometry,
        sharing: Option<u64>,
        flags: u16,
        wan: bool,
    },
    Geometry(Geometry),
    Quality(Status),
    Displays(DisplayInventory),
    Switched(DisplaySwitched),
    Access {
        epoch: u64,
        held: Vec<Control>,
    },
    Config(Config),
    Video(Picture),
    Audio(AudioBlock),
    AudioOff,
    Path {
        wan: bool,
        rtt_ms: u32,
        active: Option<PathSample>,
        hevc: Option<bool>,
        video_kbps: Option<u32>,
        target_kbps: Option<u16>,
    },
    Ended(Error),
}

/// An epoch is a local UI fence, never a wire credential.
pub enum Gesture {
    Actions(Vec<Action>),
    Chord(Vec<u16>),
    ReleaseHeld,
    Delta(f64, f64, bool),
}
enum Command {
    Select(u32),
    Offer(Preset),
    Quality(Preset),
    PictureReady(u64),
    Input(u64, Gesture),
    Video {
        id: u64,
        accepted: bool,
        thermal: u8,
    },
    Audio {
        depth: u8,
        accepted: bool,
        decoded: u32,
    },
    AudioOff,
}
#[derive(Default)]
struct Admission {
    epoch: AtomicU64,
    closed: AtomicBool,
}

pub struct Viewer {
    send: mpsc::Sender<Command>,
    stop: watch::Sender<Option<Cutoff>>,
    inbox: Mutex<sync::Receiver<Event>>,
    admission: Arc<Admission>,
}
enum Plan {
    Private(Arc<Identity>, Option<Route>),
    Direct(Arc<Node>, Destination),
}
impl Plan {
    async fn open(self, options: &Options) -> Result<Joined> {
        match self {
            Self::Private(key, route) => links::connect(key, options, route).await,
            Self::Direct(node, target) => links::direct(node, target, options).await,
        }
    }
}
struct Driver {
    commands: mpsc::Receiver<Command>,
    stop: watch::Receiver<Option<Cutoff>>,
    events: sync::SyncSender<Event>,
    admission: Arc<Admission>,
}
impl Viewer {
    pub fn connect(identity: Arc<Identity>, options: Options) -> Result<Self> {
        canonical(&options.address)?;
        if options.port == 0 || options.returning == Some(0) || identity.pin() == options.peer {
            return Err(Error::Trust);
        }
        Self::launch(identity, options, None)
    }
    fn launch(identity: Arc<Identity>, options: Options, route: Option<Route>) -> Result<Self> {
        Self::start(Plan::Private(identity, route), options)
    }
    pub fn connect_direct(node: Arc<Node>, options: Options) -> Result<Self> {
        let target = Destination::restore(&options.address)?;
        if target.fingerprint() != options.peer
            || target.id() == node.id()
            || options.returning == Some(0)
        {
            return Err(Error::Trust);
        }
        Self::start(Plan::Direct(node, target), options)
    }
    fn start(plan: Plan, options: Options) -> Result<Self> {
        let (send, commands) = mpsc::channel(64);
        let (stop, signal) = watch::channel(None);
        let (events, inbox) = sync::sync_channel(24);
        let admission = Arc::new(Admission::default());
        let mut driver = Driver {
            commands,
            stop: signal,
            events,
            admission: admission.clone(),
        };
        std::thread::Builder::new()
            .name("nearview-session".into())
            .spawn(move || {
                let runtime = tokio::runtime::Builder::new_current_thread()
                    .enable_all()
                    .build();
                let ended = match runtime {
                    Ok(rt) => rt
                        .block_on(driver.run(plan, options))
                        .err()
                        .unwrap_or(Error::Stopped),
                    Err(_) => Error::Transport,
                };
                driver.admission.closed.store(true, SeqCst);
                driver.admission.epoch.store(0, SeqCst);
                let _ = driver.events.try_send(Event::Ended(ended));
            })
            .map_err(|_| Error::Transport)?;
        Ok(Self {
            send,
            stop,
            inbox: Mutex::new(inbox),
            admission,
        })
    }
    pub fn poll(&self, ms: u32) -> Result<Option<Event>> {
        let inbox = self.inbox.lock().map_err(|_| Error::State)?;
        match inbox.recv_timeout(Duration::from_millis(ms.min(1000).into())) {
            Ok(event) => Ok(Some(event)),
            Err(sync::RecvTimeoutError::Timeout) => Ok(None),
            Err(sync::RecvTimeoutError::Disconnected) => Err(Error::Stopped),
        }
    }
    fn enqueue(&self, c: Command) -> Result<()> {
        if self.admission.closed.load(SeqCst) {
            return Err(Error::Stopped);
        }
        self.send.try_send(c).map_err(|_| {
            // No silent loss of a key-up, revoke, or decoder response.
            self.stop(Cutoff::SendFailed);
            Error::Transport
        })
    }
    pub fn input(&self, epoch: u64, gesture: Gesture) -> Result<()> {
        if epoch == 0 || self.admission.epoch.load(SeqCst) != epoch {
            return Err(Error::ViewOnly);
        }
        self.enqueue(Command::Input(epoch, gesture))
    }
    pub fn offer_quality(&self, preset: u8) -> Result<()> {
        self.enqueue(Command::Offer(Preset::try_from(preset)?))
    }
    pub fn select_quality(&self, preset: u8) -> Result<()> {
        self.enqueue(Command::Quality(Preset::try_from(preset)?))
    }
    pub fn picture_ready(&self, generation: u64) -> Result<()> {
        if generation == 0 {
            return Err(Error::Malformed);
        }
        self.enqueue(Command::PictureReady(generation))
    }
    pub fn select_display(&self, id: u32) -> Result<()> {
        if id == 0 {
            return Err(Error::Malformed);
        }
        self.enqueue(Command::Select(id))
    }
    pub fn video_result(&self, id: u64, accepted: bool, thermal: u8) -> Result<()> {
        if id == 0 || thermal > 3 {
            return Err(Error::Malformed);
        }
        self.enqueue(Command::Video {
            id,
            accepted,
            thermal,
        })
    }
    pub fn audio_result(&self, accepted: bool, depth: u8, decoded: u32) -> Result<()> {
        self.enqueue(Command::Audio {
            accepted,
            depth,
            decoded,
        })
    }
    pub fn disable_audio(&self) -> Result<()> {
        self.enqueue(Command::AudioOff)
    }
    pub fn stop(&self, why: Cutoff) {
        if !self.admission.closed.swap(true, SeqCst) {
            self.admission.epoch.store(0, SeqCst);
            self.stop.send_replace(Some(why));
        }
    }
}
impl Drop for Viewer {
    fn drop(&mut self) {
        self.stop(Cutoff::Disconnect);
    }
}

mod links;
use links::{Joined, Links};

struct Running {
    id: u64,
    view: Geometry,
    flags: u16,
    sharing: Option<u64>,
    displays: Option<(u64, DisplayInventory)>,
    offered_quality: bool,
    quality: Option<Status>,
    ready: Option<u64>,
    input: Sender,
    epoch: u64,
    stats: Stats,
    codec: Option<bool>,
    continuity: Continuity,
    last_frame: u64,
    pending: Option<(u64, u64)>,
    thermal: u8,
    audio: AudioClock,
    audio_pending: u8,
    origin: Instant,
    last_receive: u64,
    links: Links,
    events: sync::SyncSender<Event>,
    admission: Arc<Admission>,
}

impl Driver {
    async fn run(&mut self, plan: Plan, options: Options) -> Result<()> {
        let Joined {
            overlay,
            id,
            view,
            sharing,
            flags,
            links,
        } = tokio::select! {
            biased;
            _=self.stop.changed()=>return Err(Error::Stopped),
            opened=timeout(Duration::from_secs(16),plan.open(&options))=>{
                opened.map_err(|_|Error::Timeout)??
            }
        };
        let mut state = Running {
            id,
            view,
            flags,
            sharing,
            displays: None,
            offered_quality: false,
            quality: None,
            ready: None,
            input: Sender::new(id, view.generation)?,
            epoch: 0,
            stats: Stats::new(id, flags, overlay),
            codec: None,
            continuity: Continuity::default(),
            last_frame: 0,
            pending: None,
            thermal: 0,
            audio: AudioClock::default(),
            audio_pending: 0,
            origin: Instant::now(),
            last_receive: 0,
            links,
            events: self.events.clone(),
            admission: self.admission.clone(),
        };
        state.emit(Event::Connected {
            view,
            sharing,
            flags,
            wan: overlay,
        })?;
        let result = state.serve(self).await;
        self.admission.closed.store(true, SeqCst);
        self.admission.epoch.store(0, SeqCst);
        let why = match result {
            Ok(why) => why,
            Err(Error::Stopped) => Cutoff::HostStop,
            Err(_) => Cutoff::SendFailed,
        };
        // Never append bytes after a failed stream write. A local cancellation
        // on a healthy stream first attempts reverse transitions and release.
        let final_keys = if result.is_ok() && state.input.interactive() {
            state.input.release_held().ok()
        } else {
            None
        };
        state.input.cutoff(why);
        if let Some(keys) = final_keys {
            let _ = timeout(Duration::from_millis(80), state.links.release(id, keys)).await;
        }
        result.map(|_| ())
    }
}

impl Running {
    fn emit(&self, event: Event) -> Result<()> {
        self.events.try_send(event).map_err(|_| Error::Media)
    }
    fn now(&self) -> u64 {
        self.origin.elapsed().as_nanos() as u64 + 1
    }
    async fn serve(&mut self, driver: &mut Driver) -> Result<Cutoff> {
        let mut timer = tokio::time::interval(Duration::from_millis(250));
        timer.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        let mut last_probe = 0;
        loop {
            if let Some(cutoff) = *driver.stop.borrow() {
                return Ok(cutoff);
            }
            tokio::select! {
                _=driver.stop.changed()=>return Ok(driver.stop.borrow().unwrap_or(Cutoff::Disconnect)),
                _=timer.tick()=>{
                    let now=self.now();
                    if now-self.last_receive>6_000_000_000 || self.pending.is_some_and(|(_,start)|now-start>=2_000_000_000){
                        return Err(Error::Timeout);
                    }
                    if last_probe==0 || self.stats.wan() || now-last_probe>=475_000_000{
                        self.links.check()?;
                        if let Some(path)=self.links.sample(){self.stats.observe_active(path,now);}
                        for packet in self.stats.probe(now)?{self.links.send(&packet).await?;}
                        last_probe=now;
                    }
                }
                packet=links::next(self.links.feedback_in.as_mut())=>self.receive(packet?).await?,
                // One in-flight decoder submission. The independent feedback
                // channel stays responsive while native MediaCodec is busy.
                packet=links::next(Some(&mut self.links.main_in)),if self.pending.is_none()=>self.receive(packet?).await?,
                packet=links::next(self.links.audio.as_mut().map(|audio|&mut audio.inbox))=>{
                    if self.audio_packet(packet).is_err(){self.audio_off()?;}
                }
                command=driver.commands.recv()=>{
                    let Some(command)=command else{return Ok(Cutoff::Disconnect)};
                    if !self.admission.closed.load(SeqCst){self.command(command).await?;}
                }
            }
        }
    }

    fn access(&self) -> Result<()> {
        self.admission.epoch.store(self.epoch, SeqCst);
        self.emit(Event::Access {
            epoch: self.epoch,
            held: self.input.held().to_vec(),
        })
    }
    fn audio_off(&mut self) -> Result<()> {
        self.stats.audio_off = true;
        self.stats.depth = 0;
        if self.links.audio.take().is_some() {
            self.emit(Event::AudioOff)?;
        }
        Ok(())
    }
    fn audio_packet(&mut self, p: Result<Packet>) -> Result<()> {
        let block = self.audio.accept(p?, self.now(), self.stats.wan())?;
        if let Some(block) = block {
            if self.audio_pending < 4 && self.events.try_send(Event::Audio(block)).is_ok() {
                self.audio_pending += 1;
                return Ok(());
            }
            self.audio.invalidate();
        }
        self.stats.audio_drops = self.stats.audio_drops.saturating_add(1);
        Ok(())
    }
    async fn ack(&mut self, id: u64, decision: Decision) -> Result<()> {
        if decision != Decision::Decode {
            self.stats.video_drops = self.stats.video_drops.saturating_add(1);
            if decision == Decision::RequestIdr {
                self.links
                    .send(&Packet::new(Kind::Refresh, self.id, self.now(), [])?)
                    .await?;
            }
        }
        self.links
            .send(&Packet::new(Kind::Ack, self.id, id, [self.thermal])?)
            .await
    }

    async fn command(&mut self, command: Command) -> Result<()> {
        match command {
            Command::Offer(preset) => {
                if !self.offered_quality
                    && self.flags & (cap::REFINE | cap::SESSION) == (cap::REFINE | cap::SESSION)
                {
                    self.offered_quality = true;
                    self.links
                        .send(&self.stats.feature_packet(preset.offer_id())?)
                        .await?;
                }
            }
            Command::Quality(preset) => {
                if self
                    .quality
                    .is_some_and(|q| q.coded == self.view && q.preset != preset)
                {
                    self.links
                        .send(&Packet::new(
                            Kind::SelectQuality,
                            self.id,
                            self.view.generation,
                            [preset as u8],
                        )?)
                        .await?;
                }
            }
            Command::PictureReady(generation) => {
                // A decoder input ACK is not a rendered picture. Only signal a
                // native output for the current configuration, at most once.
                if self.ready != Some(generation)
                    && self.codec.is_some()
                    && generation == self.view.generation
                    && self.quality.is_some_and(|q| q.coded == self.view)
                {
                    self.links
                        .send(&Packet::new(Kind::PictureReady, self.id, generation, [])?)
                        .await?;
                    self.ready = Some(generation);
                }
            }
            Command::Select(id) => {
                // Selection is a viewing action. Only an approved display
                // inventory can offer a target, independently of input grants.
                if let Some((version, list)) = &self.displays {
                    if let Ok(selection) = list.selection(id) {
                        self.links
                            .send(&Packet::new(
                                Kind::SelectDisplay,
                                self.id,
                                *version,
                                selection.encode()?,
                            )?)
                            .await?;
                    }
                }
            }
            Command::Input(epoch, gesture) => {
                if epoch == 0 || epoch != self.epoch || !self.input.interactive() {
                    return Ok(());
                }
                let moving = match &gesture {
                    Gesture::Delta(..) => true,
                    Gesture::Actions(actions) => {
                        matches!(actions.as_slice(), [Action::Absolute(..)])
                    }
                    _ => false,
                };
                let packets = match gesture {
                    Gesture::Delta(x, y, scroll) => self.input.delta(x, y, scroll),
                    Gesture::Actions(actions) => self.input.batch(&actions),
                    Gesture::Chord(keys) => self.input.chord(&keys),
                    Gesture::ReleaseHeld => self.input.release_held(),
                };
                // Invalid shortcuts have no partial effect. Return the real
                // selection so a client cannot paint a held key speculatively.
                if let Ok(packets) = packets {
                    self.links.check()?;
                    for packet in packets {
                        if self.admission.closed.load(SeqCst) {
                            break;
                        }
                        self.links.send(&packet).await?;
                    }
                }
                if !moving {
                    self.access()?;
                }
            }
            Command::Video {
                id,
                accepted,
                thermal,
            } => {
                let (pending, _) = self.pending.take().ok_or(Error::State)?;
                if id != pending {
                    return Err(Error::State);
                }
                self.thermal = thermal;
                let decision = if accepted {
                    Decision::Decode
                } else {
                    self.continuity.request(self.now())
                };
                self.ack(id, decision).await?;
            }
            Command::Audio {
                accepted,
                depth,
                decoded,
            } => {
                self.audio_pending = self.audio_pending.checked_sub(1).ok_or(Error::State)?;
                // Queue admission and actual PCM output occur at different times.
                // Only the native decoder may count completed 480-frame blocks.
                self.stats.decoded_audio = self.stats.decoded_audio.max(decoded);
                if !accepted {
                    self.stats.audio_drops = self.stats.audio_drops.saturating_add(1);
                    self.audio.invalidate();
                }
                if !self.stats.audio_off {
                    self.stats.depth = depth.min(60);
                }
            }
            Command::AudioOff => self.audio_off()?,
        }
        Ok(())
    }

    async fn receive(&mut self, p: Packet) -> Result<()> {
        let now = self.now();
        self.last_receive = now;
        match p.kind {
            Kind::Grant | Kind::Revoke | Kind::Challenge if self.flags & cap::INPUT != 0 => {
                // Independent media delivery may overtake an old grant and
                // its revoke. Never activate a grant on another display.
                if p.kind == Kind::Grant
                    && (self.flags & cap::MULTI_DISPLAY_V1 != 0 || self.quality.is_some())
                {
                    let mut reader = crate::wire::Reader(&p.body);
                    reader.id()?;
                    let generation = reader.id()?;
                    reader.finish()?;
                    if generation != self.view.generation {
                        return Ok(());
                    }
                }
                let before = self.input.interactive();
                if let Some(heartbeat) = self.input.receive(&p)? {
                    self.links.send(&heartbeat).await?;
                }
                if before != self.input.interactive() {
                    self.epoch = if self.input.interactive() {
                        nonce()?
                    } else {
                        0
                    };
                    self.access()?;
                }
            }
            Kind::DisplayInventory if self.flags & cap::MULTI_DISPLAY_V1 != 0 => {
                let list = DisplayInventory::decode(&p.body)?;
                self.displays = Some((p.id, list.clone()));
                self.emit(Event::Displays(list))?;
            }
            Kind::DisplaySwitched if self.flags & cap::MULTI_DISPLAY_V1 != 0 => {
                let change = DisplaySwitched::decode(&p.body)?;
                self.emit(Event::Switched(change))?;
            }
            Kind::QualityStatus if self.offered_quality => {
                let status = Status::decode(p.id, &p.body)?;
                if status.coded.generation == self.view.generation && status.coded != self.view {
                    return Err(Error::Malformed);
                }
                self.quality = Some(status);
                self.emit(Event::Quality(status))?;
            }
            Kind::Geometry => {
                let view = Geometry::decode(&p.body)?;
                if let Some(q) = self.quality {
                    if q.coded != view {
                        return Err(Error::Malformed);
                    }
                } else if view.width > 1920 || view.height > 1080 {
                    return Err(Error::Unsupported);
                }
                if view.generation == self.view.generation || p.id != view.generation {
                    return Err(Error::State);
                }
                // A live display switch already revoked the old host ledger.
                // An unscoped Release racing a fresh grant would revoke it too.
                if self.input.interactive()
                    && self.flags & cap::MULTI_DISPLAY_V1 == 0
                    && self.quality.is_none()
                {
                    self.links
                        .send(&Packet::new(Kind::Release, self.id, nonce()?, [])?)
                        .await?;
                }
                self.input.change_geometry(view.generation)?;
                self.epoch = 0;
                self.access()?;
                self.codec = None;
                self.view = view;
                self.ready = None;
                self.continuity.invalidate();
                self.emit(Event::Geometry(view))?;
            }
            Kind::Config => {
                let config = Config::decode(&p.body, self.view, self.flags)?;
                if self
                    .quality
                    .is_some_and(|q| q.coded != self.view || q.ceiling != config.mbps)
                {
                    return Err(Error::Malformed);
                }
                self.codec = Some(config.hevc());
                self.continuity.invalidate();
                self.emit(Event::Config(config))?;
            }
            Kind::Picture => {
                let picture = Picture::decode(p, self.codec.ok_or(Error::State)?, false)?;
                if picture.id <= self.last_frame {
                    return Err(Error::State);
                }
                self.last_frame = picture.id;
                self.stats.count_video(now, picture.annex_b.len());
                let decision = self.continuity.receive(picture.sequence, picture.sync, now);
                if decision == Decision::Decode {
                    self.pending = Some((picture.id, now));
                    self.emit(Event::Video(picture))?;
                } else {
                    self.ack(picture.id, decision).await?;
                }
            }
            Kind::Echo | Kind::FeatureStats | Kind::AudioStats | Kind::PathStats => {
                if let Some(reply) = self.stats.receive(&p, now)? {
                    self.links.send(&reply).await?;
                }
                if self.stats.audio_off {
                    self.audio_off()?;
                }
                if p.kind == Kind::Echo {
                    self.emit(Event::Path {
                        wan: self.stats.wan(),
                        rtt_ms: self.stats.path.smoothed.round() as u32,
                        active: self.stats.active,
                        hevc: self.codec,
                        video_kbps: self.stats.recent_kbps(now),
                        target_kbps: self.stats.target_kbps,
                    })?;
                }
            }
            Kind::Close => return Err(Error::Stopped),
            Kind::EndSharing if self.sharing.is_some() => return Err(Error::Stopped),
            _ => return Err(Error::Unsupported),
        }
        Ok(())
    }
}

#[cfg(all(test, target_os = "macos"))]
mod swift_peer;
