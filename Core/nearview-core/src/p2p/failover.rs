//! React to a failed home connection even when there is no network-change
//! notification. Keep the endpoint and the original, owner-approved list.
use super::*;
use iroh::Watcher;
use std::{collections::VecDeque, sync::Weak};

struct Backoff {
    until: Instant,
    url: RelayUrl,
    config: Arc<iroh::RelayConfig>,
}

pub(super) fn watch(node: &Arc<Node>) {
    if let Policy::Custom(list) = &node.policy {
        if list.urls().len() > 1 {
            tokio::spawn(monitor(Arc::downgrade(node), list.urls().len()));
        }
    }
}

async fn monitor(node: Weak<Node>, count: usize) {
    let endpoint = || {
        node.upgrade()
            .filter(|n| !n.closing.load(SeqCst))?
            .endpoint()
            .ok()
    };
    let Some(ep) = endpoint() else { return };
    let mut status = ep.home_relay_status();
    let closed = ep.closed();
    drop(ep);
    tokio::pin!(closed);
    let mut retry = VecDeque::<Backoff>::new();
    loop {
        // Never remove the last permitted origin. iroh can continue
        // reconnecting there while earlier failures cool down.
        let failed = status.get().into_iter().find(|relay| {
            relay.last_error().is_some() && !retry.iter().any(|item| &item.url == relay.url())
        });
        if let Some(relay) = failed.filter(|_| retry.len() + 1 < count) {
            let Some(ep) = endpoint() else { break };
            let url = relay.url().clone();
            if let Some(config) = ep.remove_relay(&url).await {
                retry.push_back(Backoff {
                    until: Instant::now() + Duration::from_secs(30),
                    url,
                    config,
                });
            }
        }
        let due = retry.front().map(|next| next.until);
        tokio::select! {
            _ = &mut closed => break,
            update = status.updated() => if update.is_err() { break },
            _ = tokio::time::sleep_until(due.unwrap_or_else(Instant::now)), if due.is_some() => {
                let Some(ep) = endpoint() else { break };
                if let Some(item) = retry.pop_front() {
                    ep.insert_relay(item.url, item.config).await;
                }
            }
        }
    }
}
