//! Each reader owns a whole frame until it has been validated. Never cancel a
//! read_exact halfway through a header to send a heartbeat.
use super::Options;
use crate::{
    nonce,
    p2p::{Destination, Lane, Node, PathKind, PathSample, Pipes},
    transport::{self, Identity, Route, Stream},
    wire::{capability as cap, Channel, Geometry, Kind, Packet, Reader, Revision},
    Error, Result,
};
use std::{sync::Arc, time::Duration};
use tokio::{sync::mpsc, task::JoinHandle, time::timeout};

pub(super) struct Joined {
    pub overlay: bool,
    pub id: u64,
    pub view: Geometry,
    pub sharing: Option<u64>,
    pub flags: u16,
    pub links: Links,
}

async fn feedback(route: Route, identity: &Identity, options: &Options, id: u64) -> Result<Stream> {
    let mut link = Stream::session(route, identity, options.peer, &[Revision::V2]).await?;
    let join = Packet::new(Kind::FeedbackJoin, id, 1, [])?;
    transport::write(&mut link.tx, &join).await?;
    if transport::read(&mut link.rx, Channel::Feedback, true, id).await? != join {
        return Err(Error::State);
    }
    Ok(link)
}

pub(super) async fn connect(
    identity: Arc<Identity>,
    options: &Options,
    route: Option<Route>,
) -> Result<Joined> {
    let route = match route {
        Some(route) => route,
        None => Route::resolve(&options.address, options.port).await?,
    };
    let id = nonce()?;
    let mut primary = Stream::session(
        route,
        &identity,
        options.peer,
        &[Revision::V2, Revision::V1],
    )
    .await?;
    let revision = Revision::from_alpn(&primary.protocol)?;
    let offered = revision.offer(options.offered(route.overlay));
    if options.returning.is_some() && offered & cap::SESSION == 0 {
        return Err(Error::Stopped);
    }
    transport::write(
        &mut primary.tx,
        &Packet::new(Kind::Hello, id, 1, offered.to_be_bytes())?,
    )
    .await?;
    let mut first = transport::read(&mut primary.rx, Channel::Primary, false, id).await?;
    let mut sharing = None;
    if first.kind == Kind::Sharing {
        if offered & cap::SESSION == 0 {
            return Err(Error::Unsupported);
        }
        let generation = Reader(&first.body).id()?;
        if options.returning.is_some_and(|g| g != generation) {
            return Err(Error::Stopped);
        }
        transport::write(&mut primary.tx, &first).await?;
        sharing = Some(generation);
        first = transport::read(&mut primary.rx, Channel::Primary, false, id).await?;
    }
    if (options.returning.is_some() && options.returning != sharing) || first.kind == Kind::Close {
        return Err(Error::Stopped);
    }
    let (view, flags) = revision.parse_reply(&first, offered)?;
    if sharing.is_some() && flags & cap::SESSION == 0 {
        return Err(Error::Unsupported);
    }
    let separate = flags & cap::FEEDBACK != 0;
    let control = if separate {
        Some(
            timeout(
                Duration::from_secs(4),
                feedback(route, &identity, options, id),
            )
            .await
            .map_err(|_| Error::Timeout)??,
        )
    } else {
        None
    };
    let (video, main_in) = ChannelIo::spawn(primary, Channel::Primary, separate, id);
    let (feedback, feedback_in) = match control {
        Some(control) => {
            let (io, rx) = ChannelIo::spawn(control, Channel::Feedback, true, id);
            (Some(io), Some(rx))
        }
        None => (None, None),
    };
    // Joining optional audio must not hold up probes or the first frame.
    let audio = if flags & cap::AUDIO != 0 {
        Some(Audio::spawn(route, identity, options.peer, id))
    } else {
        None
    };
    let links = Links {
        backend: Backend::Private(Box::new(Private {
            video,
            feedback,
            route,
        })),
        main_in,
        feedback_in,
        audio,
    };
    Ok(Joined {
        overlay: route.overlay,
        id,
        view,
        sharing,
        flags,
        links,
    })
}

type Inbox = mpsc::Receiver<Result<Packet>>;

struct ChannelIo {
    _endpoint: quinn::Endpoint,
    conn: quinn::Connection,
    tx: quinn::SendStream,
    reader: JoinHandle<()>,
}
impl ChannelIo {
    fn spawn(s: Stream, channel: Channel, separate: bool, session: u64) -> (Self, Inbox) {
        let Stream {
            endpoint,
            conn,
            tx,
            mut rx,
            ..
        } = s;
        let (events, inbox) = mpsc::channel(if channel == Channel::Primary { 3 } else { 16 });
        let reader = tokio::spawn(async move {
            loop {
                let result = transport::read(&mut rx, channel, separate, session).await;
                let failed = result.is_err();
                if events.send(result).await.is_err() || failed {
                    break;
                }
            }
        });
        (
            Self {
                _endpoint: endpoint,
                conn,
                tx,
                reader,
            },
            inbox,
        )
    }
}
impl Drop for ChannelIo {
    fn drop(&mut self) {
        self.reader.abort();
        self.conn.close(0u32.into(), b"");
    }
}

pub(super) struct Audio {
    reader: JoinHandle<()>,
    pub inbox: Inbox,
}
impl Audio {
    fn spawn(route: Route, identity: Arc<Identity>, pin: crate::pairing::Pin, id: u64) -> Self {
        let (sender, inbox) = mpsc::channel(6);
        let reader = tokio::spawn(async move {
            let result: Result<()> = async {
                let mut audio = Stream::session(route, &identity, pin, &[Revision::V2]).await?;
                transport::write(&mut audio.tx, &Packet::new(Kind::AudioJoin, id, 1, [])?).await?;
                loop {
                    let packet = transport::read(&mut audio.rx, Channel::Audio, false, id).await?;
                    if packet.kind != Kind::Opus {
                        return Err(Error::State);
                    }
                    if packet.id % 100 == 1 {
                        route.check(&audio.conn)?;
                    }
                    if sender.send(Ok(packet)).await.is_err() {
                        return Ok(());
                    }
                }
            }
            .await;
            if let Err(why) = result {
                let _ = sender.send(Err(why)).await;
            }
        });
        Self { reader, inbox }
    }
}
impl Drop for Audio {
    fn drop(&mut self) {
        self.reader.abort();
    }
}

pub(super) async fn next(inbox: Option<&mut Inbox>) -> Result<Packet> {
    match inbox {
        Some(rx) => rx.recv().await.unwrap_or(Err(Error::Transport)),
        None => std::future::pending().await,
    }
}

enum Backend {
    Private(Box<Private>),
    Peer(Peer),
}

struct Private {
    video: ChannelIo,
    feedback: Option<ChannelIo>,
    route: Route,
}
struct Peer {
    io: Arc<Pipes>,
    readers: Vec<JoinHandle<()>>,
}
impl Drop for Peer {
    fn drop(&mut self) {
        self.io.close();
        for reader in &self.readers {
            reader.abort()
        }
    }
}

pub(super) struct Links {
    backend: Backend,
    pub main_in: Inbox,
    pub feedback_in: Option<Inbox>,
    pub audio: Option<Audio>,
}
impl Links {
    pub fn check(&self) -> Result<()> {
        if let Backend::Private(p) = &self.backend {
            p.route.check(&p.video.conn)?;
            if let Some(link) = &p.feedback {
                p.route.endpoints(&link.conn)?;
            }
        }
        Ok(())
    }
    pub fn pointer_supported(&self) -> bool {
        matches!(&self.backend, Backend::Peer(p) if p.io.pointer_supported())
    }
    pub fn send_pointer(&self, bytes: &[u8]) -> bool {
        matches!(&self.backend, Backend::Peer(p) if p.io.send_pointer(bytes))
    }
    pub fn sample(&self) -> Option<PathSample> {
        match &self.backend {
            Backend::Private(_) => None,
            Backend::Peer(p) => p.io.sample(),
        }
    }
    pub async fn send(&mut self, packet: &Packet) -> Result<()> {
        match &mut self.backend {
            Backend::Peer(p) => p.io.send(packet).await,
            Backend::Private(p) => {
                let io = if packet.kind.feedback() {
                    p.feedback.as_mut().unwrap_or(&mut p.video)
                } else {
                    &mut p.video
                };
                transport::write(&mut io.tx, packet).await
            }
        }
    }
    pub async fn release(&mut self, id: u64, keys: Vec<Packet>) -> Result<()> {
        for p in keys {
            self.send(&p).await?;
        }
        self.send(&Packet::new(Kind::Release, id, nonce()?, [])?)
            .await?;
        match &mut self.backend {
            Backend::Peer(p) => p.io.finish(Lane::Control).await,
            Backend::Private(p) => {
                let tx = &mut p.feedback.as_mut().unwrap_or(&mut p.video).tx;
                tx.finish().map_err(|_| Error::Transport)?;
                tx.stopped().await.map_err(|_| Error::Transport)?;
                Ok(())
            }
        }
    }
}

async fn received(io: &Pipes, lane: Lane, id: u64) -> Result<Packet> {
    let packet = io.receive(lane).await?;
    if packet.session != id {
        return Err(Error::State);
    }
    Ok(packet)
}
fn spawn_peer(io: Arc<Pipes>, lane: Lane, id: u64, limit: usize) -> (JoinHandle<()>, Inbox) {
    let (sender, inbox) = mpsc::channel(limit);
    let task = tokio::spawn(async move {
        loop {
            let result = received(&io, lane, id).await;
            let failed = result.is_err();
            if sender.send(result).await.is_err() || failed {
                break;
            }
        }
    });
    (task, inbox)
}

pub(super) async fn direct(
    node: Arc<Node>,
    target: Destination,
    options: &Options,
) -> Result<Joined> {
    let io = node.dial(&target).await?;
    let id = nonce()?;
    let overlay = io.sample().is_none_or(|p| p.kind != PathKind::Lan);
    // The v3 ALPN authenticates the transport. Payloads retain the v2 codec,
    // statistics and consent grammar. No synthetic overlay-address flag.
    let offered = options.offered(false);
    io.send(&Packet::new(Kind::Hello, id, 1, offered.to_be_bytes())?)
        .await?;
    let challenge = received(&io, Lane::Primary, id).await?;
    if challenge.kind != Kind::Sharing {
        return Err(Error::Stopped);
    }
    let generation = Reader(&challenge.body).id()?;
    if options.returning.is_some_and(|g| g != generation) {
        return Err(Error::Stopped);
    }
    io.send(&challenge).await?;
    let reply = received(&io, Lane::Primary, id).await?;
    if reply.kind == Kind::Close {
        return Err(Error::Stopped);
    }
    let (view, flags) = Revision::V3.parse_reply(&reply, offered)?;
    let required = cap::FEEDBACK | cap::SESSION;
    if flags & required != required {
        return Err(Error::Unsupported);
    }
    let join = Packet::new(Kind::FeedbackJoin, id, 1, [])?;
    io.send(&join).await?;
    if received(&io, Lane::Control, id).await? != join {
        return Err(Error::Trust);
    }
    if flags & cap::AUDIO != 0 {
        io.send(&Packet::new(Kind::AudioJoin, id, 1, [])?).await?;
    }
    let (video, main_in) = spawn_peer(io.clone(), Lane::Primary, id, 3);
    let (control, feedback_in) = spawn_peer(io.clone(), Lane::Control, id, 16);
    let audio = (flags & cap::AUDIO != 0).then(|| {
        let (reader, inbox) = spawn_peer(io.clone(), Lane::Audio, id, 6);
        Audio { reader, inbox }
    });
    let links = Links {
        backend: Backend::Peer(Peer {
            io,
            readers: vec![video, control],
        }),
        main_in,
        feedback_in: Some(feedback_in),
        audio,
    };
    Ok(Joined {
        overlay,
        id,
        view,
        sharing: Some(generation),
        flags,
        links,
    })
}
