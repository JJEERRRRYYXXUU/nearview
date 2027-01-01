//! One authenticated viewer per handle. Only the owning task can see the wire
//! grant. Polling or queuing a UI action never blocks the network reader.
use crate::{
    display::{DisplayInventory, DisplaySwitched},
    input::{Action, Control, Cutoff, Sender},
    media::{AudioBlock, AudioClock, Config, Continuity, Decision, Picture},
    nonce,
    p2p::{Destination, Node, PathSample},
    pairing::{canonical, Pin},
    pipeline::{Cursor, Movement, PointerDelivery, Sample, OFFER},
    quality::{Preset, Status},
    stats::Stats,
    trackpad::{self, Trackpad},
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
        paused: bool,
        can_toggle: bool,
    },
    Pipeline(Sample),
    Cursor(Cursor),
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
    Trackpad(Trackpad),
}
impl Gesture {
    fn pointer(&self) -> bool {
        match self {
            Self::Delta(_, _, false) => true,
            Self::Actions(a) => matches!(a.as_slice(), [Action::Absolute(..)]),
            _ => false,
        }
    }
}

// Only the last adjacent motion can still change. A discrete action closes
// its slot before entering the FIFO. The driver takes the value once, without
// holding either lock while touching the transport.
struct InputTask {
    epoch: u64,
    gesture: Mutex<Option<Gesture>>,
}
impl InputTask {
    fn take(&self) -> Result<Option<Gesture>> {
        Ok(self.gesture.lock().map_err(|_| Error::State)?.take())
    }
    fn merge(&self, next: &Gesture) -> Result<bool> {
        let mut slot = self.gesture.lock().map_err(|_| Error::State)?;
        match (slot.as_mut(), next) {
            (Some(Gesture::Delta(x, y, false)), Gesture::Delta(dx, dy, false)) => {
                // A wire delta is bounded to 2^20 ticks of 1/64 point.
                *x = (*x + dx).clamp(-16_384., 16_384.);
                *y = (*y + dy).clamp(-16_384., 16_384.);
            }
            (Some(Gesture::Actions(a)), Gesture::Actions(b)) => a.clone_from(b),
            (Some(Gesture::Trackpad(a)), Gesture::Trackpad(b)) => return Ok(a.merge(*b)),
            _ => return Ok(false),
        }
        Ok(true)
    }
}

enum Command {
    Select(u32),
    Offer(Preset),
    Quality(Preset),
    PictureReady(u64),
    Input(Arc<InputTask>),
    Mode(u64, bool),
    Decoding(u32, u32, u16),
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
    toggle: AtomicU64,
    pad: AtomicU64,
    closed: AtomicBool,
}

pub struct Viewer {
    send: mpsc::Sender<Command>,
    stop: watch::Sender<Option<Cutoff>>,
    inbox: Mutex<sync::Receiver<Event>>,
    motion: Mutex<Option<Arc<InputTask>>>,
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
            motion: Mutex::new(None),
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
    pub fn trackpad_host(&self) -> Option<crate::pairing::HostPlatform> {
        trackpad::platform(self.admission.pad.load(SeqCst))
    }
    pub fn input(&self, epoch: u64, gesture: Gesture) -> Result<()> {
        let mut pending = self.motion.lock().map_err(|_| Error::State)?;
        if epoch == 0 || self.admission.epoch.load(SeqCst) != epoch {
            return Err(Error::ViewOnly);
        }
        if matches!(gesture, Gesture::Trackpad(_)) && self.trackpad_host().is_none() {
            return Err(Error::Unsupported);
        }
        let moving = gesture.pointer() || matches!(gesture,Gesture::Trackpad(g) if g.continuous());
        if moving {
            match &gesture {
                Gesture::Delta(x, y, _) if !x.is_finite() || !y.is_finite() => {
                    return Err(Error::Malformed)
                }
                Gesture::Actions(a) if matches!(a.as_slice(), [Action::Absolute(x,y)] if *x > 1_000_000 || *y > 1_000_000) => {
                    return Err(Error::Malformed)
                }
                _ => {}
            }
            if let Some(previous) = pending.as_ref() {
                if previous.epoch == epoch && previous.merge(&gesture)? {
                    return Ok(());
                }
            }
        }
        let task = Arc::new(InputTask {
            epoch,
            gesture: Mutex::new(Some(gesture)),
        });
        *pending = moving.then(|| task.clone());
        self.enqueue(Command::Input(task))
    }
    fn fence(&self, command: Command) -> Result<()> {
        let mut pending = self.motion.lock().map_err(|_| Error::State)?;
        if let Some(last) = pending.take() {
            if matches!(command, Command::Mode(_, false) | Command::Select(_)) {
                last.take()?;
            }
        }
        self.enqueue(command)
    }
    pub fn set_input_enabled(&self, epoch: u64, enabled: bool) -> Result<()> {
        if epoch == 0
            || self
                .admission
                .toggle
                .compare_exchange(epoch, 0, SeqCst, SeqCst)
                .is_err()
        {
            return Err(Error::ViewOnly);
        }
        self.admission.epoch.store(0, SeqCst);
        self.fence(Command::Mode(epoch, enabled))
    }
    pub fn decoding(&self, us: u32, stale: u32, fps: u16) -> Result<()> {
        self.enqueue(Command::Decoding(us.min(5_000_000), stale, fps.min(240)))
    }
    pub fn offer_quality(&self, preset: u8) -> Result<()> {
        self.enqueue(Command::Offer(Preset::try_from(preset)?))
    }
    pub fn select_quality(&self, preset: u8) -> Result<()> {
        self.fence(Command::Quality(Preset::try_from(preset)?))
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
        self.fence(Command::Select(id))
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
    offered_pipeline: bool,
    pipeline: bool,
    middle_button: bool,
    datagrams: bool,
    delivery: PointerDelivery,
    decoding: Sample,
    barrier: u64,
    last_move: u64,
    unsynced: Option<(Packet, tokio::time::Instant)>,
    pointer_times: std::collections::VecDeque<u64>,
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
            offered_pipeline: flags & (cap::SESSION | cap::REFINE | cap::FEEDBACK)
                == (cap::SESSION | cap::REFINE | cap::FEEDBACK),
            pipeline: false,
            middle_button: false,
            datagrams: links.pointer_supported(),
            delivery: PointerDelivery::default(),
            decoding: Sample::default(),
            barrier: 0,
            last_move: 0,
            unsynced: None,
            pointer_times: Default::default(),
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
        if state.offered_pipeline {
            state
                .links
                .send(
                    &state
                        .stats
                        .feature_packet(OFFER | u64::from(state.datagrams))?,
                )
                .await?;
        }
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
            let settle = self.unsynced.as_ref().map(|(_, deadline)| *deadline);
            tokio::select! {
                _=async {if let Some(d)=settle{ tokio::time::sleep_until(d).await; }},if settle.is_some()=>self.settle().await?,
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

    async fn settle(&mut self) -> Result<()> {
        if let Some((packet, _)) = self.unsynced.take() {
            self.links.send(&packet).await?;
            self.barrier = packet.id;
        }
        Ok(())
    }
    fn reset_lane(&mut self) {
        self.barrier = 0;
        self.last_move = 0;
        self.unsynced = None;
        self.delivery = PointerDelivery::default();
    }
    fn access(&self) -> Result<()> {
        self.admission.epoch.store(
            if self.input.interactive() {
                self.epoch
            } else {
                0
            },
            SeqCst,
        );
        self.admission
            .toggle
            .store(if self.pipeline { self.epoch } else { 0 }, SeqCst);
        self.emit(Event::Access {
            epoch: self.epoch,
            held: self.input.held().to_vec(),
            paused: self.input.authorized() && !self.input.interactive(),
            can_toggle: self.pipeline,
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
            Command::Decoding(us, stale, fps) => {
                self.decoding.fps = fps;
                self.decoding.stage_us = us;
                self.decoding.stale = stale;
            }
            Command::Mode(epoch, enabled) => {
                if self.pipeline && epoch == self.epoch && epoch != 0 {
                    if enabled != self.input.interactive() {
                        self.unsynced = None;
                        let packet = self.input.set_input_enabled(enabled)?;
                        self.links.send(&packet).await?;
                        self.barrier = packet.id;
                        // Invalidate UI work captured before either transition.
                        self.epoch = nonce()?;
                    }
                    self.access()?;
                }
            }
            Command::Input(task) => {
                let epoch = task.epoch;
                if epoch == 0 || epoch != self.epoch || !self.input.interactive() {
                    return Ok(());
                }
                let Some(gesture) = task.take()? else {
                    return Ok(());
                };
                if !self.middle_button
                    && matches!(&gesture, Gesture::Actions(a)
                    if a.iter().any(|action| matches!(action, Action::Change(Control::Button(3), _))))
                {
                    return Ok(());
                }
                let moving = gesture.pointer();
                let scrolling =
                    matches!(gesture, Gesture::Delta(_, _, true) | Gesture::Trackpad(_));
                let packets = match gesture {
                    Gesture::Delta(x, y, scroll) => self.input.delta(x, y, scroll),
                    Gesture::Actions(actions) => self.input.batch(&actions),
                    Gesture::Chord(keys) => self.input.chord(&keys),
                    Gesture::ReleaseHeld => self.input.release_held(),
                    Gesture::Trackpad(g) => self
                        .input
                        .trackpad(trackpad::platform(self.admission.pad.load(SeqCst)), g),
                };
                // Invalid shortcuts have no partial effect. Return the real
                // selection so a client cannot paint a held key speculatively.
                if let Ok(packets) = packets {
                    self.links.check()?;
                    if !moving {
                        self.settle().await?;
                    }
                    for packet in packets {
                        if self.admission.closed.load(SeqCst) {
                            break;
                        }
                        if moving {
                            if self.pointer_times.len() == 1000 {
                                self.pointer_times.pop_front();
                            }
                            self.last_move = packet.id;
                            self.pointer_times.push_back(self.now());
                            if self.pipeline && self.datagrams {
                                if self.unsynced.as_ref().is_some_and(|(last, _)| {
                                    last.body.get(16) != packet.body.get(16)
                                }) {
                                    self.settle().await?;
                                }
                                if let Some(m) = Movement::from_motion(&packet, self.barrier) {
                                    if self.links.send_pointer(&m.wire()) {
                                        self.unsynced = Some((
                                            packet,
                                            tokio::time::Instant::now() + Duration::from_millis(65),
                                        ));
                                        continue;
                                    }
                                }
                                self.datagrams = false;
                            }
                        }
                        self.settle().await?;
                        self.links.send(&packet).await?;
                        self.barrier = packet.id;
                    }
                }
                if !moving && !scrolling {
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
            Kind::Pipeline if self.offered_pipeline => {
                let sample = Sample::decode(&p.body)?;
                self.datagrams &= sample.datagram;
                let first = !self.pipeline;
                if !first && trackpad::platform(p.id).is_some() {
                    // Never change the approved shortcut mapping mid-session.
                    let _ = self.admission.pad.compare_exchange(0, p.id, SeqCst, SeqCst);
                }
                if first {
                    self.pipeline = true;
                    self.middle_button = crate::pipeline::supports_middle_button(p.id);
                    if self.input.authorized() {
                        self.access()?;
                    }
                }
                while self
                    .pointer_times
                    .front()
                    .is_some_and(|t| now.saturating_sub(*t) >= 1_000_000_000)
                {
                    self.pointer_times.pop_front();
                }
                self.decoding.kbps = self
                    .stats
                    .recent_kbps(now)
                    .unwrap_or_default()
                    .min(1_000_000);
                self.decoding.pointer_hz = self.pointer_times.len() as u16;
                if self.datagrams
                    && self.delivery.degraded(
                        self.decoding.pointer_hz,
                        sample.pointer_hz,
                        self.unsynced.is_some(),
                        now,
                    )
                {
                    // The next ordered edge or the existing 65 ms tail sends
                    // the final cumulative point once. Never retry in a loop.
                    self.datagrams = false;
                }
                self.decoding.datagram = self.datagrams;
                self.emit(Event::Pipeline(Sample {
                    datagram: self.datagrams,
                    ..sample
                }))?;
                self.links
                    .send(&Packet::new(
                        Kind::Pipeline,
                        self.id,
                        if first { trackpad::OFFER } else { p.id },
                        self.decoding.wire(),
                    )?)
                    .await?;
            }
            Kind::Cursor if self.pipeline => {
                if self.input.matches(p.id) {
                    let cursor = Cursor::decode(&p.body)?;
                    if u64::from(cursor.through) >= self.last_move {
                        self.emit(Event::Cursor(cursor))?;
                    }
                }
            }
            Kind::Grant | Kind::PausedGrant | Kind::Revoke | Kind::Challenge
                if self.flags & cap::INPUT != 0 =>
            {
                if p.kind == Kind::PausedGrant && !self.pipeline {
                    return Err(Error::State);
                }
                // Independent media delivery may overtake an old grant and
                // its revoke. Never activate a grant on another display.
                if matches!(p.kind, Kind::Grant | Kind::PausedGrant)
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
                let before = self.input.authorized();
                if let Some(heartbeat) = self.input.receive(&p)? {
                    self.links.send(&heartbeat).await?;
                }
                if before != self.input.authorized() {
                    self.reset_lane();
                    self.epoch = if self.input.authorized() { nonce()? } else { 0 };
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
                self.reset_lane();
                self.epoch = 0;
                self.access()?;
                self.codec = None;
                self.view = view;
                self.ready = None;
                self.continuity.invalidate();
                self.emit(Event::Geometry(view))?;
            }
            Kind::Config => {
                let config = Config::decode(&p.body, self.view, self.flags).or_else(|why| {
                    if !self.pipeline {
                        return Err(why);
                    }
                    let Some(size) = self
                        .quality
                        .and_then(|q| crate::abr::legacy_motion_size(q.preset, self.view))
                    else {
                        return Err(why);
                    };
                    Config::decode(&p.body, size, self.flags)
                })?;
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

#[cfg(test)]
#[test]
fn stalled_worker_keeps_one_move_per_edge_and_never_fills_with_motion() {
    let (send, mut commands) = mpsc::channel(5);
    let viewer = Viewer {
        send,
        stop: watch::channel(None).0,
        inbox: Mutex::new(sync::sync_channel(1).1),
        motion: Mutex::new(None),
        admission: Arc::new(Admission::default()),
    };
    viewer.admission.epoch.store(7, SeqCst);
    viewer.admission.toggle.store(7, SeqCst);
    for _ in 0..10_000 {
        viewer.input(7, Gesture::Delta(0.25, -0.5, false)).unwrap();
    }
    viewer
        .input(
            7,
            Gesture::Actions(vec![Action::Change(Control::Button(1), true)]),
        )
        .unwrap();
    for x in 1..=10_000 {
        viewer
            .input(7, Gesture::Actions(vec![Action::Absolute(x, 100)]))
            .unwrap();
    }
    assert_eq!(
        viewer.input(7, Gesture::Delta(f64::NAN, 1., false)),
        Err(Error::Malformed)
    );
    viewer.input(7, Gesture::ReleaseHeld).unwrap();
    viewer.input(7, Gesture::Delta(1., 1., false)).unwrap();
    let mut pop = || match commands.try_recv().unwrap() {
        Command::Input(task) => task.take().unwrap(),
        _ => panic!("input expected"),
    };
    assert!(matches!(pop(), Some(Gesture::Delta(2500., -5000., false))));
    assert!(
        matches!(pop(), Some(Gesture::Actions(a)) if a == [Action::Change(Control::Button(1),true)])
    );
    assert!(matches!(pop(), Some(Gesture::Actions(a)) if a == [Action::Absolute(10_000,100)]));
    assert!(matches!(pop(), Some(Gesture::ReleaseHeld)));
    viewer.set_input_enabled(7, false).unwrap();
    assert!(pop().is_none());
    assert!(matches!(commands.try_recv(), Ok(Command::Mode(7, false))));
    assert_eq!(
        viewer.input(7, Gesture::Chord(vec![224])),
        Err(Error::ViewOnly)
    );
}

#[cfg(all(test, target_os = "macos"))]
mod swift_peer;
