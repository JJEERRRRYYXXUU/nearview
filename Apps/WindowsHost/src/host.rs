//! Attended host coordinator. The UI owns the vault. Each background result
//! is tied to the request, invitation, share or connection that produced it.
use crate::{
    control::{Authority, Mode, Scope, Sink},
    nonce,
    roster::{Roster, Viewer},
    route::{windows_ticket, Broadcast, Network, Route},
    screen::Monitor,
    stream::{self, Access, Link, Platform, Preview, Progress, Source},
};
use nearview_core::{
    input::Cutoff,
    p2p::{probe_relays, Destination, Key, Node, Pipes},
    pairing::{unix_time, Pin, ViewerKind},
    Error, Result,
};
use std::{
    sync::{mpsc, Arc, Mutex},
    time::{Duration, Instant},
};
use tokio::{
    runtime::Runtime,
    sync::{oneshot, watch},
    task::JoinHandle,
};
use zeroize::Zeroizing;

pub enum Pair {
    Generating,
    Code(Zeroizing<String>, u64),
    Review(Destination, ViewerKind),
    Confirming,
    Paired(String, Instant),
    Failure(&'static str),
}
struct Invitation {
    token: u64,
    task: JoinHandle<()>,
    approval: Option<oneshot::Sender<bool>>,
    node: Option<Arc<Node>>,
}
impl Drop for Invitation {
    fn drop(&mut self) {
        if let Some(node) = &self.node {
            node.stop_admission();
        }
        self.task.abort();
    }
}

enum Update {
    Screens(u64, Result<Vec<Monitor>>),
    Image(u64, Result<Preview>),
    Code(u64, Arc<Node>, Zeroizing<String>, u64),
    Candidate(u64, Destination, ViewerKind, oneshot::Sender<bool>),
    Paired(u64, Result<(Destination, ViewerKind)>),
    Bound(u64, Result<Arc<Node>>),
    Joined(u64, Arc<Pipes>),
    Left(u64, Result<()>),
    Probe(u64, String),
}
struct Share {
    generation: u64,
    node: Option<Arc<Node>>,
    viewer: Option<Arc<Pipes>>,
    task: JoinHandle<()>,
    selected: watch::Sender<u32>,
    _advert: Option<Broadcast>,
}
impl Drop for Share {
    fn drop(&mut self) {
        if let Some(node) = &self.node {
            node.stop_admission();
        }
        if self.viewer.is_some() {
            // A zero display is reserved for local Stop. The listener is
            // already disarmed. The stream gets a bounded chance to deliver
            // EndSharing before closing the authenticated QUIC connection.
            self.selected.send_replace(0);
        } else {
            self.task.abort();
        }
    }
}
pub struct Host {
    runtime: Runtime,
    platform: Arc<dyn Platform>,
    roster: Roster,
    input: Access,
    tx: mpsc::Sender<Update>,
    rx: mpsc::Receiver<Update>,
    pub monitors: Vec<Monitor>,
    pub selected: u32,
    pub preview: Option<Preview>,
    pub loading: bool,
    pub image_epoch: u64,
    pub switch: bool,
    pub audio: bool,
    pub nearby: bool,
    pub networks: Vec<Network>,
    pub network: Option<Network>,
    pub local: bool,
    pub custom: bool,
    pub relays: String,
    pub probe: String,
    probe_token: u64,
    invitation: Option<Invitation>,
    pub pair: Option<Pair>,
    share: Option<Share>,
    progress: watch::Sender<Progress>,
    pub notice: Option<&'static str>,
    pub image_error: bool,
    last_available: bool,
    availability_check: Instant,
}
impl Drop for Host {
    fn drop(&mut self) {
        self.stop();
        if let Ok(mut a) = self.input.lock() {
            a.retry_releases();
        }
    }
}
impl Host {
    pub fn new(
        roster: Roster,
        platform: Arc<dyn Platform>,
        sink: impl Sink + 'static,
    ) -> Result<Self> {
        let (tx, rx) = mpsc::channel();
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(3)
            .enable_all()
            .build()
            .map_err(|_| Error::State)?;
        let networks = Network::choices();
        let mut h = Self {
            runtime,
            platform,
            roster,
            input: Arc::new(Mutex::new(Authority::new(sink))),
            tx,
            rx,
            monitors: vec![],
            selected: 0,
            preview: None,
            loading: false,
            image_epoch: 0,
            switch: false,
            audio: false,
            nearby: false,
            network: networks.first().copied(),
            networks,
            local: false,
            custom: false,
            relays: String::new(),
            probe: String::new(),
            probe_token: 0,
            invitation: None,
            pair: None,
            share: None,
            progress: watch::channel(Progress::default()).0,
            notice: None,
            image_error: false,
            last_available: true,
            availability_check: Instant::now(),
        };
        h.refresh();
        Ok(h)
    }
    pub fn access(&self) -> Access {
        self.input.clone()
    }
    pub fn fingerprint(&self) -> Pin {
        self.roster.fingerprint()
    }
    pub fn viewers(&self) -> &[Viewer] {
        self.roster.viewers()
    }
    pub fn progress(&self) -> Progress {
        self.progress.borrow().clone()
    }
    pub fn active(&self) -> bool {
        self.share.is_some()
    }
    pub fn busy(&self) -> bool {
        self.share.as_ref().is_some_and(|s| s.node.is_none())
    }
    pub fn selected_monitor(&self) -> Option<&Monitor> {
        self.monitors.iter().find(|s| s.id == self.selected)
    }
    pub fn mode(&self) -> Mode {
        self.input.lock().map_or(Mode::Viewing, |a| a.mode())
    }
    pub fn pending(&self) -> bool {
        self.input.lock().map_or(true, |a| a.pending_releases() > 0)
    }
    pub fn can_start(&self) -> bool {
        !self.active()
            && self.pair.is_none()
            && !self.loading
            && self.last_available
            && !self.pending()
            && self.selected_monitor().is_some()
            && !self.viewers().is_empty()
            && self.route().is_ok()
    }
    fn route(&self) -> Result<Route> {
        if self.local {
            Ok(Route::Local(self.network.ok_or(Error::Endpoint)?))
        } else if self.custom {
            Route::custom(&self.relays)
        } else {
            Ok(Route::default())
        }
    }
    fn key(&self) -> Result<Key> {
        Key::load(&*self.roster.key().record())
    }

    pub fn refresh(&mut self) {
        if self.active() {
            return;
        }
        self.networks = Network::choices();
        if !self.network.is_some_and(|n| self.networks.contains(&n)) {
            self.network = self.networks.first().copied();
        }
        self.image_epoch += 1;
        self.loading = true;
        self.preview = None;
        self.image_error = false;
        let (token, platform, tx) = (self.image_epoch, self.platform.clone(), self.tx.clone());
        self.runtime.spawn_blocking(move || {
            let _ = tx.send(Update::Screens(token, platform.monitors()));
        });
    }
    pub fn select(&mut self, id: u32) {
        let Some(m) = self.monitors.iter().find(|m| m.id == id).cloned() else {
            return;
        };
        if let Some(share) = &self.share {
            if share.viewer.is_some() {
                self.revoke();
                share.selected.send_replace(id);
                return;
            }
        }
        self.selected = id;
        self.image_epoch += 1;
        self.preview = None;
        self.loading = !self.active();
        self.image_error = false;
        if self.active() {
            return;
        }
        let (token, platform, tx) = (self.image_epoch, self.platform.clone(), self.tx.clone());
        self.runtime.spawn_blocking(move || {
            let _ = tx.send(Update::Image(token, platform.preview(&m)));
        });
    }
    pub fn test_relays(&mut self) {
        if Route::custom(&self.relays).is_err() {
            self.probe = "Enter one HTTPS relay origin per line.".into();
            return;
        }
        self.probe_token += 1;
        let (token, tx) = (self.probe_token, self.tx.clone());
        let urls: Vec<_> = self
            .relays
            .lines()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned)
            .collect();
        self.probe = "Testing…".into();
        self.runtime.spawn(async move {
            let msg = match probe_relays(&urls).await {
                Ok(items) => format!(
                    "{} of {} relays reachable",
                    items.iter().filter(|p| p.reachable).count(),
                    items.len()
                ),
                Err(_) => "Relay test failed. Check the URLs and TLS.".into(),
            };
            let _ = tx.send(Update::Probe(token, msg));
        });
    }
    pub fn relays_changed(&mut self) {
        self.probe_token += 1;
        self.probe.clear();
    }
    pub fn open_pairing(&mut self) {
        self.cancel_pairing();
        self.revoke();
        self.pair = Some(Pair::Generating);
        if self.begin_pair().is_err() {
            self.pair = Some(Pair::Failure(
                "Check connection settings and try a new code.",
            ));
        }
    }
    fn begin_pair(&mut self) -> Result<()> {
        if self.busy() || !self.platform.available() {
            return Err(Error::State);
        }
        let (key, route, tx, token) = (self.key()?, self.route()?, self.tx.clone(), nonce()?);
        let parent = self.share.as_ref().and_then(|s| s.node.clone());
        let task = self.runtime.spawn(async move {
            let result = async {
                let node = route.pair(&key, parent).await?;
                let (code, expiry) = windows_ticket(&node).await?;
                tx.send(Update::Code(token, node.clone(), code, expiry))
                    .map_err(|_| Error::Stopped)?;
                let request = node.request().await?;
                let (peer, kind) = (request.peer().clone(), request.viewer_kind());
                let (send, receive) = oneshot::channel();
                tx.send(Update::Candidate(token, peer.clone(), kind, send))
                    .map_err(|_| Error::Stopped)?;
                let left = expiry.saturating_sub(unix_time()?);
                if tokio::time::timeout(Duration::from_secs(left), receive).await != Ok(Ok(true))
                    || !request.current()
                {
                    request.deny();
                    return Err(Error::Expired);
                }
                request.approve().await?;
                node.shutdown().await;
                Ok((peer, kind))
            }
            .await;
            let _ = tx.send(Update::Paired(token, result));
        });
        self.invitation = Some(Invitation {
            token,
            task,
            node: None,
            approval: None,
        });
        Ok(())
    }
    pub fn confirm(&mut self) {
        if let Some(a) = self.invitation.as_mut().and_then(|p| p.approval.take()) {
            if a.send(true).is_ok() {
                self.pair = Some(Pair::Confirming);
            }
        }
    }
    pub fn cancel_pairing(&mut self) {
        self.invitation.take();
        self.pair = None;
    }

    pub fn approve(&mut self, scope: Scope) {
        let bound = self.progress();
        let owner = self.share.as_ref().is_some_and(|s| {
            s.generation == scope.generation
                && s.viewer.as_ref().is_some_and(|io| {
                    io.authenticated_peer().fingerprint() == scope.peer
                        && self.roster.trusted(&io.authenticated_peer())
                })
        });
        if !owner
            || self.pair.is_some()
            || bound.ready != Some(scope)
            || !self.platform.available()
            || !self
                .input
                .lock()
                .is_ok_and(|mut a| a.approve_local(scope, Instant::now()).is_ok())
        {
            self.notice = Some("Control requires a current viewer and a visible local desktop.");
        }
    }
    pub fn mute_audio(&mut self) {
        self.audio = false;
        self.progress.send_modify(Progress::mute);
    }
    pub fn revoke(&self) {
        if let Ok(mut a) = self.input.lock() {
            a.revoke(Cutoff::Revoke);
        }
    }
    pub fn remove(&mut self, d: &Destination) {
        // Close the exact active channel before any file or network I/O.
        let connected = self
            .share
            .as_ref()
            .and_then(|s| s.viewer.as_ref())
            .is_some_and(|io| io.authenticated_peer().id() == d.id());
        if connected {
            self.revoke();
            if let Some(io) = self.share.as_ref().and_then(|s| s.viewer.as_ref()) {
                io.close();
            }
        }
        if self.roster.remove(d).is_err() {
            self.stop();
            self.notice = Some("Couldn’t save removal. Sharing stopped. Check local storage.");
            return;
        }
        let allowed = self.roster.allowed();
        if allowed.is_empty()
            || self
                .share
                .as_ref()
                .and_then(|s| s.node.as_ref())
                .is_some_and(|node| node.set_viewers(&allowed).is_err())
        {
            self.stop();
        }
    }
    pub fn start(&mut self) {
        if !self.can_start() || !self.platform.available() {
            return;
        }
        let (Ok(key), Ok(route), Ok(generation)) = (self.key(), self.route(), nonce()) else {
            self.notice = Some("Couldn’t open sharing. Check your network and try again.");
            return;
        };
        self.notice = None;
        let peers = self.roster.allowed();
        let tx = self.tx.clone();
        let task = self.runtime.spawn(async move {
            let _ = tx.send(Update::Bound(generation, route.arm(&key, &peers).await));
        });
        self.share = Some(Share {
            generation,
            node: None,
            viewer: None,
            task,
            selected: watch::channel(self.selected).0,
            _advert: None,
        });
    }
    pub fn stop(&mut self) {
        self.cancel_pairing();
        if let Ok(mut a) = self.input.lock() {
            a.detach(Cutoff::HostStop);
        }
        self.progress.send_modify(Progress::mute);
        self.share.take();
        self.progress = watch::channel(Progress::default()).0;
    }
    fn accept(&mut self) {
        let Some(share) = &mut self.share else { return };
        let Some(node) = share.node.clone() else {
            return;
        };
        let (tx, token) = (self.tx.clone(), share.generation);
        share.viewer = None;
        self.progress = watch::channel(Progress::default()).0;
        share.task = self.runtime.spawn(async move {
            let event = match node.accept().await {
                Ok(io) => Update::Joined(token, io),
                Err(e) => Update::Left(token, Err(e)),
            };
            let _ = tx.send(event);
        });
    }
    fn connected(&mut self, token: u64, io: Arc<Pipes>) {
        let peer = io.authenticated_peer();
        if !self.roster.trusted(&peer) {
            io.close();
            self.accept();
            return;
        }
        if self.roster.connected(&peer).is_err() {
            io.close();
            self.stop();
            self.notice = Some("Couldn’t save the viewer record. Sharing stopped.");
            return;
        }
        let Some(share) = &mut self.share else {
            io.close();
            return;
        };
        share.viewer = Some(io.clone());
        share.selected.send_replace(self.selected);
        let source = Source {
            platform: self.platform.clone(),
            monitors: self.monitors.clone(),
            selected: self.selected,
            switch: self.switch,
            audio: self.audio,
        };
        let link = Link {
            generation: token,
            io,
            source,
            input: self.input.clone(),
            progress: self.progress.clone(),
            select: share.selected.subscribe(),
        };
        let tx = self.tx.clone();
        share.task = self.runtime.spawn(async move {
            let result = stream::run(link).await;
            let _ = tx.send(Update::Left(token, result));
        });
    }

    fn handle(&mut self, update: Update) {
        let sharing = self.share.as_ref().map(|s| s.generation);
        let pending = self.invitation.as_ref().map(|p| p.token);
        match update {
            Update::Screens(id, result) if id == self.image_epoch => {
                self.monitors = result.unwrap_or_default();
                if let Some(monitor) = self
                    .selected_monitor()
                    .or_else(|| self.monitors.iter().find(|m| m.primary))
                {
                    self.select(monitor.id)
                } else {
                    self.loading = false;
                    self.image_error = true;
                }
            }
            Update::Image(id, result) if id == self.image_epoch => {
                self.preview = result.ok();
                self.loading = false;
                self.image_error = self.preview.is_none();
            }
            Update::Code(token, node, code, expires) if pending == Some(token) => {
                if let Some(invitation) = &mut self.invitation {
                    invitation.node = Some(node);
                }
                self.pair = Some(Pair::Code(code, expires));
            }
            Update::Candidate(token, peer, kind, confirm) if pending == Some(token) => {
                if !self.roster.can_pair(&peer) {
                    self.cancel_pairing();
                    self.pair = Some(Pair::Failure(
                        "Remove an unused viewer before adding another.",
                    ));
                    return;
                }
                if let Some(invitation) = &mut self.invitation {
                    invitation.approval = Some(confirm);
                }
                self.pair = Some(Pair::Review(peer, kind));
            }
            Update::Paired(token, result) if pending == Some(token) => {
                self.invitation.take();
                self.pair = Some(match result {
                    Ok((peer, kind)) => {
                        if self.roster.paired(peer.clone(), kind).is_err() {
                            Pair::Failure("Couldn’t save the device. Check storage and pair again.")
                        } else {
                            if let Some(node) = self.share.as_ref().and_then(|s| s.node.as_ref()) {
                                if node.set_viewers(&self.roster.allowed()).is_err() {
                                    self.stop();
                                    self.notice = Some("Viewer saved. Restart sharing to connect.");
                                }
                            }
                            let name = self
                                .viewers()
                                .iter()
                                .find(|v| v.peer.id() == peer.id())
                                .map(|v| v.name())
                                .unwrap_or_default();
                            Pair::Paired(name, Instant::now())
                        }
                    }
                    Err(Error::Transport) if matches!(self.pair, Some(Pair::Generating)) => {
                        Pair::Failure("Couldn’t open the pairing listener. Check the selected network and local UDP port.")
                    }
                    Err(Error::Expired) => {
                        Pair::Failure("Code expired. Generate a new one and scan again.")
                    }
                    Err(_) => Pair::Failure(
                        "Couldn’t reach the viewer. Check your network and try a new code.",
                    ),
                });
            }
            Update::Bound(token, result) if sharing == Some(token) => {
                let Ok(node) = result else {
                    self.stop();
                    self.notice = Some("Couldn’t start. Check the network and local port.");
                    return;
                };
                if node.set_viewers(&self.roster.allowed()).is_err() || self.viewers().is_empty() {
                    self.stop();
                    return;
                }
                if let Some(share) = &mut self.share {
                    share.node = Some(node);
                    if self.nearby {
                        share._advert = self.network.and_then(|n| Broadcast::start(n).ok());
                        if share._advert.is_none() {
                            self.notice = Some("Sharing is on. Nearby discovery is unavailable.");
                        }
                    }
                }
                self.accept();
            }
            Update::Joined(token, io) if sharing == Some(token) => self.connected(token, io),
            Update::Left(token, result) if sharing == Some(token) => {
                let had_viewer = self.share.as_ref().is_some_and(|s| s.viewer.is_some());
                if let Ok(mut a) = self.input.lock() {
                    a.detach(Cutoff::Disconnect);
                }
                if !had_viewer || matches!(result, Err(Error::Media | Error::ViewOnly)) {
                    self.stop();
                    self.notice =
                        Some("Sharing stopped. Check the desktop, display and media support.");
                    self.refresh();
                } else {
                    self.accept();
                }
            }
            Update::Probe(id, msg) if id == self.probe_token => self.probe = msg,
            _ => {}
        }
    }
    pub fn update(&mut self) {
        while let Ok(e) = self.rx.try_recv() {
            self.handle(e);
        }
        if let Some(current) = self.progress().display {
            if self.selected != current {
                self.selected = current;
                self.preview = None;
                self.image_epoch += 1;
            }
        }
        if matches!(&self.pair,Some(Pair::Paired(_,at)) if at.elapsed()>=Duration::from_millis(1400))
        {
            self.cancel_pairing();
        }
        if self.availability_check.elapsed() >= Duration::from_millis(120) {
            self.availability_check = Instant::now();
            let available = self.platform.available();
            if let Ok(mut a) = self.input.lock() {
                a.retry_releases();
            }
            if !available && self.last_available {
                self.stop();
                self.image_epoch += 1;
                self.preview = None;
                self.loading = false;
                self.notice =
                    Some("Desktop locked or unavailable. Start a new share when you return.");
            } else if available && !self.last_available {
                self.refresh();
            }
            self.last_available = available;
        }
    }
}
