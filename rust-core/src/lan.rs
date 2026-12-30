//! V2 direct LAN transport:
//! nonce-authenticated GET from any offset, XChaCha20 (counter 0 for each
//! nonce) and exact length. The caller compares the SHA-256 of the whole file
//! with the digest that the relay advertised. Not a general HTTP client
//! or server, and not an AEAD/end-to-end encryption protocol.
use crate::{Error, Result, CHUNK_SIZE, MAX_FILE_SIZE};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine as _};
use bytes::Bytes;
use chacha20::{cipher::{KeyIvInit, StreamCipher}, XChaCha20};
use futures_util::{stream::{self, FuturesUnordered}, StreamExt};
use hmac::{Hmac, Mac};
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
use rand_core::{OsRng, RngCore};
use serde_json::{json, Value};
use sha2::Sha256;
use std::{
    collections::HashSet,
    convert::Infallible,
    io,
    net::{IpAddr, Ipv4Addr, SocketAddr, SocketAddrV4},
    path::{Path, PathBuf},
    sync::{atomic::{AtomicU64, Ordering}, Arc, Mutex, PoisonError},
    time::Duration,
};
use tokio::{
    fs::File,
    io::{AsyncReadExt, AsyncSeekExt, AsyncWriteExt, SeekFrom},
    net::{TcpListener, TcpStream},
    task::{JoinHandle, JoinSet},
    time,
};
use zeroize::Zeroizing;

type HmacSha256 = Hmac<Sha256>;
type Body = UnsyncBoxBody<Bytes, io::Error>;
// All addresses are tried at once, so this is the whole cost of a failed attempt.
const CONNECT_TIMEOUT: Duration = Duration::from_secs(3);
/// The relay accepts at most this many addresses.
const MAX_ADDRESSES: usize = 8;
/// A connection that takes no data for this long is dead. The receiver opens
/// a new one.
const STALL_TIMEOUT: Duration = Duration::from_secs(20);
/// One connection carries at most this much, because the counter of XChaCha20
/// ends at 256 GiB. The receiver asks again for the rest.
const MAX_SEGMENT: u64 = 64 * 1024 * 1024 * 1024;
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
            addresses.truncate(MAX_ADDRESSES);
            addresses
        }
        _ => Vec::new(),
    }
}

fn valid_transfer_id(id: &str) -> bool {
    !id.is_empty() && id.len() <= 128
        && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

fn valid_digest(digest: &str) -> bool {
    digest.len() == 64 && digest.bytes().all(|b| b.is_ascii_hexdigit())
}

pub(crate) fn private_address(address: &str) -> Result<SocketAddrV4> {
    let parsed = address.parse::<SocketAddrV4>()
        .map_err(|_| Error::Protocol("LAN address must be a numeric IPv4 and port".into()))?;
    if parsed.port() == 0 || !parsed.ip().is_private() {
        return Err(Error::Protocol("LAN address is outside RFC1918".into()));
    }
    Ok(parsed)
}

fn mac(key: &[u8], nonce: &[u8], offset: u64) -> HmacSha256 {
    let mut mac = HmacSha256::new_from_slice(key).expect("HMAC accepts these keys");
    mac.update(nonce);
    mac.update(&offset.to_be_bytes());
    mac
}

fn cipher(key: &[u8; 32], nonce: &[u8; 24]) -> XChaCha20 {
    XChaCha20::new_from_slices(key, nonce).expect("fixed key/nonce lengths")
}

struct State {
    transfer_id: String,
    path: PathBuf,
    size: u64,
    token: Zeroizing<[u8; 32]>,
    segment: u64,
    // One nonce must never encrypt two different answers.
    nonces: Mutex<HashSet<[u8; 24]>>,
}

pub(crate) struct LanServer {
    addresses: Vec<SocketAddrV4>,
    token: Zeroizing<String>,
    sha256: String,
    tasks: Vec<JoinHandle<()>>,
}

impl Drop for LanServer {
    fn drop(&mut self) {
        // JoinSet in each listener also aborts its connections.
        for task in &self.tasks { task.abort(); }
    }
}

impl LanServer {
    /// Listens on every given address that can be bound. The receiver finds
    /// out which one it can reach.
    pub async fn start(addresses: &[Ipv4Addr], id: &str, path: &Path, size: u64, digest: &str) -> Result<Self> {
        let own = available_lan_ipv4()?;
        let mut listeners = Vec::new();
        for ip in addresses.iter().filter(|ip| ip.is_private() && own.contains(ip)) {
            if let Ok(listener) = TcpListener::bind((*ip, 0)).await { listeners.push(listener); }
        }
        Self::from_listeners(listeners, id, path, size, digest, MAX_SEGMENT)
    }

    fn from_listeners(listeners: Vec<TcpListener>, id: &str, path: &Path, size: u64, digest: &str, segment: u64) -> Result<Self> {
        if !valid_transfer_id(id) || !valid_digest(digest) || size == 0 || size > MAX_FILE_SIZE {
            return Err(Error::Invalid("invalid LAN transfer metadata".into()));
        }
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
        let mut token = Zeroizing::new([0u8; 32]);
        OsRng.fill_bytes(&mut *token);
        let encoded = Zeroizing::new(URL_SAFE_NO_PAD.encode(&*token));
        let state = Arc::new(State {
            transfer_id: id.to_owned(),
            path: path.to_owned(),
            size,
            token,
            segment,
            nonces: Mutex::default(),
        });
        let tasks = listeners.into_iter().map(|listener| tokio::spawn(serve(listener, Arc::clone(&state)))).collect();
        Ok(Self { addresses, token: encoded, sha256: digest.into(), tasks })
    }

    pub fn announcement(&self, id: &str) -> Value {
        json!({"transferId":id, "addresses":self.addresses.iter().map(ToString::to_string).collect::<Vec<_>>(),
            "token":self.token.as_str(), "sha256":self.sha256})
    }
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

/// The position from which the receiver needs the file.
fn decode_offset(request: &Request<Incoming>) -> Option<u64> {
    let mut values = request.headers().get_all("x-transfer-offset").iter();
    let text = values.next()?.to_str().ok()?;
    if values.next().is_some() || !text.bytes().all(|b| b.is_ascii_digit()) { return None; }
    text.parse().ok()
}

async fn serve_request(request: Request<Incoming>, state: Arc<State>, sent: Arc<AtomicU64>) -> Response<Body> {
    if request.method() != Method::GET
        || request.uri().path() != format!("/download/{}", state.transfer_id)
        || request.uri().query().is_some()
    {
        return empty_response(StatusCode::NOT_FOUND);
    }
    let Some(nonce) = decode_header::<24>(&request, "x-transfer-nonce") else {
        return empty_response(StatusCode::FORBIDDEN);
    };
    let Some(auth) = decode_header::<32>(&request, "x-transfer-auth") else {
        return empty_response(StatusCode::FORBIDDEN);
    };
    let Some(offset) = decode_offset(&request).filter(|offset| *offset < state.size) else {
        return empty_response(StatusCode::FORBIDDEN);
    };
    if request.headers().contains_key(TRANSFER_ENCODING)
        || request.headers().get(CONTENT_LENGTH).is_some_and(|v| v != "0")
        || mac(&*state.token, &nonce, offset).verify_slice(&auth).is_err()
    {
        return empty_response(StatusCode::FORBIDDEN);
    }

    let Ok(mut file) = File::open(&state.path).await else {
        return empty_response(StatusCode::NOT_FOUND);
    };
    if !file.metadata().await.is_ok_and(|m| m.is_file() && m.len() == state.size) {
        return empty_response(StatusCode::CONFLICT);
    }
    if file.seek(SeekFrom::Start(offset)).await.is_err() {
        return empty_response(StatusCode::NOT_FOUND);
    }
    if !state.nonces.lock().unwrap_or_else(PoisonError::into_inner).insert(nonce) {
        return empty_response(StatusCode::CONFLICT);
    }
    let length = (state.size - offset).min(state.segment);
    let cipher = cipher(&state.token, &nonce);
    let body = stream::try_unfold((file, cipher, length, sent), |(mut file, mut cipher, remaining, sent)| async move {
        if remaining == 0 {
            return Ok::<_, io::Error>(None);
        }
        let mut bytes = vec![0; remaining.min(CHUNK_SIZE as u64) as usize];
        file.read_exact(&mut bytes).await?;
        cipher.apply_keystream(&mut bytes);
        let n = bytes.len() as u64;
        sent.fetch_add(n, Ordering::Relaxed);
        Ok(Some((Frame::data(Bytes::from(bytes)), (file, cipher, remaining - n, sent))))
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

pub(crate) struct LanOffer {
    addresses: Vec<SocketAddrV4>,
    id: String,
    token: Zeroizing<[u8; 32]>,
}

/// An answered request, with the number of bytes that follow.
struct Answer {
    _guard: AbortConnection,
    nonce: [u8; 24],
    length: u64,
    body: Incoming,
}

impl LanOffer {
    pub fn parse(payload: &Value, id: &str, expected: &str) -> Result<Self> {
        if !valid_transfer_id(id) || payload["transferId"].as_str() != Some(id) {
            return Err(Error::Protocol("LAN transfer ID mismatch".into()));
        }
        let addresses = payload["addresses"].as_array().into_iter().flatten()
            .map(|address| private_address(address.as_str().unwrap_or("")))
            .collect::<Result<Vec<_>>>()?;
        if addresses.is_empty() || addresses.len() > MAX_ADDRESSES {
            return Err(Error::Protocol("invalid number of LAN addresses".into()));
        }
        if !payload["sha256"].as_str().is_some_and(|digest| digest.eq_ignore_ascii_case(expected)) {
            return Err(Error::Integrity("LAN digest differs from original offer".into()));
        }
        let token = Zeroizing::new(
            URL_SAFE_NO_PAD.decode(payload["token"].as_str().unwrap_or(""))
                .map_err(|_| Error::Protocol("invalid LAN token".into()))?
        );
        let token_bytes: [u8; 32] = token.as_slice().try_into()
            .map_err(|_| Error::Protocol("invalid LAN token length".into()))?;
        Ok(Self { addresses, id: id.to_owned(), token: Zeroizing::new(token_bytes) })
    }

    async fn open(&self, address: SocketAddrV4, offset: u64, size: u64) -> Result<Answer> {
        time::timeout(CONNECT_TIMEOUT, self.request(address, offset, size)).await
            .unwrap_or_else(|_| Err(Error::Timeout("LAN connection".into())))
    }

    async fn request(&self, address: SocketAddrV4, offset: u64, size: u64) -> Result<Answer> {
        let broken = |error: &dyn std::fmt::Display| Error::Transport(error.to_string());
        // Connect directly to validated numeric address: no DNS, proxy, or
        // redirects. The relay's token is never sent as a request header.
        let socket = TcpStream::connect(address).await.map_err(|e| broken(&e))?;
        let (mut sender, connection) = http1::handshake(TokioIo::new(socket)).await.map_err(|e| broken(&e))?;
        let guard = AbortConnection(tokio::spawn(async move { let _ = connection.await; }));
        let mut nonce = [0; 24];
        OsRng.fill_bytes(&mut nonce);
        let auth = mac(&*self.token, &nonce, offset).finalize().into_bytes();
        let request = Request::builder().method(Method::GET)
            .uri(format!("/download/{}", self.id))
            .header(HOST, address.to_string())
            .header("x-transfer-nonce", URL_SAFE_NO_PAD.encode(nonce))
            .header("x-transfer-offset", offset.to_string())
            .header("x-transfer-auth", URL_SAFE_NO_PAD.encode(auth))
            .body(Empty::<Bytes>::new()).map_err(|_| Error::Protocol("invalid LAN HTTP request".into()))?;
        let response = sender.send_request(request).await.map_err(|e| broken(&e))?;
        let headers = response.headers();
        let length = headers.get(CONTENT_LENGTH).and_then(|h| h.to_str().ok()).and_then(|s| s.parse::<u64>().ok())
            .filter(|length| (1..=(size - offset).min(MAX_SEGMENT)).contains(length));
        match length {
            Some(length) if response.status() == StatusCode::OK && !headers.contains_key(TRANSFER_ENCODING)
                && headers.get(CONTENT_ENCODING).is_none_or(|h| h == "identity") =>
                Ok(Answer { _guard: guard, nonce, length, body: response.into_body() }),
            _ => Err(Error::Protocol("invalid LAN HTTP response".into())),
        }
    }

    /// Appends the file from `offset` on. `file` has to end there. `saved` hears
    /// how much of the whole file the system has taken, also before an error.
    /// `Error::Io` always comes from this device's own file.
    pub async fn download(
        &self, file: &mut File, mut offset: u64, size: u64, read_timeout: Duration,
        saved: &mut impl FnMut(u64),
    ) -> Result<()> {
        while offset < size {
            // The first address that answers correctly wins. An address may also
            // belong to an unrelated device in the receiver's own network.
            let mut attempts: FuturesUnordered<_> = self.addresses.iter().map(|address| self.open(*address, offset, size)).collect();
            let mut failure = Error::Transport("no LAN address".into());
            let mut answer = loop {
                match attempts.next().await {
                    Some(Ok(opened)) => break opened,
                    Some(Err(error)) => failure = error,
                    None => return Err(failure),
                }
            };
            drop(attempts);
            let mut cipher = cipher(&self.token, &answer.nonce);
            let mut buffer = Vec::with_capacity(WRITE_SIZE + CHUNK_SIZE);
            while answer.length > 0 {
                let frame = match time::timeout(read_timeout, answer.body.frame()).await {
                    Ok(Some(Ok(frame))) => frame.into_data().map_err(|_| Error::Protocol("unexpected LAN trailers".into())),
                    Ok(Some(Err(error))) => Err(Error::Transport(error.to_string())),
                    Ok(None) => Err(Error::Transport("the LAN connection ended early".into())),
                    Err(_) => Err(Error::Timeout("LAN body".into())),
                };
                let bytes = match frame {
                    Ok(bytes) if bytes.len() as u64 <= answer.length => bytes,
                    failure => {
                        // What arrived before the interruption is still good.
                        append(file, &mut buffer, &mut offset, saved).await?;
                        return Err(failure.err().unwrap_or_else(|| Error::Protocol("LAN data exceeds its length".into())));
                    }
                };
                answer.length -= bytes.len() as u64;
                let start = buffer.len();
                buffer.extend_from_slice(&bytes);
                cipher.apply_keystream(&mut buffer[start..]);
                if buffer.len() >= WRITE_SIZE || answer.length == 0 {
                    append(file, &mut buffer, &mut offset, saved).await?;
                }
            }
        }
        Ok(())
    }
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
    use super::*;
    use sha2::Digest;
    use tokio::fs::{self, OpenOptions};
    fn hex(bytes: &[u8]) -> String { bytes.iter().map(|b| format!("{b:02x}")).collect() }

    #[test]
    fn crypto_vectors() {
        let key: [u8; 32] = std::array::from_fn(|i| i as u8);
        let nonce: [u8; 24] = std::array::from_fn(|i| i as u8);
        let mut data: Vec<u8> = (0..80).collect();
        let mut stream = cipher(&key, &nonce);
        stream.apply_keystream(&mut data[..17]);
        stream.apply_keystream(&mut data[17..]);
        assert_eq!(hex(&data), "e53b63cdf554ee13090f77e836d2ce2180ba324075a18d4487c365157faca26248dacc75ede72a1ebe277374128a42b8a835e2bfce47b851f3664c50b833f820de834d3cd497cbe97b0d6c85871fe6a7");
        assert_eq!(hex(&mac(&key, &nonce, 1 << 33).finalize().into_bytes()), "7a4c19cebdd46893811f2f5c0efb7c1dc1906d03f1e51301b78cb0743fe499dd");
    }

    #[test]
    fn rejects_non_lan_addresses_and_mismatched_hash() {
        for bad in ["127.0.0.1:80","169.254.169.254:80","8.8.8.8:80","192.168.1.1:0","localhost:80","[::1]:80"] {
            assert!(private_address(bad).is_err(), "{bad}");
        }
        assert!(private_address("192.168.1.1:80").is_ok());
        let payload = json!({"transferId":"a", "addresses":["192.168.1.1:80"],
            "sha256":"a".repeat(64),"token":URL_SAFE_NO_PAD.encode([7u8;32])});
        assert!(LanOffer::parse(&payload,"a",&"b".repeat(64)).is_err());
        assert!(LanOffer::parse(&payload,"a",&"a".repeat(64)).is_ok());
        for addresses in [json!([]), json!(["8.8.8.8:80"]), json!(vec!["192.168.1.1:80"; 9]), json!("192.168.1.1:80")] {
            let mut bad = payload.clone();
            bad["addresses"] = addresses;
            assert!(LanOffer::parse(&bad,"a",&"a".repeat(64)).is_err(), "{bad}");
        }
    }

    async fn source(root: &std::path::Path, size: usize) -> (PathBuf, Vec<u8>, String) {
        let data: Vec<u8> = (0..size).map(|i| (i % 251) as u8).collect();
        let path = root.join("source");
        fs::write(&path, &data).await.unwrap();
        let digest = format!("{:x}", Sha256::digest(&data));
        (path, data, digest)
    }

    // Test-only loopback listener; production parsing/bind forbids this.
    async fn loopback() -> TcpListener { TcpListener::bind("127.0.0.1:0").await.unwrap() }

    fn offer(server: &LanServer, addresses: Vec<SocketAddrV4>) -> LanOffer {
        LanOffer { addresses, id: "test".into(),
            token: Zeroizing::new(URL_SAFE_NO_PAD.decode(server.token.as_str()).unwrap().try_into().unwrap()) }
    }

    async fn target(root: &std::path::Path) -> File {
        OpenOptions::new().create(true).truncate(true).read(true).write(true).open(root.join("out")).await.unwrap()
    }

    const WAIT: Duration = Duration::from_secs(5);

    #[tokio::test]
    async fn streams_encrypted_bytes_in_segments_and_from_any_offset() {
        let root = tempfile::tempdir().unwrap();
        let (path, data, digest) = source(root.path(), 5 * CHUNK_SIZE + 77).await;
        let size = data.len() as u64;
        let server = LanServer::from_listeners(vec![loopback().await], "test", &path, size, &digest, 2 * CHUNK_SIZE as u64).unwrap();
        // A dead address and an unrelated server come first.
        let dead = loopback().await;
        let SocketAddr::V4(closed) = dead.local_addr().unwrap() else { unreachable!() };
        drop(dead);
        let stranger = loopback().await;
        let SocketAddr::V4(silent) = stranger.local_addr().unwrap() else { unreachable!() };
        let offer = offer(&server, vec![closed, silent, server.addresses[0]]);
        let mut file = target(root.path()).await;
        let wrong = LanOffer { addresses: server.addresses.clone(), id: "test".into(), token: Zeroizing::new([9; 32]) };
        assert!(wrong.download(&mut file, 0, size, WAIT, &mut |_| {}).await.is_err());

        let mut saved = Vec::new();
        offer.download(&mut file, 0, size, WAIT, &mut |bytes| saved.push(bytes)).await.unwrap();
        assert_eq!(fs::read(root.path().join("out")).await.unwrap(), data);
        assert!(saved.is_sorted() && saved.last() == Some(&size), "{saved:?}");

        // Continues in the middle of the file with a new nonce.
        let start = CHUNK_SIZE as u64 + 5;
        file.set_len(start).await.unwrap();
        file.seek(SeekFrom::Start(start)).await.unwrap();
        offer.download(&mut file, start, size, WAIT, &mut |_| {}).await.unwrap();
        assert_eq!(fs::read(root.path().join("out")).await.unwrap(), data);
    }

    #[tokio::test]
    async fn refuses_a_changed_offset_and_a_repeated_nonce() {
        let root = tempfile::tempdir().unwrap();
        let (path, data, digest) = source(root.path(), 100).await;
        let server = LanServer::from_listeners(vec![loopback().await], "test", &path, data.len() as u64, &digest, MAX_SEGMENT).unwrap();
        let offer = offer(&server, server.addresses.clone());
        let nonce = [3u8; 24];
        let ask = |signed: u64, sent: u64| {
            let auth = URL_SAFE_NO_PAD.encode(mac(&*offer.token, &nonce, signed).finalize().into_bytes());
            let request = format!("GET /download/test HTTP/1.1\r\nhost: x\r\nx-transfer-nonce: {}\r\nx-transfer-offset: {sent}\r\nx-transfer-auth: {auth}\r\n\r\n",
                URL_SAFE_NO_PAD.encode(nonce));
            let address = server.addresses[0];
            async move {
                let mut socket = TcpStream::connect(address).await.unwrap();
                socket.write_all(request.as_bytes()).await.unwrap();
                let mut answer = Vec::new();
                socket.read_to_end(&mut answer).await.unwrap();
                String::from_utf8_lossy(&answer[9..12]).into_owned()
            }
        };
        assert_eq!(ask(0, 10).await, "403");
        assert_eq!(ask(100, 100).await, "403");
        assert_eq!(ask(10, 10).await, "200");
        assert_eq!(ask(10, 10).await, "409");
    }

    #[tokio::test]
    async fn keeps_what_arrived_before_an_interruption() {
        let root = tempfile::tempdir().unwrap();
        let (path, data, digest) = source(root.path(), 40 * CHUNK_SIZE).await;
        let size = data.len() as u64;
        let server = LanServer::from_listeners(vec![loopback().await], "test", &path, size, &digest, MAX_SEGMENT).unwrap();
        let offer = offer(&server, server.addresses.clone());
        let mut server = Some(server);
        let mut file = target(root.path()).await;
        let mut saved = 0;
        let result = offer.download(&mut file, 0, size, WAIT, &mut |bytes| { saved = bytes; server.take(); }).await;
        assert!(matches!(result, Err(Error::Transport(_))), "{result:?}");
        let partial = fs::read(root.path().join("out")).await.unwrap();
        assert!(saved > 0 && saved < size && partial.len() as u64 == saved);
        assert!(data.starts_with(&partial));
    }
}
