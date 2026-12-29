//! Each reader owns a whole frame until it has been validated. Never cancel a
//! read_exact halfway through a header to send a heartbeat.
use super::Options;
use crate::{
    nonce,
    transport::{self, Identity, Route, Stream},
    wire::{capability as cap, Channel, Geometry, Kind, Packet, Reader, Revision},
    Error, Result,
};
use std::{sync::Arc, time::Duration};
use tokio::{sync::mpsc, task::JoinHandle, time::timeout};

pub(super) struct Joined {
    pub route: Route,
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
        video,
        main_in,
        feedback,
        feedback_in,
        audio,
        route,
    };
    Ok(Joined {
        route,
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

pub(super) struct Links {
    video: ChannelIo,
    feedback: Option<ChannelIo>,
    route: Route,
    pub main_in: Inbox,
    pub feedback_in: Option<Inbox>,
    pub audio: Option<Audio>,
}
impl Links {
    pub fn check(&self) -> Result<()> {
        self.route.check(&self.video.conn)?;
        if let Some(link) = &self.feedback {
            self.route.endpoints(&link.conn)?;
        }
        Ok(())
    }
    fn control(&mut self) -> &mut ChannelIo {
        self.feedback.as_mut().unwrap_or(&mut self.video)
    }
    pub async fn send(&mut self, p: &Packet) -> Result<()> {
        let io = if p.kind.feedback() {
            self.control()
        } else {
            &mut self.video
        };
        transport::write(&mut io.tx, p).await
    }
    pub async fn release(&mut self, id: u64, keys: Vec<Packet>) -> Result<()> {
        for p in keys {
            self.send(&p).await?;
        }
        self.send(&Packet::new(Kind::Release, id, nonce()?, [])?)
            .await?;
        let tx = &mut self.control().tx;
        tx.finish().map_err(|_| Error::Transport)?;
        tx.stopped().await.map_err(|_| Error::Transport)?;
        Ok(())
    }
}
