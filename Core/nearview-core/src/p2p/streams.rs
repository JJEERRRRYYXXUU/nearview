//! One identity-pinned QUIC connection, independent bidirectional streams.
//! Only the viewer opens streams, in lane order. A single final acknowledgement
//! means an unpaired viewer cannot mistake a TLS handshake for admission.
use super::*;
use crate::{
    abr::{Budget, PathEstimator},
    wire::{Header, Kind, Packet, Sender, HEADER},
};
use std::sync::Mutex;
use tokio::sync::Mutex as AsyncMutex;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
#[repr(u8)]
pub enum Lane {
    Primary,
    Control,
    Audio,
    Clipboard,
}
const ORDER: [Lane; 4] = [Lane::Primary, Lane::Control, Lane::Audio, Lane::Clipboard];
impl TryFrom<u8> for Lane {
    type Error = Error;
    fn try_from(n: u8) -> Result<Self> {
        ORDER.get(usize::from(n)).copied().ok_or(Error::Unsupported)
    }
}
impl Lane {
    pub fn for_kind(kind: Kind) -> Self {
        match kind {
            Kind::TextConsent | Kind::TextPayload => Self::Clipboard,
            Kind::AudioJoin | Kind::Opus => Self::Audio,
            Kind::FeedbackJoin => Self::Control,
            k if k.feedback() => Self::Control,
            _ => Self::Primary,
        }
    }
    fn priority(self) -> i32 {
        match self {
            Self::Control => 4,
            Self::Audio => 3,
            Self::Primary => 1,
            Self::Clipboard => 0,
        }
    }
    fn validate(self, server: bool, bytes: &[u8]) -> Result<Header> {
        let h = Header::parse(bytes.get(..HEADER).ok_or(Error::Malformed)?)?;
        if !h
            .kind
            .from(if server { Sender::Host } else { Sender::Viewer })
            || Self::for_kind(h.kind) != self
        {
            return Err(Error::State);
        }
        Ok(h)
    }
}

struct Duplex {
    tx: AsyncMutex<SendStream>,
    rx: AsyncMutex<RecvStream>,
}
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum PathKind {
    Lan,
    Direct,
    Relay,
    CustomRelay,
}
#[derive(Clone, Copy, Debug)]
pub struct PathSample {
    pub kind: PathKind,
    pub rtt_ms: f64,
    pub minimum_ms: f64,
    pub queue_ms: f64,
    pub loss: f64,
}
/// ABR runs on the video sender. Never let a single small cursor/heartbeat
/// packet become a 100% loss sample on an otherwise quiet interval. Counters
/// are QUIC payload bytes (ACK-only traffic excluded), not packet counts.
fn media_loss(sent: u64, lost: u64, video: bool) -> f64 {
    if !video {
        return 0.;
    }
    let floor = 32 * u64::from(crate::abr::PAYLOAD);
    (lost as f64 / sent.max(floor) as f64).min(1.)
}

struct Tracker {
    kind: PathKind,
    active: iroh::endpoint::PathId,
    path: PathEstimator,
    start: Instant,
    previous: Instant,
    sent: u64,
    lost: u64,
    loss: f64,
}

/// Bound writers *before* they await a stream mutex, including cancelled
/// writes. Control, audio and pointer traffic never take a video permit.
struct VideoQueue(tokio::sync::Semaphore);
impl VideoQueue {
    fn new() -> Self {
        Self(tokio::sync::Semaphore::new(2))
    }
    fn admit(&self, kind: Kind) -> Result<Option<tokio::sync::SemaphorePermit<'_>>> {
        if matches!(kind, Kind::Picture | Kind::TimedPicture) {
            Ok(Some(self.0.try_acquire().map_err(|_| Error::State)?))
        } else {
            Ok(None)
        }
    }
}
#[test]
fn video_writer_never_blocks_controls_or_retains_a_third_frame() {
    let q = VideoQueue::new();
    let a = q.admit(Kind::TimedPicture).unwrap();
    let _b = q.admit(Kind::Picture).unwrap();
    assert!(q.admit(Kind::Picture).is_err());
    for kind in [
        Kind::Input,
        Kind::Motion,
        Kind::ViewerInput,
        Kind::Opus,
        Kind::Revoke,
    ] {
        assert!(q.admit(kind).unwrap().is_none());
    }
    drop(a);
    assert!(q.admit(Kind::Picture).unwrap().is_some());
}

pub struct Pipes {
    video: VideoQueue,
    _node: Arc<Node>,
    c: Connection,
    server: bool,
    lanes: [Duplex; 4],
    tracker: Mutex<Option<Tracker>>,
    video_sent: AtomicBool,
    newest: Mutex<crate::pipeline::Newest>,
}
impl Pipes {
    pub fn authenticated_peer(&self) -> super::Destination {
        super::Destination::pin_only(self.c.remote_id())
    }
    pub(super) async fn open(node: Arc<Node>, c: Connection, server: bool) -> Result<Arc<Self>> {
        let mut lanes = Vec::with_capacity(ORDER.len());
        for lane in ORDER {
            let (mut tx, mut rx) = if server {
                c.accept_bi().await
            } else {
                c.open_bi().await
            }
            .map_err(|_| Error::Transport)?;
            let hello = [b'N', b'V', 3, lane as u8];
            if server {
                let mut buf = [0; 4];
                rx.read_exact(&mut buf)
                    .await
                    .map_err(|_| Error::Transport)?;
                if buf != hello {
                    return Err(Error::Malformed);
                }
            } else {
                tx.write_all(&hello).await.map_err(|_| Error::Transport)?;
            }
            tx.set_priority(lane.priority())
                .map_err(|_| Error::Transport)?;
            if lane == Lane::Clipboard {
                if server {
                    tx.write_all(&[3]).await.map_err(|_| Error::Transport)?;
                } else {
                    let mut ack = [0];
                    rx.read_exact(&mut ack).await.map_err(|_| Error::Trust)?;
                    if ack != [3] {
                        return Err(Error::Trust);
                    }
                }
            }
            lanes.push(Duplex {
                tx: AsyncMutex::new(tx),
                rx: AsyncMutex::new(rx),
            });
        }
        Ok(Arc::new(Self {
            _node: node,
            c,
            server,
            lanes: lanes.try_into().map_err(|_| Error::State)?,
            tracker: Mutex::new(None),
            video_sent: AtomicBool::new(false),
            newest: Mutex::default(),
            video: VideoQueue::new(),
        }))
    }
    pub async fn finish(&self, lane: Lane) -> Result<()> {
        let mut tx = self.lanes[lane as usize].tx.lock().await;
        tx.finish().map_err(|_| Error::Transport)?;
        tx.stopped().await.map_err(|_| Error::Transport)?;
        Ok(())
    }
    #[cfg(all(test, target_os = "macos"))]
    pub(super) fn carries(&self, url: &RelayUrl) -> bool {
        self.c.paths().iter().any(|path| {
            path.is_selected()
                && matches!(
            path.remote_addr(), iroh::TransportAddr::Relay(selected) if selected == url)
        })
    }

    pub fn pointer_supported(&self) -> bool {
        self.c
            .max_datagram_size()
            .is_some_and(|n| n >= crate::pipeline::MOVE_BYTES)
    }
    /// This path never waits on a lane mutex or a writable stream. iroh
    /// discards the oldest queued datagram under pressure.
    pub fn send_pointer(&self, data: &[u8]) -> bool {
        !self.server
            && self.pointer_supported()
            && crate::pipeline::Movement::decode(data).is_ok()
            && self.c.send_datagram(data.to_vec().into()).is_ok()
    }
    pub async fn read_pointer(&self) -> Result<Vec<u8>> {
        if !self.server {
            return Err(Error::State);
        }
        loop {
            let bytes = self.c.read_datagram().await.map_err(|_| Error::Transport)?;
            if self.newest.lock().map_err(|_| Error::State)?.accept(&bytes) {
                return Ok(bytes.to_vec());
            }
        }
    }
    pub fn close(&self) {
        self.c.close(0u32.into(), b"")
    }
    pub async fn send(&self, packet: &Packet) -> Result<()> {
        self.write(Lane::for_kind(packet.kind), &packet.encode()?, 0)
            .await
    }
    pub async fn write(&self, lane: Lane, bytes: &[u8], kbps: u32) -> Result<()> {
        let h = lane.validate(self.server, bytes)?;
        let _permit = self.video.admit(h.kind)?;
        if bytes.len() != HEADER + h.length {
            return Err(Error::Malformed);
        }
        let mut tx = self.lanes[lane as usize].tx.lock().await;
        if matches!(h.kind, Kind::Picture | Kind::TimedPicture) {
            self.video_sent.store(true, SeqCst);
        }
        if kbps == 0 || !matches!(h.kind, Kind::Picture | Kind::TimedPicture) {
            return tx.write_all(bytes).await.map_err(|_| Error::Transport);
        }
        let budget = Budget::new(kbps);
        let mut next = Instant::now();
        for chunk in bytes.chunks(budget.quantum() as usize) {
            if next > Instant::now() {
                tokio::time::sleep_until(next).await
            }
            // Timer rounding must not add a millisecond to *every* quantum.
            // Carry at most half an interval of lateness. A stalled writer
            // cannot repay a long delay by bursting a whole picture at once.
            let interval = Duration::from_nanos(budget.duration_ns(chunk.len() as u32));
            next = (next + interval).max(Instant::now() + interval / 2);
            tx.write_all(chunk).await.map_err(|_| Error::Transport)?;
        }
        Ok(())
    }
    pub async fn read(&self, lane: Lane) -> Result<Vec<u8>> {
        let mut rx = self.lanes[lane as usize].rx.lock().await;
        let mut buf = vec![0; HEADER];
        rx.read_exact(&mut buf)
            .await
            .map_err(|_| Error::Transport)?;
        let h = lane.validate(!self.server, &buf)?;
        buf.resize(HEADER + h.length, 0);
        rx.read_exact(&mut buf[HEADER..])
            .await
            .map_err(|_| Error::Transport)?;
        Ok(buf)
    }
    pub async fn receive(&self, lane: Lane) -> Result<Packet> {
        Packet::decode(&self.read(lane).await?)
    }

    /// Sample the currently selected path. Never export addresses. Discard
    /// the old delay floor and packet counters on each path migration.
    pub fn sample(&self) -> Option<PathSample> {
        let paths = self.c.paths();
        let p = paths.iter().find(|p| p.is_selected())?;
        let kind = match p.remote_addr() {
            iroh::TransportAddr::Ip(s) if is_lan(s.ip()) => PathKind::Lan,
            iroh::TransportAddr::Ip(_) => PathKind::Direct,
            iroh::TransportAddr::Relay(_) if matches!(self._node.policy, Policy::Custom(_)) => {
                PathKind::CustomRelay
            }
            iroh::TransportAddr::Relay(_) => PathKind::Relay,
            _ => return None,
        };
        let stats = p.stats();
        let now = Instant::now();
        let mut tracker = self.tracker.lock().ok()?;
        if tracker
            .as_ref()
            .is_none_or(|t| t.active != p.id() || t.kind != kind)
        {
            *tracker = Some(Tracker {
                kind,
                active: p.id(),
                path: PathEstimator::new(kind != PathKind::Lan, false),
                start: now,
                previous: now,
                sent: stats.sent_bytes,
                lost: stats.lost_bytes,
                loss: 0.,
            });
        }
        let t = tracker.as_mut()?;
        let elapsed = now.duration_since(t.start).as_nanos() as u64;
        if t.path.latest == 0. || now.duration_since(t.previous) >= Duration::from_millis(100) {
            // Retain the initial path snapshot and viewer telemetry. Subsequent
            // host samples require video activity: control-only RTT cannot
            // move the video floor or feed the delay estimator.
            let video = self.video_sent.swap(false, SeqCst);
            if !self.server || video || t.path.latest == 0. {
                t.path.record(stats.rtt.as_secs_f64() * 1000., elapsed);
            }
            let sent = stats.sent_bytes.saturating_sub(t.sent);
            let lost = stats.lost_bytes.saturating_sub(t.lost);
            t.loss = media_loss(sent, lost, video || !self.server);
            t.sent = stats.sent_bytes;
            t.lost = stats.lost_bytes;
            t.previous = now;
        }
        if t.path.latest <= 0. || t.path.minimum <= 0. {
            return None;
        }
        Some(PathSample {
            kind,
            rtt_ms: t.path.latest,
            minimum_ms: t.path.minimum,
            queue_ms: t.path.queue_delay(),
            loss: t.loss,
        })
    }
}
impl Drop for Pipes {
    fn drop(&mut self) {
        self.close()
    }
}

#[test]
fn video_feedback_weights_media_bytes_and_rejects_control_only_loss() {
    let mut abr = crate::abr::PathController::new(7, true, 60, false);
    for tick in 0..60 {
        let now = tick * 100_000_000;
        abr.sample(50., now, true);
        assert_eq!(media_loss(120, 120, false), 0.);
        abr.pressure(
            crate::abr::Feedback {
                rtt_ms: 50.,
                loss: media_loss(90_000, 100, true),
                ..Default::default()
            },
            now,
        );
        assert_eq!(abr.kbps(), 7000);
    }
    abr.pressure(
        crate::abr::Feedback {
            rtt_ms: 50.,
            loss: media_loss(90_000, 9_000, true),
            ..Default::default()
        },
        6_000_000_000,
    );
    assert!(abr.kbps() < 7000);
}
