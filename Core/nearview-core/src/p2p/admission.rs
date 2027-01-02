//! One bound host socket, two independent ALPNs. A proof can only reach
//! the currently open invitation. Session admission requires an exact ID
//! both before opening streams and after the asynchronous stream handshake.
use super::{
    reject, Connection, Destination, EndpointId, Error, Node, Result, Role, PAIR_ALPN, SESSION_ALPN,
};
use std::{
    net::{Ipv4Addr, SocketAddr},
    sync::{atomic::Ordering::SeqCst, Arc, Mutex, OnceLock, Weak},
    time::Duration,
};
use tokio::{sync::oneshot, task::AbortHandle, time::timeout};

/// A Wi-Fi share can accept an already trusted direct viewer without
/// opening the normal multi-interface listener. Restrict both the UDP
/// routing table and authenticated session admission to the chosen LAN.
#[derive(Clone, Copy)]
pub(super) struct LocalSubnet {
    pub address: Ipv4Addr,
    pub prefix: u8,
}

impl LocalSubnet {
    pub fn new(address: &str, prefix: u8) -> Result<Self> {
        let address: Ipv4Addr = address.parse().map_err(|_| Error::Endpoint)?;
        if !(1..=30).contains(&prefix) {
            return Err(Error::Endpoint);
        }
        let subnet = Self { address, prefix };
        let mask = subnet.mask();
        let first = u32::from(address) & mask;
        let last = first | !mask;
        if !Ipv4Addr::from(first).is_private()
            || !Ipv4Addr::from(last).is_private()
            || !subnet.contains(address)
        {
            return Err(Error::Endpoint);
        }
        Ok(subnet)
    }

    fn mask(self) -> u32 {
        u32::MAX << (32 - self.prefix)
    }

    fn contains(self, ip: Ipv4Addr) -> bool {
        let mask = self.mask();
        let remote = u32::from(ip);
        ip.is_private()
            && remote & mask == u32::from(self.address) & mask
            && remote & !mask != 0
            && remote & !mask != !mask
    }

    pub(super) fn permits(self, c: &Connection) -> bool {
        c.paths().iter().any(|p| {
            p.is_selected() && matches!(p.remote_addr(), iroh::TransportAddr::Ip(SocketAddr::V4(s)) if self.contains(*s.ip()))
        })
    }
}

pub(super) struct Admission {
    local: Option<LocalSubnet>,
    allowed: Mutex<Vec<EndpointId>>,
    pairing: Mutex<Weak<Node>>,
    parent: Option<Weak<Node>>,
    waiting: Mutex<Option<oneshot::Sender<Connection>>>,
    task: OnceLock<AbortHandle>,
}

impl Admission {
    pub(super) fn new(role: &Role, local: Option<LocalSubnet>) -> Self {
        Self {
            local,
            allowed: Mutex::new(match role {
                Role::Host(target) => vec![target.id()],
                _ => Vec::new(),
            }),
            pairing: Mutex::new(Weak::new()),
            parent: None,
            waiting: Mutex::new(None),
            task: OnceLock::new(),
        }
    }
    pub(super) fn local_subnet(&self) -> Option<LocalSubnet> {
        self.local
    }
    pub(super) fn shared(&self) -> bool {
        self.parent.is_some()
    }
    pub(super) fn permits(&self, c: &Connection) -> bool {
        self.allowed
            .lock()
            .is_ok_and(|ids| ids.contains(&c.remote_id()))
            && self.permits_path(c)
    }
    pub(super) fn permits_path(&self, c: &Connection) -> bool {
        self.local.is_none_or(|subnet| subnet.permits(c))
    }
    fn deliver(&self, c: Connection) {
        let slot = self.waiting.lock().ok().and_then(|mut s| s.take());
        if let Some(s) = slot {
            if let Err(c) = s.send(c) {
                reject(&c);
            }
        } else {
            // No queued second viewer while another session is in use.
            reject(&c);
        }
    }
    fn interrupt(&self) {
        if let Ok(mut slot) = self.waiting.lock() {
            slot.take();
        }
        if let Some(task) = self.task.get() {
            task.abort();
        }
    }
}
impl Drop for Admission {
    fn drop(&mut self) {
        self.interrupt();
    }
}

impl Node {
    pub fn set_viewers(&self, viewers: &[Destination]) -> Result<()> {
        if !matches!(self.role, Role::Host(_)) || self.closing.load(SeqCst) {
            return Err(Error::State);
        }
        let mut next = Vec::new();
        for v in viewers {
            if v.id() == self.id() || next.contains(&v.id()) {
                return Err(Error::Trust);
            }
            next.push(v.id());
        }
        *self.admission.allowed.lock().map_err(|_| Error::State)? = next;
        Ok(())
    }

    pub(super) fn dispatch(self: &Arc<Self>) -> Result<()> {
        if !matches!(self.role, Role::Host(_)) {
            return Ok(());
        }
        let host = Arc::downgrade(self);
        let ep = self.endpoint()?;
        let task = tokio::spawn(async move {
            while let Some(next) = ep.accept().await {
                let Ok(Ok(c)) = timeout(Duration::from_secs(5), next).await else {
                    continue;
                };
                let Some(node) = host.upgrade() else {
                    reject(&c);
                    return;
                };
                if node.closing.load(SeqCst) || c.remote_id() == node.id() {
                    reject(&c);
                } else if c.alpn() == SESSION_ALPN && node.admission.permits(&c) {
                    node.admission.deliver(c);
                } else if c.alpn() == PAIR_ALPN && node.admission.permits_path(&c) {
                    let child = node.admission.pairing.lock().ok().and_then(|p| p.upgrade());
                    if let Some(child) = child.filter(|p| !p.closing.load(SeqCst)) {
                        child.admission.deliver(c);
                    } else {
                        reject(&c);
                    }
                } else {
                    reject(&c);
                }
            }
            if let Some(node) = host.upgrade() {
                node.stop_admission();
            }
        });
        self.admission
            .task
            .set(task.abort_handle())
            .map_err(|_| Error::State)
    }

    pub(super) async fn routed(&self) -> Result<Connection> {
        let (tx, rx) = oneshot::channel();
        {
            let mut waiter = self.admission.waiting.lock().map_err(|_| Error::State)?;
            if self.closing.load(SeqCst) || waiter.as_ref().is_some_and(|s| !s.is_closed()) {
                return Err(Error::Stopped);
            }
            *waiter = Some(tx);
        }
        rx.await.map_err(|_| Error::Stopped)
    }

    /// The child owns only the invitation, never the parent socket or share.
    pub fn live_enrollment(self: &Arc<Self>) -> Result<Arc<Self>> {
        if self.admission.local.is_some() {
            return Err(Error::State);
        }
        self.invitation_on_bound_transport()
    }

    /// Explicit local-only counterpart. The child inherits the parent's
    /// subnet and the same port, without requesting any additional sockets.
    pub fn local_invitation(self: &Arc<Self>) -> Result<Arc<Self>> {
        if self.admission.local.is_none() || self.policy != super::Policy::DirectOnly {
            return Err(Error::State);
        }
        self.invitation_on_bound_transport()
    }

    fn invitation_on_bound_transport(self: &Arc<Self>) -> Result<Arc<Self>> {
        let mut slot = self.admission.pairing.lock().map_err(|_| Error::State)?;
        if !matches!(self.role, Role::Host(_))
            || self.closing.load(SeqCst)
            || slot.upgrade().is_some_and(|p| !p.closing.load(SeqCst))
        {
            return Err(Error::State);
        }
        let ep = self.endpoint()?;
        let mut admission = Admission::new(&Role::Enrollment, self.admission.local);
        admission.parent = Some(Arc::downgrade(self));
        let child = Arc::new(Self {
            id: self.id(),
            ep: Mutex::new(Some(ep.clone())),
            policy: self.policy.clone(),
            role: Role::Enrollment,
            invite: OnceLock::new(),
            consumed: false.into(),
            closing: false.into(),
            admission,
        });
        *slot = Arc::downgrade(&child);
        ep.set_alpns(vec![SESSION_ALPN.to_vec(), PAIR_ALPN.to_vec()]);
        Ok(child)
    }

    pub(super) fn close_routes(&self) {
        self.admission.interrupt();
        if let Some(parent) = self.admission.parent.as_ref().and_then(Weak::upgrade) {
            if let Ok(mut slot) = parent.admission.pairing.lock() {
                if std::ptr::eq(slot.as_ptr(), self) {
                    *slot = Weak::new();
                    if !parent.closing.load(SeqCst) {
                        if let Ok(ep) = parent.endpoint() {
                            ep.set_alpns(vec![SESSION_ALPN.to_vec()]);
                        }
                    }
                }
            }
        } else if let Ok(mut slot) = self.admission.pairing.lock() {
            if let Some(child) = std::mem::take(&mut *slot).upgrade() {
                child.closing.store(true, SeqCst);
                child.admission.interrupt();
            }
        }
    }
}

#[test]
fn supplemental_host_requires_a_bounded_private_subnet() {
    for (addr, prefix) in [
        ("0.0.0.0", 24),
        ("127.0.0.1", 8),
        ("192.0.2.1", 24),
        ("10.0.0.2", 0),
        ("10.0.0.2", 7),
        ("10.0.0.2", 32),
        ("192.168.1.2", 15),
        ("172.16.1.2", 11),
        ("10.0.0.0", 24),
        ("10.0.0.255", 24),
        ("::", 64),
    ] {
        assert!(LocalSubnet::new(addr, prefix).is_err());
    }
    let local = LocalSubnet::new("192.168.5.3", 25).unwrap();
    assert!(local.contains(Ipv4Addr::new(192, 168, 5, 80)));
    for other in [
        [192, 168, 5, 0],
        [192, 168, 5, 127],
        [192, 168, 5, 128],
        [192, 168, 5, 197],
        [10, 1, 1, 1],
        [192, 0, 2, 1],
    ] {
        assert!(!local.contains(Ipv4Addr::from(other)));
    }
}
