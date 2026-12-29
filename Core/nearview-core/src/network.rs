//! Local interface policy matching the selected private LAN or tunnel.
//! Route discovery never sends a probe. A hostname, public source, network
//! address, broadcast, second local address or scope ID cannot widen it.
use crate::{pairing::private_address, Error, Result};
use if_addrs::IfAddr;
use std::net::{IpAddr, SocketAddr, UdpSocket};

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) struct Binding {
    pub local: IpAddr,
    pub tunnel: bool,
    mask: IpAddr,
    index: Option<u32>,
}

impl Binding {
    fn interfaces() -> Result<Vec<Self>> {
        let available = if_addrs::get_if_addrs().map_err(|_| Error::Endpoint)?;
        Ok(available
            .into_iter()
            .filter(|it| it.is_oper_up() && private_address(it.ip()))
            .map(|it| Self {
                local: it.ip(),
                mask: match &it.addr {
                    IfAddr::V4(v) => IpAddr::V4(v.netmask),
                    IfAddr::V6(v) => IpAddr::V6(v.netmask),
                },
                index: it.index,
                // Do not count an arbitrary cellular point-to-point address as
                // a VPN. Android VpnService devices normally use tun interfaces.
                tunnel: ["tun", "utun", "wg", "tailscale", "ipsec"]
                    .iter()
                    .any(|prefix| it.name.starts_with(prefix))
                    || (cfg!(target_os = "windows") && it.is_p2p()),
            })
            .collect())
    }

    /// A direct subnet outranks any tunnel. For multiple tunnel prefixes
    /// prefer the longest shared prefix. A host mask is valid for a VPN.
    fn score(self, peer: IpAddr) -> Option<u32> {
        if self.local == peer || !private_address(peer) || !private_address(self.local) {
            return None;
        }
        match (self.local, peer, self.mask) {
            (IpAddr::V4(local), IpAddr::V4(remote), IpAddr::V4(mask)) => {
                let differing = local.to_bits() ^ remote.to_bits();
                if self.tunnel {
                    return Some(differing.leading_zeros());
                }
                let mask = mask.to_bits();
                let host = remote.to_bits() & !mask;
                (mask != 0 && differing & mask == 0 && host != 0 && host != !mask).then_some(256)
            }
            (IpAddr::V6(local), IpAddr::V6(remote), IpAddr::V6(mask)) => {
                let differing = local.to_bits() ^ remote.to_bits();
                if self.tunnel {
                    return Some(differing.leading_zeros());
                }
                let mask = mask.to_bits();
                (mask != 0 && differing & mask == 0).then_some(256)
            }
            _ => None,
        }
    }

    fn select(all: &[Self], peer: IpAddr, source: IpAddr) -> Result<Self> {
        if all.iter().any(|b| b.local == peer) {
            return Err(Error::Endpoint);
        }
        all.iter()
            .filter_map(|b| b.score(peer).map(|score| ((score, b.local == source), *b)))
            .max_by_key(|item| item.0)
            .map(|(_, b)| b)
            .filter(|b| b.local == source)
            .ok_or(Error::Endpoint)
    }

    pub(crate) fn for_peer(peer: SocketAddr) -> Result<Self> {
        if !private_address(peer.ip())
            || peer.port() == 0
            || matches!(peer, SocketAddr::V6(ip) if ip.scope_id() != 0)
        {
            return Err(Error::Endpoint);
        }
        let bind = if peer.is_ipv4() {
            "0.0.0.0:0"
        } else {
            "[::]:0"
        };
        let socket = UdpSocket::bind(bind).map_err(|_| Error::Endpoint)?;
        socket.connect(peer).map_err(|_| Error::Endpoint)?;
        let source = socket.local_addr().map_err(|_| Error::Endpoint)?.ip();
        Self::select(&Self::interfaces()?, peer.ip(), source)
    }

    #[cfg(test)]
    pub(crate) fn loopback(local: IpAddr) -> Self {
        assert!(local.is_loopback());
        Self {
            local,
            mask: local,
            index: None,
            tunnel: false,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ip(s: &str) -> IpAddr {
        s.parse().unwrap()
    }
    fn v4(local: &str, tunnel: bool) -> Binding {
        Binding {
            local: ip(local),
            tunnel,
            mask: ip(if tunnel {
                "255.255.255.255"
            } else {
                "255.255.255.0"
            }),
            index: None,
        }
    }

    #[test]
    fn direct_peers_must_be_hosts_on_the_selected_subnet() {
        let home = v4("192.168.12.8", false);
        assert!(home.score(ip("192.168.12.3")).is_some());
        for peer in [
            "192.168.12.0",
            "192.168.12.255",
            "192.168.12.8",
            "192.168.13.1",
            "127.0.0.1",
            "192.0.2.1",
            "fd12::1",
        ] {
            assert_eq!(home.score(ip(peer)), None);
        }
    }

    #[test]
    fn tunnels_accept_host_masks_but_never_shadow_a_direct_route_or_self() {
        let home = v4("192.168.12.8", false);
        let vpn = v4("10.1.1.2", true);
        let other = v4("10.113.1.2", true);
        let routes = [other, vpn, home];
        let dest = ip("192.168.12.9");
        assert!(Binding::select(&routes, dest, home.local).is_ok());
        assert!(Binding::select(&routes, dest, vpn.local).is_err());
        assert!(Binding::select(&routes, home.local, vpn.local).is_err());
        assert!(Binding::select(&routes, ip("10.1.1.3"), vpn.local).is_ok());
        assert!(Binding::select(&routes, ip("10.1.1.3"), other.local).is_err());
        assert!(Binding::select(&routes, ip("192.0.2.2"), vpn.local).is_err());
    }

    #[test]
    fn ula_obeys_the_selected_mask_without_an_ipv4_broadcast_rule() {
        let mut link = Binding {
            local: ip("fd12:abcd::3"),
            mask: ip("ffff:ffff:ffff:ffff::"),
            index: None,
            tunnel: false,
        };
        assert!(link.score(ip("fd12:abcd::")).is_some());
        assert!(link.score(ip("fd12:abcd:1::3")).is_none());
        link.tunnel = true;
        assert!(link.score(ip("fd12:abcd:1::3")).is_some());
        assert!(link.score(ip("2001:db8::2")).is_none());
        assert!(link.score(ip("192.168.12.3")).is_none());
    }
}
