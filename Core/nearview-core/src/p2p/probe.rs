//! Explicit, bounded HTTPS /ping checks. Resolve through the OS and verify
//! the certificate. Never follow a redirect or return a network address.
use super::{address::RelayList, *};
use rustls::{ClientConfig, RootCertStore};
use tokio::{
    io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader},
    net::TcpStream,
    task::JoinSet,
};
use tokio_rustls::TlsConnector;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Probe {
    pub reachable: bool,
    pub rtt_ms: Option<u32>,
}

pub async fn probe_relays(urls: &[String]) -> Result<Vec<Probe>> {
    let list = RelayList::parse(urls.iter().map(String::as_str))?;
    let roots = RootCertStore::from_iter(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
    probe_list(&list, roots).await
}
pub(super) async fn probe_list(list: &RelayList, roots: RootCertStore) -> Result<Vec<Probe>> {
    let tls = ClientConfig::builder_with_provider(Arc::new(crate::transport::default_provider()))
        .with_safe_default_protocol_versions()
        .map_err(|_| Error::Transport)?
        .with_root_certificates(roots)
        .with_no_client_auth();
    let connector = TlsConnector::from(Arc::new(tls));
    let mut tasks = JoinSet::new();
    let mut result = vec![Probe::default(); list.urls().len()];
    for (index, url) in list.urls().iter().cloned().enumerate() {
        let client = connector.clone();
        tasks.spawn(async move {
            let measured = timeout(Duration::from_secs(4), ping(client, url))
                .await
                .ok()
                .flatten();
            (
                index,
                Probe {
                    reachable: measured.is_some(),
                    rtt_ms: measured,
                },
            )
        });
    }
    while let Some(task) = tasks.join_next().await {
        let (index, p) = task.map_err(|_| Error::Transport)?;
        result[index] = p;
    }
    Ok(result)
}
async fn ping(client: TlsConnector, url: RelayUrl) -> Option<u32> {
    let host = url
        .host_str()?
        .trim_matches(['[', ']'])
        .trim_end_matches('.');
    let port = url.port_or_known_default()?;
    let stream = TcpStream::connect((host, port)).await.ok()?;
    let mut stream = client
        .connect(host.to_owned().try_into().ok()?, stream)
        .await
        .ok()?;
    let query = format!(
        "GET /ping HTTP/1.1\r\nHost: {}\r\nConnection: close\r\n\r\n",
        url.authority()
    );
    let start = Instant::now();
    stream.write_all(query.as_bytes()).await.ok()?;
    stream.flush().await.ok()?;
    let mut status = String::new();
    BufReader::new(stream.take(1024))
        .read_line(&mut status)
        .await
        .ok()?;
    (status.starts_with("HTTP/1.1 200 ") && status.ends_with("\r\n"))
        .then(|| start.elapsed().as_millis().max(1) as u32)
}
