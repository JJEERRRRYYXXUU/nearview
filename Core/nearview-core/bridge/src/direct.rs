//! All network waits run on background callers. The runtime outlives the
//! individual sessions so dropping a viewer never kills an armed accept loop.
use super::{Options, Peer, Session, Viewer, ViewerError};
use nearview_core::p2p::{
    Destination, Invite, Key, Lane, Node, PathKind, PathSample, Pipes, Policy, Request, Role, PORT,
};
use nearview_core::pairing::ViewerKind;
use std::sync::{Arc, Mutex, OnceLock};
use tokio::runtime::{Builder, Runtime};

fn runtime() -> Result<&'static Runtime, ViewerError> {
    static RUNTIME: OnceLock<Option<Runtime>> = OnceLock::new();
    RUNTIME
        .get_or_init(|| {
            Builder::new_multi_thread()
                .thread_name("nearview-peer")
                .worker_threads(3)
                .enable_all()
                .build()
                .ok()
        })
        .as_ref()
        .ok_or(ViewerError::Offline)
}

#[derive(uniffi::Enum)]
pub enum PeerRoute {
    Lan,
    Direct,
    Relay,
    CustomRelay,
}

#[derive(uniffi::Record)]
pub struct PeerPath {
    pub route: PeerRoute,
    pub rtt_ms: f64,
    pub minimum_ms: f64,
    pub queue_ms: f64,
    pub loss: f64,
}
impl From<PathSample> for PeerPath {
    fn from(m: PathSample) -> Self {
        Self {
            route: match m.kind {
                PathKind::Lan => PeerRoute::Lan,
                PathKind::Direct => PeerRoute::Direct,
                PathKind::Relay => PeerRoute::Relay,
                PathKind::CustomRelay => PeerRoute::CustomRelay,
            },
            rtt_ms: m.rtt_ms,
            minimum_ms: m.minimum_ms,
            queue_ms: m.queue_ms,
            loss: m.loss,
        }
    }
}

fn record(d: &Destination) -> Peer {
    Peer {
        address: d.saved(),
        port: PORT,
        fingerprint: d.fingerprint().display(),
    }
}

#[derive(uniffi::Record)]
pub struct PeerPreview {
    pub host_platform: String,
    pub fingerprint: String,
    pub expires: u64,
    pub lan: bool,
    pub relay: bool,
    pub custom_relays: Vec<String>,
}
impl From<&Invite> for PeerPreview {
    fn from(t: &Invite) -> Self {
        Self {
            fingerprint: t.target().fingerprint().display(),
            host_platform: t
                .host_platform
                .unwrap_or(nearview_core::pairing::HostPlatform::Macos)
                .name()
                .to_owned(),
            expires: t.expires(),
            lan: t.target().has_lan(),
            relay: t.target().has_relay(),
            custom_relays: t.target().custom_relays(),
        }
    }
}

#[uniffi::export]
pub fn peer_preview(code: String) -> Result<PeerPreview, ViewerError> {
    Ok(PeerPreview::from(&Invite::parse(&code)?))
}
/// Time-controlled decoder for cross-language fixtures. Enrollment always
/// checks the real clock again, on both devices.
#[uniffi::export]
pub fn peer_preview_at(code: String, now: u64) -> Result<PeerPreview, ViewerError> {
    Ok(PeerPreview::from(&Invite::parse_at(&code, now)?))
}

#[uniffi::export]
pub fn peer_target(saved: String) -> Result<Peer, ViewerError> {
    Ok(record(&Destination::restore(&saved)?))
}
#[uniffi::export]
pub fn valid_peer_policy(value: String) -> bool {
    Policy::parse(&value).is_ok()
}

#[derive(uniffi::Record)]
pub struct RelayProbe {
    pub reachable: bool,
    pub rtt_ms: Option<u32>,
}
#[uniffi::export]
pub fn probe_relays(urls: Vec<String>) -> Result<Vec<RelayProbe>, ViewerError> {
    Ok(runtime()?
        .block_on(nearview_core::p2p::probe_relays(&urls))?
        .into_iter()
        .map(|p| RelayProbe {
            reachable: p.reachable,
            rtt_ms: p.rtt_ms,
        })
        .collect())
}

#[derive(uniffi::Object)]
pub struct PeerKey {
    inner: Key,
}
#[uniffi::export]
impl PeerKey {
    #[uniffi::constructor]
    pub fn generate() -> Arc<Self> {
        Arc::new(Self {
            inner: Key::generate(),
        })
    }
    #[uniffi::constructor]
    pub fn restore(mut seed: Vec<u8>) -> Result<Arc<Self>, ViewerError> {
        let inner = Key::load(&seed);
        seed.fill(0);
        Ok(Arc::new(Self { inner: inner? }))
    }
    /// Seal immediately. Platform stores must never sync or back up this seed.
    pub fn record_for_keystore(&self) -> Vec<u8> {
        self.inner.record().to_vec()
    }
    pub fn fingerprint(&self) -> String {
        self.inner.fingerprint().display()
    }
    pub fn viewer(&self, policy: String) -> Result<Arc<PeerNode>, ViewerError> {
        self.bind(policy, Role::Viewer, 0)
    }
    pub fn enrollment(&self, policy: String) -> Result<Arc<PeerNode>, ViewerError> {
        self.bind(policy, Role::Enrollment, PORT)
    }
    pub fn local_host(
        &self,
        allowed: String,
        address: String,
        prefix: u8,
    ) -> Result<Arc<PeerNode>, ViewerError> {
        let peer = Destination::restore(&allowed)?;
        let inner = runtime()?.block_on(Node::local_host(&self.inner, peer, &address, prefix))?;
        Ok(Arc::new(PeerNode { inner }))
    }
    pub fn host(&self, policy: String, allowed: String) -> Result<Arc<PeerNode>, ViewerError> {
        self.bind(policy, Role::Host(Destination::restore(&allowed)?), PORT)
    }
}
impl PeerKey {
    fn bind(&self, policy: String, role: Role, port: u16) -> Result<Arc<PeerNode>, ViewerError> {
        let inner =
            runtime()?.block_on(Node::bind(&self.inner, Policy::parse(&policy)?, role, port))?;
        Ok(Arc::new(PeerNode { inner }))
    }
}

#[derive(uniffi::Object)]
pub struct PeerNode {
    inner: Arc<Node>,
}
#[uniffi::export]
impl PeerNode {
    pub fn set_viewers(&self, records: Vec<String>) -> Result<(), ViewerError> {
        let viewers = records
            .iter()
            .map(|v| Destination::restore(v))
            .collect::<Result<Vec<_>, _>>()?;
        Ok(self.inner.set_viewers(&viewers)?)
    }
    pub fn live_enrollment(&self) -> Result<Arc<PeerNode>, ViewerError> {
        Ok(Arc::new(PeerNode {
            inner: self.inner.live_enrollment()?,
        }))
    }
    pub fn issue(&self) -> Result<String, ViewerError> {
        Ok(runtime()?.block_on(self.inner.issue())?.to_string())
    }
    pub fn request(&self) -> Result<Arc<PeerRequest>, ViewerError> {
        let pending = runtime()?.block_on(self.inner.request())?;
        let peer = pending.peer().clone();
        Ok(Arc::new(PeerRequest {
            kind: pending.viewer_kind(),
            pending: Mutex::new(Some(pending)),
            peer,
        }))
    }
    pub fn enroll(&self, code: String, confirmed: String) -> Result<Peer, ViewerError> {
        self.enroll_device(code, confirmed, String::new())
    }
    pub fn enroll_device(
        &self,
        code: String,
        confirmed: String,
        kind: String,
    ) -> Result<Peer, ViewerError> {
        let ticket = Invite::parse(&code)?;
        Ok(record(&runtime()?.block_on(self.inner.enroll_device(
            &ticket,
            confirmed.parse()?,
            ViewerKind::named(&kind),
        ))?))
    }
    pub fn accept(&self) -> Result<Arc<PeerConnection>, ViewerError> {
        Ok(Arc::new(PeerConnection {
            io: runtime()?.block_on(self.inner.accept())?,
        }))
    }
    pub fn dial(&self, saved: String) -> Result<Arc<PeerConnection>, ViewerError> {
        let dest = Destination::restore(&saved)?;
        Ok(Arc::new(PeerConnection {
            io: runtime()?.block_on(self.inner.dial(&dest))?,
        }))
    }
    /// Native MediaCodec viewer. All grants and media state remain in Rust.
    pub fn connect(
        &self,
        peer: Peer,
        hevc: bool,
        audio: bool,
        returning: Option<u64>,
    ) -> Result<Arc<Session>, ViewerError> {
        let options = Options {
            address: peer.address,
            port: peer.port,
            peer: peer.fingerprint.parse()?,
            hevc,
            audio,
            returning,
        };
        Ok(Arc::new(Session {
            inner: Viewer::connect_direct(self.inner.clone(), options)?,
        }))
    }
    pub fn notify_network_change(&self) {
        if let Ok(rt) = runtime() {
            let node = self.inner.clone();
            rt.spawn(async move {
                node.notify_network_change().await;
            });
        }
    }
    pub fn stop_admission(&self) {
        self.inner.stop_admission()
    }
    /// Off the UI thread this also provides an ordering barrier before
    /// rebinding the host's stable UDP port.
    pub fn shutdown(&self) {
        self.inner.stop_admission();
        if let Ok(rt) = runtime() {
            rt.block_on(self.inner.shutdown());
        }
    }
}
#[derive(uniffi::Object)]
pub struct PeerRequest {
    kind: ViewerKind,
    pending: Mutex<Option<Request>>,
    peer: Destination,
}
impl PeerRequest {
    fn take(&self) -> Result<Request, ViewerError> {
        self.pending
            .lock()
            .map_err(|_| ViewerError::Ended)?
            .take()
            .ok_or(ViewerError::Expired)
    }
}
#[uniffi::export]
impl PeerRequest {
    pub fn viewer_kind(&self) -> String {
        self.kind.name().to_owned()
    }
    pub fn peer(&self) -> Peer {
        record(&self.peer)
    }
    pub fn current(&self) -> bool {
        self.pending
            .lock()
            .is_ok_and(|p| p.as_ref().is_some_and(Request::current))
    }
    pub fn approve(&self) -> Result<(), ViewerError> {
        Ok(runtime()?.block_on(self.take()?.approve())?)
    }
    pub fn deny(&self) {
        if let Ok(r) = self.take() {
            r.deny()
        }
    }
}

#[derive(uniffi::Object)]
pub struct PeerConnection {
    io: Arc<Pipes>,
}
#[uniffi::export]
impl PeerConnection {
    pub fn authenticated_peer(&self) -> Peer {
        record(&self.io.authenticated_peer())
    }
    pub fn pointer_supported(&self) -> bool {
        self.io.pointer_supported()
    }
    pub fn send_pointer(&self, data: Vec<u8>) -> bool {
        self.io.send_pointer(&data)
    }
    pub fn read_pointer(&self) -> Result<Vec<u8>, ViewerError> {
        Ok(runtime()?.block_on(self.io.read_pointer())?)
    }
    pub fn read_packet(&self, lane: u8) -> Result<Vec<u8>, ViewerError> {
        Ok(runtime()?.block_on(self.io.read(Lane::try_from(lane)?))?)
    }
    pub fn write_packet(&self, lane: u8, data: Vec<u8>, kbps: u32) -> Result<(), ViewerError> {
        Ok(runtime()?.block_on(self.io.write(Lane::try_from(lane)?, &data, kbps))?)
    }
    pub fn finish_lane(&self, lane: u8) -> Result<(), ViewerError> {
        Ok(runtime()?.block_on(self.io.finish(Lane::try_from(lane)?))?)
    }
    pub fn path(&self) -> Option<PeerPath> {
        self.io.sample().map(Into::into)
    }
    pub fn disconnect(&self) {
        self.io.close()
    }
}
