//! Current-user, local persistence. Only trust and the host key survive a
//! restart. No session, grant, invitation, transport path or preview does.
use nearview_core::{
    p2p::{Destination, Key},
    pairing::{unix_time, Pin, ViewerKind},
    Error, Result,
};
use zeroize::Zeroizing;

const MARKER: &[u8] = b"NVPC\x01";
const LIMIT: usize = 32;

#[derive(Clone)]
pub struct Viewer {
    pub peer: Destination,
    pub kind: ViewerKind,
    pub paired: u64,
    pub last_seen: Option<u64>,
}
impl Viewer {
    pub fn name(&self) -> String {
        // No hardware serial numbers or system hostnames on the network.
        format!(
            "{} · {}",
            friendly(self.kind),
            &self.peer.fingerprint().display()[..4]
        )
    }
}
pub fn friendly(kind: ViewerKind) -> &'static str {
    match kind.name() {
        "iphone" => "iPhone",
        "ipad" => "iPad",
        "android_phone" => "Android phone",
        "android_tablet" => "Android tablet",
        "mac" => "Mac",
        "windows" => "Windows PC",
        "linux" => "Linux PC",
        _ => "Viewer",
    }
}

pub trait Vault: Send {
    fn read(&self) -> Result<Option<Zeroizing<Vec<u8>>>>;
    fn replace(&mut self, bytes: &[u8]) -> Result<()>;
}

pub struct Roster {
    key: Key,
    viewers: Vec<Viewer>,
    vault: Box<dyn Vault>,
}
impl Roster {
    pub fn open(vault: impl Vault + 'static) -> Result<Self> {
        let mut vault: Box<dyn Vault> = Box::new(vault);
        let Some(bytes) = vault.read()? else {
            let key = Key::generate();
            vault.replace(&serialize(&key, &[])?)?;
            return Ok(Self {
                key,
                viewers: vec![],
                vault,
            });
        };
        let (key, viewers) = deserialize(&bytes)?;
        Ok(Self {
            key,
            viewers,
            vault,
        })
    }
    pub fn key(&self) -> &Key {
        &self.key
    }
    pub fn viewers(&self) -> &[Viewer] {
        &self.viewers
    }
    pub fn allowed(&self) -> Vec<Destination> {
        self.viewers.iter().map(|v| v.peer.clone()).collect()
    }
    pub fn trusted(&self, d: &Destination) -> bool {
        self.viewers.iter().any(|v| v.peer.id() == d.id())
    }
    pub fn can_pair(&self, d: &Destination) -> bool {
        self.key.id() != d.id() && (self.viewers.len() < LIMIT || self.trusted(d))
    }
    fn commit(&mut self, items: Vec<Viewer>) -> Result<()> {
        let data = serialize(&self.key, &items)?;
        self.vault.replace(&data)?;
        self.viewers = items;
        Ok(())
    }
    pub fn paired(&mut self, peer: Destination, kind: ViewerKind) -> Result<()> {
        if !self.can_pair(&peer) {
            return Err(Error::Trust);
        }
        let mut items = self.viewers.clone();
        if let Some(record) = items.iter_mut().find(|v| v.peer.id() == peer.id()) {
            if kind.tag() != 0 {
                record.kind = kind;
            }
        } else {
            items.push(Viewer {
                peer,
                kind,
                paired: unix_time()?,
                last_seen: None,
            });
        }
        self.commit(items)
    }
    pub fn connected(&mut self, d: &Destination) -> Result<()> {
        let mut items = self.viewers.clone();
        let entry = items
            .iter_mut()
            .find(|v| v.peer.id() == d.id())
            .ok_or(Error::Trust)?;
        entry.last_seen = Some(unix_time()?);
        self.commit(items)
    }
    pub fn remove(&mut self, d: &Destination) -> Result<()> {
        if !self.trusted(d) {
            return Err(Error::Trust);
        }
        let mut items = self.viewers.clone();
        items.retain(|v| v.peer.id() != d.id());
        self.commit(items)
    }
    pub fn fingerprint(&self) -> Pin {
        self.key.fingerprint()
    }
}

fn serialize(key: &Key, entries: &[Viewer]) -> Result<Zeroizing<Vec<u8>>> {
    if entries.len() > LIMIT {
        return Err(Error::Trust);
    }
    let mut data = Zeroizing::new(Vec::with_capacity(38 + entries.len() * 1043));
    data.extend_from_slice(MARKER);
    data.extend_from_slice(&*key.record());
    data.push(entries.len() as u8);
    for viewer in entries {
        let dest = viewer.peer.saved();
        if dest.len() > 1024 || viewer.peer.has_lan() || viewer.peer.has_relay() {
            return Err(Error::Trust);
        }
        data.extend((dest.len() as u16).to_be_bytes());
        data.extend_from_slice(dest.as_bytes());
        data.push(viewer.kind.tag());
        data.extend(viewer.paired.to_be_bytes());
        data.extend(viewer.last_seen.unwrap_or(0).to_be_bytes());
    }
    Ok(data)
}
fn take<'a>(src: &mut &'a [u8], size: usize) -> Result<&'a [u8]> {
    let (head, tail) = src.split_at_checked(size).ok_or(Error::Trust)?;
    *src = tail;
    Ok(head)
}
fn deserialize(mut src: &[u8]) -> Result<(Key, Vec<Viewer>)> {
    if take(&mut src, MARKER.len())? != MARKER {
        return Err(Error::Trust);
    }
    let key = Key::load(take(&mut src, 32)?)?;
    let count = usize::from(take(&mut src, 1)?[0]);
    if count > LIMIT {
        return Err(Error::Trust);
    }
    let mut viewers: Vec<Viewer> = Vec::with_capacity(count);
    for _ in 0..count {
        let n =
            u16::from_be_bytes(take(&mut src, 2)?.try_into().map_err(|_| Error::Trust)?) as usize;
        let peer = Destination::restore(
            std::str::from_utf8(take(&mut src, n)?).map_err(|_| Error::Trust)?,
        )?;
        if peer.has_lan()
            || peer.has_relay()
            || peer.id() == key.id()
            || viewers.iter().any(|v| v.peer.id() == peer.id())
        {
            return Err(Error::Trust);
        }
        let tag = take(&mut src, 1)?[0];
        let kind = ViewerKind::from_tag(tag);
        let paired = u64::from_be_bytes(take(&mut src, 8)?.try_into().map_err(|_| Error::Trust)?);
        let seen = u64::from_be_bytes(take(&mut src, 8)?.try_into().map_err(|_| Error::Trust)?);
        if tag != kind.tag() || paired == 0 {
            return Err(Error::Trust);
        }
        viewers.push(Viewer {
            peer,
            kind,
            paired,
            last_seen: (seen != 0).then_some(seen),
        });
    }
    if !src.is_empty() {
        return Err(Error::Trust);
    }
    Ok((key, viewers))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::{Arc, Mutex};
    #[derive(Default, Clone)]
    struct Memory(Arc<Mutex<Option<Zeroizing<Vec<u8>>>>>, Arc<Mutex<bool>>);
    impl Vault for Memory {
        fn read(&self) -> Result<Option<Zeroizing<Vec<u8>>>> {
            Ok(self.0.lock().unwrap().clone())
        }
        fn replace(&mut self, data: &[u8]) -> Result<()> {
            if *self.1.lock().unwrap() {
                return Err(Error::Trust);
            }
            *self.0.lock().unwrap() = Some(Zeroizing::new(data.to_vec()));
            Ok(())
        }
    }
    #[test]
    fn three_devices_reload_individual_removal_and_no_secret_in_roster() {
        let vault = Memory::default();
        let mut r = Roster::open(vault.clone()).unwrap();
        let host = r.key().id();
        let peers = ["iphone", "ipad", "android_tablet"].map(|kind| {
            let dest = Destination::pin_only(Key::generate().id());
            r.paired(dest.clone(), ViewerKind::named(kind)).unwrap();
            dest
        });
        r.paired(peers[0].clone(), ViewerKind::named("iphone"))
            .unwrap();
        r.connected(&peers[1]).unwrap();
        let mut r = Roster::open(vault.clone()).unwrap();
        assert_eq!(r.viewers().len(), 3);
        assert_eq!(r.viewers()[1].kind.name(), "ipad");
        assert!(r.viewers()[1].last_seen.is_some());
        assert!(r
            .paired(Destination::pin_only(host), ViewerKind::named("windows"))
            .is_err());
        r.remove(&peers[0]).unwrap();
        let r = Roster::open(vault).unwrap();
        assert_eq!(r.key().id(), host);
        assert!(!r.trusted(&peers[0]) && r.trusted(&peers[1]) && r.trusted(&peers[2]));
        assert!(r
            .viewers()
            .iter()
            .all(|v| !v.peer.has_lan() && !v.peer.has_relay()));
    }
    #[test]
    fn failed_persistence_never_silently_approves_or_rotates_the_host() {
        let vault = Memory::default();
        let mut r = Roster::open(vault.clone()).unwrap();
        *vault.1.lock().unwrap() = true;
        assert!(r
            .paired(
                Destination::pin_only(Key::generate().id()),
                ViewerKind::named("mac")
            )
            .is_err());
        assert!(r.viewers().is_empty());
        vault.0.lock().unwrap().as_mut().unwrap().pop();
        assert!(Roster::open(vault).is_err());
    }
}
