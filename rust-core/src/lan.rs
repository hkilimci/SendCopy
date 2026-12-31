//! The direct connection of two devices in the same network: an authenticated
//! GET for the encrypted chunks from an index on. They are the same chunks as
//! over the relay, so nobody in the network can read or change them. Not a
//! general HTTP client or server.
use crate::{disk::read_at, e2e::{files::{LanOffer, Offer, CHUNK_OVERHEAD, MOST_ADDRESSES}, random}, Error, Result, CHUNK_SIZE};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine as _};
use bytes::Bytes;
use futures_util::{stream::{self, FuturesUnordered}, StreamExt};
use http_body_util::{combinators::UnsyncBoxBody, BodyExt, Empty, Full, StreamBody};
use hyper::{
    body::{Frame, Incoming},
    client::conn::http1,
    header::{CONTENT_ENCODING, CONTENT_LENGTH, CONTENT_TYPE, HOST, TRANSFER_ENCODING},
    server::conn::http1 as server_http,
    service::service_fn,
    Method, Request, Response, StatusCode,
};
use hyper_util::rt::{TokioIo, TokioTimer};
use std::{
    collections::HashSet,
    convert::Infallible,
    io,
    net::{IpAddr, Ipv4Addr, SocketAddr, SocketAddrV4},
    sync::{atomic::{AtomicU64, Ordering}, Arc, Mutex, PoisonError},
    time::Duration,
};
use tokio::{
    fs::File,
    io::AsyncWriteExt,
    net::{TcpListener, TcpStream},
    task::{JoinHandle, JoinSet},
    time,
};

type Body = UnsyncBoxBody<Bytes, io::Error>;
// All addresses are tried at once, so this is the whole cost of a failed attempt.
const CONNECT_TIMEOUT: Duration = Duration::from_secs(3);
/// A connection that takes no data for this long is dead. The receiver opens
/// a new one.
const STALL_TIMEOUT: Duration = Duration::from_secs(20);
/// The receiver writes this much at once.
const WRITE_SIZE: usize = 1024 * 1024;
const MAX_CONNECTIONS: usize = 4;
pub const LAN_THRESHOLD: u64 = 5 * 1024 * 1024;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LanPreference {
    Disabled,
    /// Offer large files on every private IPv4 address of this device.
    Auto,
    /// Host explicitly chooses a locally owned interface; intended for
    /// network selection and deterministic integration tests.
    Bind(Ipv4Addr),
}

pub fn available_lan_ipv4() -> io::Result<Vec<Ipv4Addr>> {
    let mut candidates: Vec<_> = if_addrs::get_if_addrs()?.into_iter()
        .filter_map(|interface| match interface.ip() {
            IpAddr::V4(ip) if ip.is_private() => Some(ip),
            _ => None,
        }).collect();
    candidates.sort_unstable();
    candidates.dedup();
    Ok(candidates)
}

/// The addresses for a direct offer. `only_way` is set when the relay does not
/// carry the file, so that even a small one goes directly.
pub(crate) fn select_binds(preference: LanPreference, size: u64, only_way: bool) -> Vec<Ipv4Addr> {
    match preference {
        LanPreference::Bind(ip) if ip.is_private() => vec![ip],
        LanPreference::Auto if only_way || size >= LAN_THRESHOLD => {
            let mut addresses = available_lan_ipv4().unwrap_or_default();
            addresses.truncate(MOST_ADDRESSES);
            addresses
        }
        _ => Vec::new(),
    }
}

pub(crate) fn private_address(address: &str) -> Result<SocketAddrV4> {
    let parsed = address.parse::<SocketAddrV4>()
        .map_err(|_| Error::Protocol("LAN address must be a numeric IPv4 and port".into()))?;
    if parsed.port() == 0 || !parsed.ip().is_private() {
        return Err(Error::Protocol("LAN address is outside RFC1918".into()));
    }
    Ok(parsed)
}

struct State {
    /// The file that was hashed, also if another one has its name by now.
    file: Arc<std::fs::File>,
    offer: Offer,
    lease: [u8; 16],
    /// A recorded request must not work again.
    nonces: Mutex<HashSet<[u8; 32]>>,
}

pub(crate) struct LanServer {
    offer: LanOffer,
    tasks: Vec<JoinHandle<()>>,
}

impl Drop for LanServer {
    fn drop(&mut self) {
        // JoinSet in each listener also aborts its connections.
        for task in &self.tasks { task.abort(); }
    }
}

/// The length of all encrypted chunks from this one on.
fn length_from(offer: &Offer, index: u64) -> u64 {
    let start = (index * CHUNK_SIZE as u64).min(offer.size);
    offer.size - start + offer.chunk_count().saturating_sub(index) * CHUNK_OVERHEAD as u64
}

impl LanServer {
    /// Listens on every given address that can be bound. The receiver finds
    /// out which one it can reach.
    pub async fn start(addresses: &[Ipv4Addr], file: &Arc<std::fs::File>, offer: &Offer) -> Result<Self> {
        let own = available_lan_ipv4()?;
        let mut listeners = Vec::new();
        for ip in addresses.iter().filter(|ip| ip.is_private() && own.contains(ip)) {
            if let Ok(listener) = TcpListener::bind((*ip, 0)).await { listeners.push(listener); }
        }
        Self::from_listeners(listeners, file, offer)
    }

    fn from_listeners(listeners: Vec<TcpListener>, file: &Arc<std::fs::File>, offer: &Offer) -> Result<Self> {
        let mut addresses = Vec::new();
        for listener in &listeners {
            let SocketAddr::V4(address) = listener.local_addr()? else {
                return Err(Error::Invalid("IPv4 LAN listener required".into()));
            };
            addresses.push(address);
        }
        if addresses.is_empty() {
            return Err(Error::Invalid("no usable private IPv4 address".into()));
        }
        let lease = random();
        let state = Arc::new(State { file: Arc::clone(file), offer: offer.clone(), lease, nonces: Mutex::default() });
        let tasks = listeners.into_iter().map(|listener| tokio::spawn(serve(listener, Arc::clone(&state)))).collect();
        Ok(Self { offer: LanOffer { lease, addresses }, tasks })
    }

    /// Only for the receiver of the file.
    pub fn offer(&self) -> &LanOffer { &self.offer }
}

async fn serve(listener: TcpListener, state: Arc<State>) {
    let mut connections = JoinSet::new();
    loop {
        tokio::select! {
            accepted = listener.accept() => {
                let Ok((socket, peer)) = accepted else { break };
                // No public, link-local or IPv6 connection; loopback exists
                // only for internal tests using a loopback-bound listener.
                let allowed = matches!(peer.ip(), IpAddr::V4(ip) if ip.is_private())
                    || (cfg!(test) && peer.ip().is_loopback() && listener.local_addr().is_ok_and(|a| a.ip().is_loopback()));
                if !allowed || connections.len() >= MAX_CONNECTIONS {
                    drop(socket);
                    continue;
                }
                connections.spawn(serve_connection(socket, Arc::clone(&state)));
            },
            _ = connections.join_next(), if !connections.is_empty() => {},
        }
    }
}

/// Answers one request and ends when the receiver takes no more data.
async fn serve_connection(socket: TcpStream, state: Arc<State>) {
    let sent = Arc::new(AtomicU64::new(0));
    let counter = Arc::clone(&sent);
    let service = service_fn(move |req| {
        let (state, sent) = (Arc::clone(&state), Arc::clone(&counter));
        async move { Ok::<_, Infallible>(serve_request(req, state, sent).await) }
    });
    let mut builder = server_http::Builder::new();
    builder.keep_alive(false).max_buf_size(8192)
        .timer(TokioTimer::new()).header_read_timeout(CONNECT_TIMEOUT);
    let connection = builder.serve_connection(TokioIo::new(socket), service);
    tokio::pin!(connection);
    let mut before = 0;
    loop {
        tokio::select! {
            _ = &mut connection => break,
            _ = time::sleep(STALL_TIMEOUT) => {
                let now = sent.load(Ordering::Relaxed);
                if now == before { break; }
                before = now;
            }
        }
    }
}

fn empty_response(code: StatusCode) -> Response<Body> {
    Response::builder().status(code).header(CONTENT_LENGTH, "0")
        .body(Full::new(Bytes::new()).map_err(|never: Infallible| match never {}).boxed_unsync())
        .expect("valid constant response")
}

fn decode_header<const N: usize>(request: &Request<Incoming>, name: &str) -> Option<[u8; N]> {
    let headers = request.headers().get_all(name);
    let mut values = headers.iter();
    let text = values.next()?.to_str().ok()?;
    if values.next().is_some() || text.len() > 128 { return None; }
    URL_SAFE_NO_PAD.decode(text).ok()?.try_into().ok()
}

/// The first chunk that the receiver needs.
fn decode_index(request: &Request<Incoming>) -> Option<u64> {
    let mut values = request.headers().get_all("x-transfer-chunk").iter();
    let text = values.next()?.to_str().ok()?;
    if values.next().is_some() || !text.bytes().all(|b| b.is_ascii_digit()) { return None; }
    text.parse().ok()
}

async fn serve_request(request: Request<Incoming>, state: Arc<State>, sent: Arc<AtomicU64>) -> Response<Body> {
    let offer = &state.offer;
    if request.method() != Method::GET
        || request.uri().path() != format!("/download/{}", offer.transfer)
        || request.uri().query().is_some()
    {
        return empty_response(StatusCode::NOT_FOUND);
    }
    let (nonce, auth, index) = (decode_header::<32>(&request, "x-transfer-nonce"), decode_header::<32>(&request, "x-transfer-auth"), decode_index(&request));
    let (Some(nonce), Some(auth), Some(index)) = (nonce, auth, index.filter(|index| *index < offer.chunk_count())) else {
        return empty_response(StatusCode::FORBIDDEN);
    };
    if request.headers().contains_key(TRANSFER_ENCODING)
        || request.headers().get(CONTENT_LENGTH).is_some_and(|v| v != "0")
        || offer.check_lan_request(&state.lease, index, &nonce, &auth).is_err()
    {
        return empty_response(StatusCode::FORBIDDEN);
    }

    if !state.file.metadata().is_ok_and(|file| file.len() == offer.size) {
        return empty_response(StatusCode::CONFLICT);
    }
    if !state.nonces.lock().unwrap_or_else(PoisonError::into_inner).insert(nonce) {
        return empty_response(StatusCode::CONFLICT);
    }
    let length = length_from(offer, index);
    let body = stream::try_unfold((state, index, sent), |(state, index, sent)| async move {
        let length = state.offer.chunk_len(index);
        if length == 0 { return Ok::<_, io::Error>(None); }
        let part = read_at(&state.file, index * CHUNK_SIZE as u64, length).await?;
        let chunk = state.offer.chunks().seal(index, &part).map_err(io::Error::other)?;
        sent.fetch_add(chunk.len() as u64, Ordering::Relaxed);
        Ok(Some((Frame::data(Bytes::from(chunk)), (state, index + 1, sent))))
    });
    Response::builder().status(StatusCode::OK)
        .header(CONTENT_TYPE, "application/octet-stream")
        .header(CONTENT_LENGTH, length.to_string())
        .body(StreamBody::new(body).boxed_unsync()).expect("valid transfer response")
}

struct AbortConnection(JoinHandle<()>);
impl Drop for AbortConnection {
    fn drop(&mut self) { self.0.abort(); }
}

/// An answered request. The chunks follow.
struct Answer {
    _guard: AbortConnection,
    body: Incoming,
}

async fn open(lan: &LanOffer, offer: &Offer, address: SocketAddrV4, index: u64) -> Result<Answer> {
    time::timeout(CONNECT_TIMEOUT, request(lan, offer, address, index)).await
        .unwrap_or_else(|_| Err(Error::Timeout("LAN connection".into())))
}

async fn request(lan: &LanOffer, offer: &Offer, address: SocketAddrV4, index: u64) -> Result<Answer> {
    let broken = |error: &dyn std::fmt::Display| Error::Transport(error.to_string());
    // Connect directly to validated numeric address: no DNS, proxy, or redirects.
    let socket = TcpStream::connect(address).await.map_err(|e| broken(&e))?;
    let (mut sender, connection) = http1::handshake(TokioIo::new(socket)).await.map_err(|e| broken(&e))?;
    let guard = AbortConnection(tokio::spawn(async move { let _ = connection.await; }));
    let nonce = random();
    let request = Request::builder().method(Method::GET)
        .uri(format!("/download/{}", offer.transfer))
        .header(HOST, address.to_string())
        .header("x-transfer-nonce", URL_SAFE_NO_PAD.encode(nonce))
        .header("x-transfer-chunk", index.to_string())
        .header("x-transfer-auth", URL_SAFE_NO_PAD.encode(offer.lan_request(&lan.lease, index, &nonce)))
        .body(Empty::<Bytes>::new()).map_err(|_| Error::Protocol("invalid LAN HTTP request".into()))?;
    let response = sender.send_request(request).await.map_err(|e| broken(&e))?;
    let headers = response.headers();
    let length = headers.get(CONTENT_LENGTH).and_then(|h| h.to_str().ok()).and_then(|s| s.parse::<u64>().ok());
    if response.status() == StatusCode::OK && !headers.contains_key(TRANSFER_ENCODING)
        && length == Some(length_from(offer, index)) && headers.get(CONTENT_ENCODING).is_none_or(|h| h == "identity")
    {
        return Ok(Answer { _guard: guard, body: response.into_body() });
    }
    Err(Error::Protocol("invalid LAN HTTP response".into()))
}

/// Appends the file from a chunk on. `file` has to end there. Only what the
/// sender encrypted is written. `saved` hears how much of the whole file the
/// system has taken, also before an error. `Error::Io` always comes from this
/// device's own file.
pub(crate) async fn download(
    lan: &LanOffer, offer: &Offer, file: &mut File, mut index: u64, read_timeout: Duration,
    saved: &mut impl FnMut(u64),
) -> Result<()> {
    // The first address that answers correctly wins. An address may also
    // belong to an unrelated device in the receiver's own network.
    let mut attempts: FuturesUnordered<_> = lan.addresses.iter().map(|address| open(lan, offer, *address, index)).collect();
    let mut failure = Error::Transport("no LAN address".into());
    let mut answer = loop {
        match attempts.next().await {
            Some(Ok(opened)) => break opened,
            Some(Err(error)) => failure = error,
            None => return Err(failure),
        }
    };
    drop(attempts);
    let chunks = offer.chunks();
    let mut offset = index * CHUNK_SIZE as u64;
    let mut sealed: Vec<u8> = Vec::with_capacity(2 * CHUNK_SIZE);
    let mut opened = Vec::with_capacity(WRITE_SIZE + CHUNK_SIZE);
    while index < offer.chunk_count() {
        let frame = match time::timeout(read_timeout, answer.body.frame()).await {
            Ok(Some(Ok(frame))) => frame.into_data().map_err(|_| Error::Protocol("unexpected LAN trailers".into())),
            Ok(Some(Err(error))) => Err(Error::Transport(error.to_string())),
            Ok(None) => Err(Error::Transport("the LAN connection ended early".into())),
            Err(_) => Err(Error::Timeout("LAN body".into())),
        };
        let result = frame.and_then(|bytes| {
            sealed.extend_from_slice(&bytes);
            let mut used = 0;
            while index < offer.chunk_count() {
                let end = used + offer.chunk_len(index) + CHUNK_OVERHEAD;
                if sealed.len() < end { break; }
                opened.extend(chunks.open(index, &sealed[used..end])?);
                (used, index) = (end, index + 1);
            }
            sealed.drain(..used);
            Ok(())
        });
        // What arrived before an interruption is still good.
        if opened.len() >= WRITE_SIZE || index == offer.chunk_count() || result.is_err() {
            append(file, &mut opened, &mut offset, saved).await?;
        }
        result?;
    }
    Ok(())
}

async fn append(file: &mut File, buffer: &mut Vec<u8>, offset: &mut u64, saved: &mut impl FnMut(u64)) -> Result<()> {
    file.write_all(buffer).await?;
    file.flush().await?;
    *offset += buffer.len() as u64;
    buffer.clear();
    saved(*offset);
    Ok(())
}

#[cfg(test)]
mod tests {
    use std::{io::SeekFrom, path::Path};
    use tokio::io::{AsyncReadExt, AsyncSeekExt};
    use super::*;
    use crate::e2e::{codec::hash, files::Content};
    use tokio::fs::{self, OpenOptions};

    #[test]
    fn only_addresses_of_a_home_network_are_called() {
        for bad in ["127.0.0.1:80","169.254.169.254:80","8.8.8.8:80","192.168.1.1:0","localhost:80","[::1]:80"] {
            assert!(private_address(bad).is_err(), "{bad}");
        }
        assert!(private_address("192.168.1.1:80").is_ok());
    }

    async fn source(root: &Path, size: usize) -> (Arc<std::fs::File>, Vec<u8>, Offer) {
        let data: Vec<u8> = (0..size).map(|i| (i % 251) as u8).collect();
        let path = root.join("source");
        fs::write(&path, &data).await.unwrap();
        let offer = Offer::new("source", "", Content::File, size as u64, hash(&data)).unwrap();
        (Arc::new(std::fs::File::open(&path).unwrap()), data, offer)
    }

    // Test-only loopback listener; production parsing/bind forbids this.
    async fn loopback() -> TcpListener { TcpListener::bind("127.0.0.1:0").await.unwrap() }

    async fn target(root: &Path) -> File {
        OpenOptions::new().create(true).truncate(true).read(true).write(true).open(root.join("out")).await.unwrap()
    }

    const WAIT: Duration = Duration::from_secs(5);

    #[tokio::test]
    async fn sends_encrypted_chunks_from_any_index() {
        let root = tempfile::tempdir().unwrap();
        let (file_to_send, data, offer) = source(root.path(), 5 * CHUNK_SIZE + 77).await;
        let size = data.len() as u64;
        let server = LanServer::from_listeners(vec![loopback().await], &file_to_send, &offer).unwrap();
        // A dead address and an unrelated server come first.
        let dead = loopback().await;
        let SocketAddr::V4(closed) = dead.local_addr().unwrap() else { unreachable!() };
        drop(dead);
        let stranger = loopback().await;
        let SocketAddr::V4(silent) = stranger.local_addr().unwrap() else { unreachable!() };
        let lan = LanOffer { lease: server.offer.lease, addresses: vec![closed, silent, server.offer.addresses[0]] };
        let mut file = target(root.path()).await;
        let old = LanOffer { lease: [9; 16], addresses: server.offer.addresses.clone() };
        assert!(download(&old, &offer, &mut file, 0, WAIT, &mut |_| {}).await.is_err(), "another lease");
        let (_, _, other) = source(root.path(), 5 * CHUNK_SIZE + 77).await;
        assert!(download(&lan, &other, &mut file, 0, WAIT, &mut |_| {}).await.is_err(), "another file key");

        let mut saved = Vec::new();
        download(&lan, &offer, &mut file, 0, WAIT, &mut |bytes| saved.push(bytes)).await.unwrap();
        assert_eq!(fs::read(root.path().join("out")).await.unwrap(), data);
        // Another file with the same name and size is not what the user chose.
        fs::rename(root.path().join("source"), root.path().join("moved")).await.unwrap();
        fs::write(root.path().join("source"), vec![7; data.len()]).await.unwrap();
        assert!(saved.is_sorted() && saved.last() == Some(&size), "{saved:?}");

        for start in [1, 5] {
            file.set_len(start * CHUNK_SIZE as u64).await.unwrap();
            file.seek(SeekFrom::Start(start * CHUNK_SIZE as u64)).await.unwrap();
            download(&lan, &offer, &mut file, start, WAIT, &mut |_| {}).await.unwrap();
            assert_eq!(fs::read(root.path().join("out")).await.unwrap(), data);
        }
    }

    #[tokio::test]
    async fn refuses_a_changed_index_and_a_repeated_nonce_and_shows_no_content() {
        let root = tempfile::tempdir().unwrap();
        let (file_to_send, data, offer) = source(root.path(), CHUNK_SIZE + 100).await;
        let server = LanServer::from_listeners(vec![loopback().await], &file_to_send, &offer).unwrap();
        let nonce = [3; 32];
        let ask = |signed: u64, sent: u64| {
            let auth = URL_SAFE_NO_PAD.encode(offer.lan_request(&server.offer.lease, signed, &nonce));
            let request = format!("GET /download/{} HTTP/1.1\r\nhost: x\r\nx-transfer-nonce: {}\r\nx-transfer-chunk: {sent}\r\nx-transfer-auth: {auth}\r\n\r\n",
                offer.transfer, URL_SAFE_NO_PAD.encode(nonce));
            let address = server.offer.addresses[0];
            async move {
                let mut socket = TcpStream::connect(address).await.unwrap();
                socket.write_all(request.as_bytes()).await.unwrap();
                let mut answer = Vec::new();
                socket.read_to_end(&mut answer).await.unwrap();
                (String::from_utf8_lossy(&answer[9..12]).into_owned(), answer)
            }
        };
        assert_eq!(ask(0, 1).await.0, "403");
        assert_eq!(ask(2, 2).await.0, "403");
        let (status, answer) = ask(1, 1).await;
        assert_eq!(status, "200");
        assert!(!answer.windows(16).any(|part| part == &data[CHUNK_SIZE..CHUNK_SIZE + 16]));
        assert_eq!(ask(1, 1).await.0, "409");
    }

    #[tokio::test]
    async fn keeps_what_arrived_before_an_interruption() {
        let root = tempfile::tempdir().unwrap();
        let (file_to_send, data, offer) = source(root.path(), 40 * CHUNK_SIZE).await;
        let server = LanServer::from_listeners(vec![loopback().await], &file_to_send, &offer).unwrap();
        let lan = server.offer.clone();
        let mut server = Some(server);
        let mut file = target(root.path()).await;
        let mut saved = 0;
        let result = download(&lan, &offer, &mut file, 0, WAIT, &mut |bytes| { saved = bytes; server.take(); }).await;
        assert!(matches!(result, Err(Error::Transport(_))), "{result:?}");
        let partial = fs::read(root.path().join("out")).await.unwrap();
        assert!(saved > 0 && saved < offer.size && saved % CHUNK_SIZE as u64 == 0 && partial.len() as u64 == saved);
        assert!(data.starts_with(&partial));
    }
}
