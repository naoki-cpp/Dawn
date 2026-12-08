//! # WebSocket Server — production client transport (ADR-0005, ADR-0007)
//!
//! The single WebSocket server / session implementation shared by both
//! binaries (`dawn-server --bin simulate`, `dawn-server --bin sector-node`).
//! It owns:
//!   - Hello/Welcome handshake (assigns and announces a PlayerId)
//!   - InitialState + PlayerLoadout on connect
//!   - `PlayerSession` mapping a connection to its PlayerId / ShipId
//!   - `WsClientConnection`, the [`ClientConnection`] impl over a socket
//!
//! ## Protocol (ADR-0042)
//!
//! Every server -> client message (Hello/Welcome/Redirect/ServerFact/
//! ClientRequest/Market/InitialState/PlayerLoadout/AoiEnter/AoiLeave/
//! PositionSnap) travels as a binary WebSocket frame, postcard-encoded via the
//! [`ClientMessage`]/[`ServerMessage`] envelope in `dawn-protocol` (ADR-0042
//! stages 1-2c). There is no more ad-hoc JSON text path. One WebSocket frame
//! always carries exactly one message (no length-prefix framing needed;
//! WebSocket already delimits frames).
//!
//! ```text
//! Client → Server:  ClientMessage::Hello           (binary, postcard)
//! Server → Client:  ServerMessage::Welcome         (binary, postcard)
//! Server → Client:  ServerMessage::InitialState(..) (binary, postcard)
//! Server → Client:  ServerMessage::Fact(..)       (binary, postcard stream)
//! Client → Server:  ClientMessage::Command(..)     (binary, postcard)
//! Client → Server:  ClientMessage::Market(..)      (binary, postcard)
//! ```

use crate::client_connection::{ClientConnection, ConnectionError};
use dawn_core::{ClientRequest, PlayerId, ShipId};
use dawn_protocol::{
    ClientMessage, InitialStateWire, MarketCommandWire, PlayerLoadoutWire, ResumeTicket,
    ServerFact, ServerMessage,
};
use futures_util::{
    stream::{SplitSink, SplitStream},
    Sink, SinkExt, Stream, StreamExt,
};
use std::fmt::Display;
use std::net::SocketAddr;
use std::sync::Arc;
use subtle::ConstantTimeEq;
use tokio::{
    net::{TcpListener, TcpStream, ToSocketAddrs},
    sync::{mpsc, watch, Notify, OwnedSemaphorePermit, Semaphore},
    time::{sleep, timeout, timeout_at, Duration, Instant},
};
use tokio_tungstenite::{
    accept_async_with_config, accept_hdr_async_with_config, tungstenite::Message, WebSocketStream,
};

const CLIENT_MESSAGE_LIMIT: usize = 64 * 1024;
const HANDSHAKE_LIMIT: usize = 8;
const HANDOFF_TIMEOUT: Duration = Duration::from_secs(5);

fn client_socket_config() -> tokio_tungstenite::tungstenite::protocol::WebSocketConfig {
    tokio_tungstenite::tungstenite::protocol::WebSocketConfig::default()
        .max_message_size(Some(CLIENT_MESSAGE_LIMIT))
        .max_frame_size(Some(CLIENT_MESSAGE_LIMIT))
}

/// Admission-only bearer tokens for a disposable native-client playtest.
/// Tokens do not select a PlayerId and never replace a ResumeTicket.
pub struct InviteAccess {
    tokens: Vec<String>,
}

#[cfg(test)]
mod invite_tests {
    use super::*;
    use tokio_tungstenite::tungstenite::{client::IntoClientRequest, http::HeaderMap};

    fn access() -> InviteAccess {
        InviteAccess::parse(&format!("[\"{}\",\"{}\"]", "a".repeat(64), "b".repeat(64))).unwrap()
    }

    #[test]
    fn invite_configuration_is_bounded_validated_and_redacted() {
        for value in ["", "[]", "[1]", "[\"short\"]", "not json"] {
            assert!(InviteAccess::parse(value).is_err());
        }
        let token = "a".repeat(64);
        assert!(InviteAccess::parse(&format!("[\"{token}\",\"{token}\"]")).is_err());
        assert!(
            InviteAccess::parse(&serde_json::to_string(&vec![token.clone(); 17]).unwrap()).is_err()
        );
        assert!(InviteAccess::parse(&format!("[\"{}\"]", "g".repeat(64))).is_err());
        assert!(!format!("{:?}", access()).contains(&token));
    }

    #[test]
    fn authorization_requires_exactly_one_complete_bearer_token() {
        let access = access();
        let mut headers = HeaderMap::new();
        assert!(!access.allows(&headers));
        for token in ["a".repeat(63), "c".repeat(64), "a".repeat(65)] {
            headers.insert("authorization", format!("Bearer {token}").parse().unwrap());
            assert!(!access.allows(&headers));
        }
        for token in ["a".repeat(64), "b".repeat(64)] {
            headers.insert("authorization", format!("Bearer {token}").parse().unwrap());
            assert!(access.allows(&headers));
        }
        headers.append(
            "authorization",
            format!("Bearer {}", "a".repeat(64)).parse().unwrap(),
        );
        assert!(!access.allows(&headers));
    }

    #[tokio::test]
    async fn invited_upgrade_rejects_before_hello_and_allows_valid_binary_hello() {
        for token in [
            None,
            Some("c".repeat(64)),
            Some("a".repeat(64)),
            Some("b".repeat(64)),
        ] {
            let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let addr = listener.local_addr().unwrap();
            let server = tokio::spawn(async move {
                let (stream, peer) = listener.accept().await.unwrap();
                WsServer::accept_invited_handshake_request(stream, peer, &access()).await
            });
            let mut request = format!("ws://{addr}").into_client_request().unwrap();
            if let Some(token) = &token {
                request
                    .headers_mut()
                    .insert("authorization", format!("Bearer {token}").parse().unwrap());
            }
            let connection = tokio_tungstenite::connect_async(request).await;
            let allowed = token
                .as_ref()
                .is_some_and(|token| token.starts_with('a') || token.starts_with('b'));
            if allowed {
                let (mut client, _) = connection.unwrap();
                client
                    .send(Message::Binary(
                        ClientMessage::Hello(dawn_protocol::HelloMessage { resume: None })
                            .encode()
                            .unwrap()
                            .into(),
                    ))
                    .await
                    .unwrap();
                assert!(server.await.unwrap().unwrap().resume.is_none());
            } else {
                let Err(tokio_tungstenite::tungstenite::Error::Http(response)) = connection else {
                    panic!("expected HTTP rejection");
                };
                assert_eq!(response.status().as_u16(), 401);
                assert!(server.await.unwrap().is_err());
            }
        }
    }

    #[tokio::test]
    async fn invited_connection_rejects_an_oversized_hello_frame() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            let (stream, peer) = listener.accept().await.unwrap();
            WsServer::accept_invited_handshake_request(stream, peer, &access()).await
        });
        let mut request = format!("ws://{addr}").into_client_request().unwrap();
        request.headers_mut().insert(
            "authorization",
            format!("Bearer {}", "a".repeat(64)).parse().unwrap(),
        );
        let (mut client, _) = tokio_tungstenite::connect_async(request).await.unwrap();
        let _ = client
            .send(Message::Binary(vec![0; CLIENT_MESSAGE_LIMIT + 1].into()))
            .await;
        assert!(timeout(Duration::from_secs(5), server)
            .await
            .unwrap()
            .unwrap()
            .is_err());
    }
}

impl std::fmt::Debug for InviteAccess {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("InviteAccess")
            .field("count", &self.tokens.len())
            .finish()
    }
}

impl InviteAccess {
    /// Parse 1..=16 distinct 32-byte hexadecimal tokens from a JSON array.
    /// Generate each token with a cryptographically secure random generator.
    ///
    /// # Errors
    /// Rejects oversized JSON, empty/oversized lists, malformed tokens and duplicates.
    /// Errors never echo the configuration or tokens.
    ///
    /// ```
    /// use dawn_server::ws_server::InviteAccess;
    /// assert!(InviteAccess::parse("[]").is_err());
    /// ```
    pub fn parse(value: &str) -> anyhow::Result<Self> {
        anyhow::ensure!(value.len() <= 2048, "invite configuration is too large");
        let tokens: Vec<String> = serde_json::from_str(value)
            .map_err(|_| anyhow::anyhow!("invite configuration must be a JSON string array"))?;
        anyhow::ensure!(
            !tokens.is_empty() && tokens.len() <= 16,
            "configure 1..=16 invites"
        );
        for (index, token) in tokens.iter().enumerate() {
            anyhow::ensure!(
                token.len() == 64 && token.bytes().all(|b| b.is_ascii_hexdigit()),
                "each invite must be 64 hexadecimal characters"
            );
            anyhow::ensure!(!tokens[..index].contains(token), "duplicate invite");
        }
        Ok(Self { tokens })
    }

    fn allows(&self, headers: &tokio_tungstenite::tungstenite::http::HeaderMap) -> bool {
        let mut values = headers.get_all("authorization").iter();
        let Some(value) = values.next().and_then(|value| value.to_str().ok()) else {
            return false;
        };
        if values.next().is_some() {
            return false;
        }
        let Some(token) = value
            .strip_prefix("Bearer ")
            .filter(|token| token.len() == 64)
        else {
            return false;
        };
        // Do not compare only a matching prefix or exit on its first mismatch.
        bool::from(
            self.tokens
                .iter()
                .fold(subtle::Choice::from(0), |allowed, expected| {
                    allowed | expected.as_bytes().ct_eq(token.as_bytes())
                }),
        )
    }
}

/// Postcard-encode a [`ServerMessage`] and wrap it as a binary WS frame.
fn server_message_frame(msg: &ServerMessage) -> Result<Message, ConnectionError> {
    msg.encode()
        .map(|bytes| Message::Binary(bytes.into()))
        .map_err(|error| ConnectionError::Encoding(error.to_string()))
}

// ── WsClientConnection ────────────────────────────────────────────────────────

/// Cap on how many parsed commands a single connection may have queued
/// waiting for the tick loop to drain them. At `TICK_MS` = 100ms this is
/// several seconds of buffer even under total starvation -- generous for a
/// normal player, but bounded, so a client sending commands faster than the
/// server drains them applies TCP backpressure (the read task's `.await` on
/// `send` stalls) instead of growing server memory without limit
/// (security-review.md SEC-4).
const COMMAND_QUEUE_CAP: usize = 256;

// Count and payload-byte limits cover queued frames and the writer's in-flight
// payload (the count limit excludes that one in-flight frame).
const OUTBOUND_FRAME_CAP: usize = 4096;
const OUTBOUND_BYTE_CAP: usize = 16 * 1024 * 1024;
const WRITE_TIMEOUT: Duration = Duration::from_secs(5);

#[derive(Debug)]
struct QueuedFrame {
    message: Message,
    _bytes: OwnedSemaphorePermit,
}

/// One ordered outbound stream. Overflow makes the entire connection unusable,
/// rather than leaving a client connected with an incomplete event history.
#[derive(Debug, Clone)]
struct OutboundQueue {
    tx: mpsc::Sender<QueuedFrame>,
    bytes: Arc<Semaphore>,
    abort: watch::Sender<bool>,
}

impl OutboundQueue {
    fn new(frame_cap: usize, byte_cap: usize) -> (Self, mpsc::Receiver<QueuedFrame>) {
        let (tx, rx) = mpsc::channel(frame_cap);
        let (abort, _) = watch::channel(false);
        (
            Self {
                tx,
                bytes: Arc::new(Semaphore::new(byte_cap)),
                abort,
            },
            rx,
        )
    }

    fn is_closed(&self) -> bool {
        *self.abort.borrow() || self.tx.is_closed()
    }

    fn abort(&self) {
        self.abort.send_replace(true);
    }

    fn enqueue(&self, message: Message) -> bool {
        if self.is_closed() {
            return false;
        }
        let Ok(len) = u32::try_from(message.len()) else {
            self.abort();
            return false;
        };
        let Ok(bytes) = Arc::clone(&self.bytes).try_acquire_many_owned(len) else {
            self.abort();
            return false;
        };
        if self
            .tx
            .try_send(QueuedFrame {
                message,
                _bytes: bytes,
            })
            .is_err()
        {
            self.abort();
            return false;
        }
        true
    }
}

#[derive(Debug)]
pub struct WsClientConnection {
    outbound: OutboundQueue,
    reader_task: tokio::task::JoinHandle<()>,
    drain_deadline: Arc<Notify>,
    request_rx: mpsc::Receiver<ClientRequest>,
    market_command_rx: mpsc::Receiver<MarketCommandWire>,
}

impl WsClientConnection {
    /// Send a [`ServerMessage`] as a postcard-encoded binary frame
    /// (ADR-0042: every server -> client message, now that stage 2c folded
    /// in the last ad-hoc JSON messages).
    pub fn send_message(&self, msg: &ServerMessage) -> bool {
        self.enqueue_message(msg).is_ok()
    }

    fn enqueue_message(&self, msg: &ServerMessage) -> Result<(), ConnectionError> {
        if self.outbound.is_closed() {
            return Err(ConnectionError::Disconnected);
        }
        let frame = match server_message_frame(msg) {
            Ok(frame) => frame,
            Err(error) => {
                self.outbound.abort();
                return Err(error);
            }
        };
        if self.outbound.enqueue(frame) {
            Ok(())
        } else {
            Err(ConnectionError::Disconnected)
        }
    }
}

impl Drop for WsClientConnection {
    fn drop(&mut self) {
        // Stop the reader even if it is blocked by an inbound queue. Dropping
        // the remaining senders lets the writer drain a normal final Redirect.
        // Overflow uses the separate abort signal and never drains a bad stream.
        self.reader_task.abort();
        self.drain_deadline.notify_one();
    }
}

impl ClientConnection for WsClientConnection {
    fn send_facts(&self, facts: &[ServerFact]) -> Result<(), ConnectionError> {
        for fact in facts {
            self.enqueue_message(&ServerMessage::Fact(fact.clone()))?;
        }
        Ok(())
    }

    fn try_recv_request(&mut self) -> Option<ClientRequest> {
        if self.outbound.is_closed() {
            return None;
        }
        self.request_rx.try_recv().ok()
    }

    fn try_recv_market_command(&mut self) -> Option<MarketCommandWire> {
        if self.outbound.is_closed() {
            return None;
        }
        self.market_command_rx.try_recv().ok()
    }
}

// ── PlayerSession ─────────────────────────────────────────────────────────────

/// One player connection: holds its PlayerId, ShipId, and connection.
#[derive(Debug)]
pub struct PlayerSession {
    pub player_id: PlayerId,
    pub ship_id: ShipId,
    pub resume_ticket: ResumeTicket,
    pub conn: WsClientConnection,
}

// ── HandshakeRequest ─────────────────────────────────────────────────────────

type WsSink = SplitSink<WebSocketStream<TcpStream>, Message>;
type WsSource = SplitStream<WebSocketStream<TcpStream>>;

pub struct HandshakeRequest {
    pub peer_addr: SocketAddr,
    pub resume: Option<ResumeTicket>,
    deadline: Instant,
    ws_sink: WsSink,
    ws_source: WsSource,
}

impl std::fmt::Debug for HandshakeRequest {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("HandshakeRequest")
            .field("peer_addr", &self.peer_addr)
            .field("resume", &self.resume)
            .finish_non_exhaustive()
    }
}

impl HandshakeRequest {
    /// True once the post-Hello admission/write deadline has elapsed.
    pub fn is_expired(&self) -> bool {
        Instant::now() >= self.deadline
    }

    pub async fn complete(
        self,
        player_id: PlayerId,
        ship_id: ShipId,
        resume_ticket: ResumeTicket,
        initial_state: InitialStateWire,
        player_loadout: Option<PlayerLoadoutWire>,
    ) -> anyhow::Result<PlayerSession> {
        let Self {
            peer_addr,
            mut ws_sink,
            ws_source,
            deadline,
            ..
        } = self;

        let (outbound, event_rx) = OutboundQueue::new(OUTBOUND_FRAME_CAP, OUTBOUND_BYTE_CAP);
        let (request_tx, request_rx) = mpsc::channel::<ClientRequest>(COMMAND_QUEUE_CAP);
        let (market_command_tx, market_command_rx) =
            mpsc::channel::<MarketCommandWire>(COMMAND_QUEUE_CAP);

        send_handoff(
            &mut ws_sink,
            deadline,
            [
                Some(ServerMessage::Welcome {
                    player_id: player_id.raw(),
                    ship_id: ship_id.raw(),
                    resume_ticket,
                }),
                Some(ServerMessage::InitialState(initial_state)),
                player_loadout.map(ServerMessage::PlayerLoadout),
            ],
        )
        .await?;

        let drain_deadline = Arc::new(Notify::new());
        tokio::spawn(write_outbound(
            ws_sink,
            event_rx,
            outbound.abort.clone(),
            Arc::clone(&drain_deadline),
            WRITE_TIMEOUT,
        ));
        let reader_task = tokio::spawn(read_inbound(
            ws_source,
            outbound.clone(),
            request_tx,
            market_command_tx,
            peer_addr,
        ));

        let conn = WsClientConnection {
            outbound,
            reader_task,
            drain_deadline,
            request_rx,
            market_command_rx,
        };
        println!(
            "[WsServer] {peer_addr} handshake complete: {player_id} ship={}",
            ship_id.raw()
        );
        Ok(PlayerSession {
            player_id,
            ship_id,
            resume_ticket,
            conn,
        })
    }
}

// One absolute deadline covers queue waiting, admission preparation, and all
// initial writes. No reader/writer task starts until the entire handoff succeeds.
async fn send_handoff<S>(
    sink: &mut S,
    deadline: Instant,
    messages: [Option<ServerMessage>; 3],
) -> anyhow::Result<()>
where
    S: Sink<Message, Error = tokio_tungstenite::tungstenite::Error> + Unpin,
{
    anyhow::ensure!(
        Instant::now() < deadline,
        "client admission deadline elapsed"
    );
    timeout_at(deadline, async {
        for message in messages.into_iter().flatten() {
            sink.send(server_message_frame(&message)?).await?;
        }
        Ok::<(), anyhow::Error>(())
    })
    .await
    .map_err(|_| anyhow::anyhow!("client admission deadline elapsed"))??;
    anyhow::ensure!(
        Instant::now() < deadline,
        "client admission deadline elapsed"
    );
    Ok(())
}

// The socket halves are generic only so tests can run the real tasks over a
// bounded in-memory duplex WebSocket without relying on OS socket buffers.
async fn write_outbound<S: Sink<Message> + Unpin>(
    mut sink: S,
    mut rx: mpsc::Receiver<QueuedFrame>,
    abort: watch::Sender<bool>,
    drain_deadline: Arc<Notify>,
    write_timeout: Duration,
) {
    let mut signal = abort.subscribe();
    tokio::select! {
        biased;
        _ = signal.wait_for(|aborted| *aborted) => {}
        () = async {
            drain_deadline.notified().await;
            sleep(write_timeout).await;
        } => {}
        () = async {
            while let Some(QueuedFrame { message, _bytes }) = rx.recv().await {
                let closing = matches!(message, Message::Close(_));
                if !matches!(timeout(write_timeout, sink.send(message)).await, Ok(Ok(()))) {
                    return;
                }
                if closing {
                    break;
                }
            }
            let _ = timeout(write_timeout, sink.close()).await;
        } => {}
    }
    // Wake the reader even if its inbound send is blocked.
    abort.send_replace(true);
}

async fn read_inbound<S>(
    mut source: S,
    outbound: OutboundQueue,
    request_tx: mpsc::Sender<ClientRequest>,
    market_command_tx: mpsc::Sender<MarketCommandWire>,
    peer_addr: SocketAddr,
) where
    S: Stream<Item = Result<Message, tokio_tungstenite::tungstenite::Error>> + Unpin,
{
    let mut signal = outbound.abort.subscribe();
    tokio::select! {
        biased;
        _ = signal.wait_for(|aborted| *aborted) => {}
        () = async {
            while let Some(Ok(msg)) = source.next().await {
                if let Message::Binary(bytes) = msg {
                    match ClientMessage::decode(&bytes) {
                        Ok(ClientMessage::Command(request)) => {
                            if request_tx.send(request).await.is_err() {
                                break;
                            }
                        }
                        Ok(ClientMessage::Market(market_command)) => {
                            if market_command_tx.send(market_command).await.is_err() {
                                break;
                            }
                        }
                        Ok(ClientMessage::Hello(_)) => {}
                        Err(error) => {
                            let rejection = ServerMessage::ClientRequestRejected(error.rejection());
                            if let Ok(frame) = server_message_frame(&rejection) {
                                if outbound.enqueue(frame) {
                                    outbound.enqueue(Message::Close(None));
                                }
                            } else {
                                outbound.abort();
                            }
                            return;
                        }
                    }
                }
            }
            outbound.abort();
            println!("[WsServer] {peer_addr} disconnected");
        } => {}
    }
}

impl PlayerSession {
    /// Whether the socket can no longer accept a complete outbound stream.
    pub fn is_closed(&self) -> bool {
        self.conn.outbound.is_closed()
    }

    /// Send projected facts to this client. Returns false on send failure.
    pub fn send_facts(&self, facts: &[ServerFact]) -> bool {
        self.conn.send_facts(facts).is_ok()
    }

    /// Pull one pending request, if any.
    pub fn try_recv_request(&mut self) -> Option<ClientRequest> {
        self.conn.try_recv_request()
    }

    /// Pull one pending Market request, if any.
    pub fn try_recv_market_command(&mut self) -> Option<MarketCommandWire> {
        self.conn.try_recv_market_command()
    }

    /// Send a [`ServerMessage`] as a postcard-encoded binary frame
    /// (ADR-0042 -- e.g. `Redirect` on cross-node Sector Transit,
    /// `PlayerLoadout` after Fit/Unfit ADR-0032, `AoiEnter`/`AoiLeave`/
    /// `PositionSnap`).
    pub fn send_message(&self, msg: &ServerMessage) -> bool {
        self.conn.send_message(msg)
    }
}

// ── WsServer ─────────────────────────────────────────────────────────────────

#[derive(Debug)]
pub struct WsServer {
    listener: TcpListener,
}

impl WsServer {
    /// Bind the listener. `addr` accepts either a `&str` ("127.0.0.1:7878") or a
    /// `SocketAddr` — both binaries pass one or the other.
    pub async fn bind<A: ToSocketAddrs + Display>(addr: A) -> anyhow::Result<Self> {
        let listener = TcpListener::bind(&addr).await?;
        println!("[WsServer] listening on ws://{addr}");
        Ok(Self { listener })
    }

    /// Try to accept a new connection without blocking; returns `None` at once
    /// if none is pending.
    pub async fn try_accept_raw(&self) -> Option<(TcpStream, SocketAddr)> {
        timeout(Duration::from_millis(0), self.listener.accept())
            .await
            .ok()
            .and_then(|r| r.ok())
    }

    /// Start bounded ingress shared by local, invited and physical-Sector servers.
    ///
    /// Each received request carries a permit that the runtime must retain until
    /// its admission attempt has been resolved (or the request is refused).
    /// Dropping the receiver stops accepting new connections.
    pub fn accept_requests(
        self: Arc<Self>,
        access: Option<Arc<InviteAccess>>,
    ) -> mpsc::Receiver<(HandshakeRequest, OwnedSemaphorePermit)> {
        let (tx, rx) = mpsc::channel(HANDSHAKE_LIMIT);
        tokio::spawn(async move {
            let handshakes = Arc::new(Semaphore::new(HANDSHAKE_LIMIT));
            while !tx.is_closed() {
                if let Some((stream, addr)) = self.try_accept_raw().await {
                    let Ok(permit) = Arc::clone(&handshakes).try_acquire_owned() else {
                        drop(stream);
                        continue;
                    };
                    let access = access.clone();
                    let tx = tx.clone();
                    tokio::spawn(async move {
                        let result = match access.as_deref() {
                            Some(access) => {
                                Self::accept_invited_handshake_request(stream, addr, access).await
                            }
                            None => Self::accept_handshake_request(stream, addr).await,
                        };
                        match result {
                            Ok(request) => {
                                let _ = tx.try_send((request, permit));
                            }
                            Err(error) if access.is_none() => {
                                eprintln!("[WsServer] handshake request failed: {error}");
                            }
                            // Public denials must not create an anonymous log-flood path.
                            Err(_) => {}
                        }
                    });
                }
                sleep(Duration::from_millis(50)).await;
            }
        });
        rx
    }

    /// Run the Hello/Welcome handshake and return a `PlayerSession`.
    ///
    /// # Flow
    /// 1. WebSocket upgrade
    /// 2. Wait for the Hello message (3s timeout)
    /// 3. Send Welcome + InitialState (+ PlayerLoadout) within the post-Hello deadline
    /// 4. Return the `PlayerSession`
    pub async fn handshake(
        stream: TcpStream,
        peer_addr: SocketAddr,
        player_id: PlayerId,
        ship_id: ShipId,
        resume_ticket: ResumeTicket,
        initial_state: InitialStateWire,
        player_loadout: Option<PlayerLoadoutWire>,
    ) -> anyhow::Result<PlayerSession> {
        let request = Self::accept_handshake_request(stream, peer_addr).await?;
        request
            .complete(
                player_id,
                ship_id,
                resume_ticket,
                initial_state,
                player_loadout,
            )
            .await
    }

    /// Upgrade a socket and read the client Hello without committing to a
    /// player identity yet. Callers can inspect `resume` before completing the
    /// handshake with Welcome + InitialState.
    pub async fn accept_handshake_request(
        stream: TcpStream,
        peer_addr: SocketAddr,
    ) -> anyhow::Result<HandshakeRequest> {
        let ws_stream = timeout(
            Duration::from_secs(3),
            accept_async_with_config(stream, Some(client_socket_config())),
        )
        .await??;
        Self::read_hello(ws_stream, peer_addr).await
    }

    /// Reject missing/invalid invite credentials before WebSocket upgrade or Hello.
    ///
    /// # Errors
    /// Returns an error for unauthorized HTTP upgrade, invalid/oversized frames,
    /// or an upgrade/Hello that exceeds its separate three-second deadline.
    // Tungstenite's callback requires an unboxed HTTP ErrorResponse.
    #[allow(clippy::result_large_err)]
    pub async fn accept_invited_handshake_request(
        stream: TcpStream,
        peer_addr: SocketAddr,
        access: &InviteAccess,
    ) -> anyhow::Result<HandshakeRequest> {
        use tokio_tungstenite::tungstenite::handshake::server::{ErrorResponse, Request, Response};
        let upgrade = accept_hdr_async_with_config(
            stream,
            |request: &Request, response: Response| {
                if access.allows(request.headers()) {
                    Ok(response)
                } else {
                    let mut denied = ErrorResponse::new(Some("Unauthorized".into()));
                    *denied.status_mut() =
                        tokio_tungstenite::tungstenite::http::StatusCode::UNAUTHORIZED;
                    Err(denied)
                }
            },
            Some(client_socket_config()),
        );
        let ws_stream = timeout(Duration::from_secs(3), upgrade).await??;
        Self::read_hello(ws_stream, peer_addr).await
    }

    async fn read_hello(
        ws_stream: WebSocketStream<TcpStream>,
        peer_addr: SocketAddr,
    ) -> anyhow::Result<HandshakeRequest> {
        let (ws_sink, mut ws_source) = ws_stream.split();

        // Wait for Hello (3s timeout, binary ClientMessage envelope -- ADR-0042).
        let hello_result = timeout(Duration::from_secs(3), async {
            while let Some(Ok(msg)) = ws_source.next().await {
                if let Message::Binary(bytes) = msg {
                    if let Ok(ClientMessage::Hello(hello)) = ClientMessage::decode(&bytes) {
                        return Some(hello);
                    }
                }
            }
            None
        })
        .await;

        let hello = match hello_result {
            Ok(Some(hello)) => hello,
            _ => anyhow::bail!("Hello timeout or not received from {peer_addr}"),
        };

        Ok(HandshakeRequest {
            peer_addr,
            resume: hello.resume,
            deadline: Instant::now() + HANDOFF_TIMEOUT,
            ws_sink,
            ws_source,
        })
    }
}

#[cfg(test)]
mod outbound_tests {
    use super::*;

    fn frame(size: usize) -> Message {
        Message::Binary(vec![0; size].into())
    }

    #[test]
    fn frame_count_overflow_permanently_closes_connection() {
        let (queue, mut rx) = OutboundQueue::new(2, 100);
        let reader = queue.clone();
        assert!(queue.enqueue(frame(1)));
        assert!(queue.enqueue(frame(2)));
        assert!(!queue.enqueue(frame(3)));
        assert!(reader.is_closed());
        assert_eq!(rx.try_recv().unwrap().message.len(), 1);
        assert_eq!(rx.try_recv().unwrap().message.len(), 2);
        assert!(!reader.enqueue(frame(1)));
    }

    #[test]
    fn byte_limit_includes_in_flight_payload_and_releases_on_drop() {
        let (queue, mut rx) = OutboundQueue::new(4, 10);
        assert!(queue.enqueue(frame(6)));
        let in_flight = rx.try_recv().unwrap();
        assert!(queue.enqueue(frame(4)));
        drop(in_flight);
        assert!(queue.enqueue(frame(6)));
        assert!(!queue.enqueue(frame(1)));
        assert!(queue.is_closed());
    }

    #[test]
    fn single_oversized_frame_aborts_without_queueing_it() {
        let (queue, mut rx) = OutboundQueue::new(4, 10);
        assert!(!queue.enqueue(frame(11)));
        assert!(queue.is_closed());
        assert!(rx.try_recv().is_err());
    }

    #[tokio::test]
    async fn abort_is_visible_to_a_late_subscriber() {
        let (queue, _rx) = OutboundQueue::new(1, 10);
        assert!(queue.enqueue(frame(1)));
        assert!(!queue.enqueue(frame(1)));
        let mut signal = queue.abort.subscribe();
        assert!(*signal.wait_for(|aborted| *aborted).await.unwrap());
    }

    #[tokio::test]
    async fn normal_sender_drop_preserves_queued_frames_for_writer() {
        let (queue, mut rx) = OutboundQueue::new(2, 10);
        assert!(queue.enqueue(frame(1)));
        assert!(queue.enqueue(frame(2)));
        let signal = queue.abort.subscribe();
        drop(queue);
        assert_eq!(rx.recv().await.unwrap().message.len(), 1);
        assert_eq!(rx.recv().await.unwrap().message.len(), 2);
        assert!(rx.recv().await.is_none());
        assert!(!*signal.borrow());
    }

    type MemorySocket = WebSocketStream<tokio::io::DuplexStream>;

    async fn socket_pair() -> (MemorySocket, MemorySocket) {
        use tokio_tungstenite::tungstenite::protocol::Role;

        // A frame larger than this buffer cannot flush while the client is idle.
        let (server, client) = tokio::io::duplex(64);
        (
            WebSocketStream::from_raw_socket(server, Role::Server, None).await,
            WebSocketStream::from_raw_socket(client, Role::Client, None).await,
        )
    }

    fn test_peer() -> SocketAddr {
        SocketAddr::from(([127, 0, 0, 1], 0))
    }

    async fn join_task(task: tokio::task::JoinHandle<()>) {
        timeout(Duration::from_secs(2), task)
            .await
            .expect("socket task did not terminate")
            .unwrap();
    }

    #[tokio::test]
    async fn overflow_stops_both_socket_tasks_and_disables_input() {
        let (server, mut client) = socket_pair().await;
        let (sink, source) = server.split();
        let (outbound, rx) = OutboundQueue::new(2, 1024);
        let (request_tx, request_rx) = mpsc::channel(1);
        let (market_tx, market_command_rx) = mpsc::channel(1);
        let drain_deadline = Arc::new(Notify::new());
        let writer = tokio::spawn(write_outbound(
            sink,
            rx,
            outbound.abort.clone(),
            Arc::clone(&drain_deadline),
            WRITE_TIMEOUT,
        ));
        let reader_task = tokio::spawn(read_inbound(
            source,
            outbound.clone(),
            request_tx,
            market_tx,
            test_peer(),
        ));
        let mut conn = WsClientConnection {
            outbound,
            reader_task,
            drain_deadline,
            request_rx,
            market_command_rx,
        };
        assert!(conn.outbound.enqueue(frame(1024)));
        assert!(!conn.outbound.enqueue(frame(1)));
        join_task(writer).await;
        timeout(Duration::from_secs(2), &mut conn.reader_task)
            .await
            .expect("reader did not terminate")
            .unwrap();
        assert!(conn.outbound.is_closed());
        assert!(conn.try_recv_request().is_none());
        assert!(conn.try_recv_market_command().is_none());
        // The socket has no live server half left, even if partial bytes arrived.
        let _ = timeout(Duration::from_secs(2), client.next())
            .await
            .expect("client socket remained open");
    }

    #[tokio::test]
    async fn abort_cancels_reader_blocked_on_full_inbound_queue() {
        let (outbound, _rx) = OutboundQueue::new(1, 1024);
        let (request_tx, mut request_rx) = mpsc::channel(1);
        let (market_tx, _market_rx) = mpsc::channel(1);
        request_tx.send(ClientRequest::Stop).await.unwrap();
        let command = ClientMessage::Command(ClientRequest::Stop);
        let message = Message::Binary(command.encode().unwrap().into());
        let (observed_tx, observed_rx) = tokio::sync::oneshot::channel();
        // Signal when the production reader polls the second command. Its
        // bounded send then has to wait because the first is still queued.
        let mut observed_tx = Some(observed_tx);
        let mut message = Some(message);
        let source = futures_util::stream::poll_fn(move |_| {
            if let Some(message) = message.take() {
                observed_tx.take().unwrap().send(()).unwrap();
                std::task::Poll::Ready(Some(Ok(message)))
            } else {
                std::task::Poll::Pending
            }
        });
        let reader = tokio::spawn(read_inbound(
            source,
            outbound.clone(),
            request_tx,
            market_tx,
            test_peer(),
        ));
        timeout(Duration::from_secs(2), observed_rx)
            .await
            .unwrap()
            .unwrap();
        outbound.abort();
        join_task(reader).await;
        assert!(matches!(request_rx.recv().await, Some(ClientRequest::Stop)));
        assert!(request_rx.recv().await.is_none());
    }

    #[tokio::test]
    async fn session_drop_delivers_queued_redirect_before_socket_close() {
        let (server, mut client) = socket_pair().await;
        let (sink, source) = server.split();
        let (outbound, rx) = OutboundQueue::new(4, 1024);
        let (request_tx, request_rx) = mpsc::channel(1);
        let (market_tx, market_command_rx) = mpsc::channel(1);
        let drain_deadline = Arc::new(Notify::new());
        let writer = tokio::spawn(write_outbound(
            sink,
            rx,
            outbound.abort.clone(),
            Arc::clone(&drain_deadline),
            WRITE_TIMEOUT,
        ));
        let reader_task = tokio::spawn(read_inbound(
            source,
            outbound.clone(),
            request_tx,
            market_tx,
            test_peer(),
        ));
        let conn = WsClientConnection {
            outbound,
            reader_task,
            drain_deadline,
            request_rx,
            market_command_rx,
        };
        let ticket = ResumeTicket::from_bytes([7; 32]);
        let redirect = ServerMessage::Redirect {
            ws_addr: "127.0.0.1:7879".to_string(),
            resume_ticket: ticket,
        };
        let expected = server_message_frame(&redirect).unwrap();
        assert!(conn.send_message(&redirect));
        drop(conn);
        let received = timeout(Duration::from_secs(2), client.next())
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        assert_eq!(received, expected);
        join_task(writer).await;
    }

    #[tokio::test]
    async fn stalled_socket_write_times_out_and_stops_reader() {
        let (server, _client) = socket_pair().await;
        let (sink, source) = server.split();
        let (outbound, rx) = OutboundQueue::new(4, 2048);
        let (request_tx, _request_rx) = mpsc::channel(1);
        let (market_tx, _market_rx) = mpsc::channel(1);
        let writer = tokio::spawn(write_outbound(
            sink,
            rx,
            outbound.abort.clone(),
            Arc::new(Notify::new()),
            Duration::from_millis(25),
        ));
        let reader = tokio::spawn(read_inbound(
            source,
            outbound.clone(),
            request_tx,
            market_tx,
            test_peer(),
        ));
        assert!(outbound.enqueue(frame(1024)));
        join_task(writer).await;
        join_task(reader).await;
        assert!(outbound.is_closed());
    }

    #[tokio::test]
    async fn expired_handoff_does_not_write_even_to_a_ready_socket() {
        let (mut server, mut client) = socket_pair().await;
        let messages = [
            Some(ServerMessage::Redirect {
                ws_addr: "127.0.0.1:7879".to_string(),
                resume_ticket: ResumeTicket::from_bytes([7; 32]),
            }),
            None,
            None,
        ];
        let result = send_handoff(&mut server, Instant::now(), messages).await;
        assert!(result.is_err());
        assert!(timeout(Duration::from_millis(25), client.next())
            .await
            .is_err());
    }

    #[tokio::test]
    async fn stalled_handoff_write_expires_without_starting_socket_tasks() {
        let (mut server, _client) = socket_pair().await;
        let messages = [
            Some(ServerMessage::Redirect {
                ws_addr: "x".repeat(1024),
                resume_ticket: ResumeTicket::from_bytes([7; 32]),
            }),
            None,
            None,
        ];
        let result = timeout(
            Duration::from_secs(2),
            send_handoff(
                &mut server,
                Instant::now() + Duration::from_millis(25),
                messages,
            ),
        )
        .await
        .expect("handoff deadline must be enforced");
        assert!(result.unwrap_err().to_string().contains("deadline elapsed"));
    }

    #[tokio::test]
    async fn ingress_permits_outlive_hello_and_pending_queue() {
        let server = Arc::new(WsServer::bind("127.0.0.1:0").await.unwrap());
        let addr = server.listener.local_addr().unwrap();
        let mut requests = server.accept_requests(None);
        assert_eq!(requests.max_capacity(), HANDSHAKE_LIMIT);
        let mut pending = Vec::new();
        let mut clients = Vec::new();
        for _ in 0..HANDSHAKE_LIMIT {
            let (mut client, _) = timeout(
                Duration::from_secs(2),
                tokio_tungstenite::connect_async(format!("ws://{addr}")),
            )
            .await
            .unwrap()
            .unwrap();
            client
                .send(Message::Binary(
                    ClientMessage::Hello(dawn_protocol::HelloMessage { resume: None })
                        .encode()
                        .unwrap()
                        .into(),
                ))
                .await
                .unwrap();
            let request = timeout(Duration::from_secs(2), requests.recv())
                .await
                .unwrap()
                .unwrap();
            pending.push(request);
            clients.push(client);
        }
        // Draining the channel is not enough: every request still owns its permit.
        assert!(timeout(
            Duration::from_secs(2),
            tokio_tungstenite::connect_async(format!("ws://{addr}")),
        )
        .await
        .unwrap()
        .is_err());
        drop(pending.pop());
        let (mut client, _) = timeout(
            Duration::from_secs(2),
            tokio_tungstenite::connect_async(format!("ws://{addr}")),
        )
        .await
        .unwrap()
        .unwrap();
        client
            .send(Message::Binary(
                ClientMessage::Hello(dawn_protocol::HelloMessage { resume: None })
                    .encode()
                    .unwrap()
                    .into(),
            ))
            .await
            .unwrap();
        assert!(timeout(Duration::from_secs(2), requests.recv())
            .await
            .unwrap()
            .is_some());
    }
}
