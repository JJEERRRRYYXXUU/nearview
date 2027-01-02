//! Discovery is an optional private-interface hint. It never carries a key,
//! pairing secret, account name, persistent identifier or discovery hostname.
use crate::nonce;
use if_addrs::{get_if_addrs, IfAddr};
use mdns_sd::{IfKind, ServiceDaemon, ServiceInfo};
use nearview_core::{
    p2p::{Destination, Invite, Key, Node, Policy, RelayList, Role, PORT},
    pairing::HostPlatform,
    Error, Result,
};
use std::{net::Ipv4Addr, sync::Arc};
use zeroize::Zeroizing;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Network {
    pub address: Ipv4Addr,
    pub prefix: u8,
}
impl Network {
    pub fn choices() -> Vec<Self> {
        let mut result: Vec<_> = get_if_addrs()
            .unwrap_or_default()
            .into_iter()
            .filter(|i| i.is_oper_up())
            .filter_map(|i| {
                let IfAddr::V4(ip) = i.addr else { return None };
                let first = Ipv4Addr::from(u32::from(ip.ip) & u32::from(ip.netmask));
                let last = Ipv4Addr::from(u32::from(first) | !u32::from(ip.netmask));
                (ip.ip.is_private()
                    && first.is_private()
                    && last.is_private()
                    && (1..=30).contains(&ip.prefixlen)
                    && ip.ip != first
                    && ip.ip != last)
                    .then_some(Self {
                        address: ip.ip,
                        prefix: ip.prefixlen,
                    })
            })
            .collect();
        result.sort_by_key(|n| n.address);
        result.dedup();
        result
    }
}

#[derive(Clone)]
pub enum Route {
    Anywhere(Policy),
    Local(Network),
}
impl Default for Route {
    fn default() -> Self {
        Self::Anywhere(Policy::Auto)
    }
}
impl Route {
    pub fn custom(text: &str) -> Result<Self> {
        let list = RelayList::parse(text.lines().map(str::trim).filter(|s| !s.is_empty()))?;
        Ok(Self::Anywhere(Policy::Custom(list)))
    }
    pub async fn arm(&self, key: &Key, peers: &[Destination]) -> Result<Arc<Node>> {
        let peer = peers.first().ok_or(Error::Trust)?.clone();
        let node = match self {
            Self::Anywhere(policy) => {
                Node::bind(key, policy.clone(), Role::Host(peer), PORT).await?
            }
            Self::Local(n) => Node::local_host(key, peer, &n.address.to_string(), n.prefix).await?,
        };
        node.set_viewers(peers)?;
        Ok(node)
    }
    pub async fn pair(&self, key: &Key, sharing: Option<Arc<Node>>) -> Result<Arc<Node>> {
        match (self, sharing) {
            (Self::Anywhere(_), Some(node)) => node.live_enrollment(),
            (Self::Local(_), Some(node)) => node.local_invitation(),
            (Self::Anywhere(p), None) => Node::bind(key, p.clone(), Role::Enrollment, PORT).await,
            (Self::Local(n), None) => {
                Node::local_enrollment(key, &n.address.to_string(), n.prefix).await
            }
        }
    }
}

pub async fn windows_ticket(node: &Node) -> Result<(Zeroizing<String>, u64)> {
    let mut invite = Invite::parse(&node.issue().await?)?;
    invite.host_platform = Some(HostPlatform::Windows);
    Ok((invite.code(), invite.expires()))
}

fn announcement(network: Network) -> Result<ServiceInfo> {
    let ip = network.address;
    if !ip.is_private() {
        return Err(Error::Endpoint);
    }
    let instance = format!("Nearview-{:016x}", nonce()?);
    let addr = ip.to_string();
    let props = [
        ("v", "1"),
        ("ip", addr.as_str()),
        ("host_platform", "windows"),
    ];
    let mut record = ServiceInfo::new(
        "_nearview._udp.local.",
        &instance,
        &format!("{instance}.local."),
        addr.as_str(),
        PORT,
        &props[..],
    )
    .map_err(|_| Error::Endpoint)?;
    record.set_interfaces(vec![IfKind::Addr(ip.into())]);
    Ok(record)
}
pub struct Broadcast {
    daemon: ServiceDaemon,
    name: String,
}
impl Broadcast {
    pub fn start(network: Network) -> Result<Self> {
        let record = announcement(network)?;
        let daemon = ServiceDaemon::new().map_err(|_| Error::Endpoint)?;
        let name = record.get_fullname().to_owned();
        let b = Self { daemon, name };
        b.daemon.register(record).map_err(|_| Error::Endpoint)?;
        Ok(b)
    }
}
impl Drop for Broadcast {
    fn drop(&mut self) {
        let _ = self.daemon.unregister(&self.name);
        let _ = self.daemon.shutdown();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn discovery_identifies_windows_and_discloses_no_trust_material() {
        let network = Network {
            address: Ipv4Addr::new(192, 168, 4, 12),
            prefix: 24,
        };
        let a = announcement(network).unwrap();
        let b = announcement(network).unwrap();
        assert_ne!(a.get_fullname(), b.get_fullname());
        assert_eq!(a.get_port(), PORT);
        assert_eq!(PORT, if cfg!(windows) { 48515 } else { 49515 });
        assert_eq!(a.get_property_val_str("host_platform"), Some("windows"));
        assert_eq!(a.get_properties().len(), 3);
        assert!(announcement(Network {
            address: Ipv4Addr::LOCALHOST,
            ..network
        })
        .is_err());
    }
    #[test]
    fn custom_relays_reject_credentials_paths_and_unencrypted_origins() {
        assert!(Route::custom("https://relay.example.org").is_ok());
        for bad in [
            "",
            "http://relay.example.org",
            "https://relay.example.org/path",
            "https://relay.example.org?token=x",
        ] {
            assert!(Route::custom(bad).is_err());
        }
    }
}
