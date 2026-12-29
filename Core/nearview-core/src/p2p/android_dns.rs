//! Use Android's process-default resolver (including Private DNS and DNS64).
//! iroh's default Android resolver instead reads LinkProperties via JNI. That
//! would need extra permissions and a published VM context in this JNA app.
use iroh::dns::{BoxIter, DnsError, Resolver, TxtRecordData};
use n0_error::e;
use n0_future::boxed::BoxFuture;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};

#[derive(Debug)]
pub(super) struct System;
type Answer<T> = BoxFuture<Result<BoxIter<T>, DnsError>>;

fn resolve<T: Send + 'static>(host: String, select: fn(IpAddr) -> Option<T>) -> Answer<T> {
    Box::pin(async move {
        let addrs = tokio::net::lookup_host((host, 0))
            .await
            .map_err(|_| e!(DnsError::NoResponse))?;
        let mut items = addrs.filter_map(move |addr| select(addr.ip())).peekable();
        if items.peek().is_none() {
            return Err(e!(DnsError::NoResponse));
        }
        Ok(Box::new(items) as BoxIter<T>)
    })
}
impl Resolver for System {
    fn lookup_ipv4(&self, host: String) -> Answer<Ipv4Addr> {
        resolve(host, |ip| match ip {
            IpAddr::V4(v) => Some(v),
            _ => None,
        })
    }
    fn lookup_ipv6(&self, host: String) -> Answer<Ipv6Addr> {
        resolve(host, |ip| match ip {
            IpAddr::V6(v) => Some(v),
            _ => None,
        })
    }
    fn lookup_txt(&self, _host: String) -> Answer<TxtRecordData> {
        // The N0 preset also resolves signed records directly via HTTPS.
        // Never substitute a hard-coded public DNS server for the OS.
        Box::pin(async { Err(e!(DnsError::NoResponse)) })
    }
    fn clear_cache(&self) {}
    fn reset(&self) -> Box<dyn Resolver> {
        Box::new(Self)
    }
}

#[cfg(test)]
#[tokio::test]
async fn system_lookup_survives_reset() {
    let system = System.reset();
    system.clear_cache();
    assert!(system
        .lookup_ipv4(Ipv4Addr::LOCALHOST.to_string())
        .await
        .unwrap()
        .any(|ip| ip.is_loopback()));
    assert!(system
        .lookup_ipv6(Ipv6Addr::LOCALHOST.to_string())
        .await
        .unwrap()
        .any(|ip| ip.is_loopback()));
    assert!(system.lookup_txt("localhost".into()).await.is_err());
}
