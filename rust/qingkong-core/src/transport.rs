use std::collections::HashMap;
use std::ffi::{c_void, CString};
use std::net::{IpAddr, SocketAddr, UdpSocket};
use std::os::raw::c_char;
use std::path::Path;
use std::sync::{Arc, Condvar, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use rand::rngs::OsRng;
use rand::RngCore;
use x25519_dalek::{EphemeralSecret, PublicKey as X25519PublicKey};

use crate::audio::{AudioReceiverPipeline, AudioSenderPipeline};
use crate::crypto::{sha256_hex, IdentityKeypair, SessionCrypto};
use crate::fec::{VideoRxAssembler, VideoTxFec};
use crate::pairing::{
    client_finish_sign_transcript, client_hello_sign_transcript, combined_challenge_transcript,
    compute_pairing_mac, is_lan_or_loopback_ip, server_hello_sign_transcript, verify_pairing_mac,
    verify_peer_sig, HandshakeMsg, PeerTrustDecision, TrustStore,
};
use crate::protocol::{
    AudioWirePacket, BitratePacer, ChannelType, KeepalivePacket, QktpHeader, ReliableAckMsg,
    ReliableReceiver, ReliableSegment, ReliableSender, VideoFecParityHeader, VideoNackMsg,
    VideoSliceHeader, FLAG_KEYFRAME_HINT, FLAG_URGENT, MAX_UDP_PAYLOAD, QKTP_HEADER_LEN,
};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(i32)]
pub enum QkRole {
    Host = 1,
    Client = 2,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(i32)]
pub enum QkEventType {
    Connected = 1,
    Disconnected = 2,
    PeerVerifyTofu = 3,
    KeyframeRequested = 4,
    BitrateAdapt = 5,
    Error = 6,
}

#[derive(Debug, Clone, Copy)]
#[repr(C)]
pub struct QkConfig {
    pub udp_port: u16,
    pub fec_parity_pct: u8,
    pub enable_nack: bool,
    pub enable_asrc: bool,
    pub target_audio_jitter_ms: u32,
}

impl Default for QkConfig {
    fn default() -> Self {
        Self {
            udp_port: 0,
            fec_parity_pct: 15,
            enable_nack: true,
            enable_asrc: true,
            target_audio_jitter_ms: 15,
        }
    }
}

#[derive(Debug, Clone, Copy, Default)]
#[repr(C)]
pub struct QkStats {
    pub rtt_us: u64,
    pub loss_ppm: u32,
    pub fec_recovered: u32,
    pub nack_sent: u32,
    pub asrc_ppm: i32,
    pub tx_bytes: u64,
    pub rx_bytes: u64,
}

pub type QkEventCallback =
    Option<extern "C" fn(ctx: *mut c_void, session_id: u32, event: i32, detail_utf8: *const c_char, value: u64)>;
pub type QkVideoFrameCallback = Option<
    extern "C" fn(
        ctx: *mut c_void,
        session_id: u32,
        codec: u8,
        is_key: bool,
        pts_us: u64,
        data: *const u8,
        len: usize,
    ),
>;
pub type QkAudioPcmCallback = Option<
    extern "C" fn(
        ctx: *mut c_void,
        session_id: u32,
        is_uplink_mic: bool,
        pts_us: u64,
        interleaved_pcm: *const f32,
        frames: usize,
    ),
>;
pub type QkControlCallback =
    Option<extern "C" fn(ctx: *mut c_void, session_id: u32, channel_type: u8, data: *const u8, len: usize)>;

#[derive(Clone, Copy)]
#[repr(C)]
pub struct QkCallbacks {
    pub ctx: *mut c_void,
    pub on_event: QkEventCallback,
    pub on_video: QkVideoFrameCallback,
    pub on_audio: QkAudioPcmCallback,
    pub on_control: QkControlCallback,
}

unsafe impl Send for QkCallbacks {}
unsafe impl Sync for QkCallbacks {}

enum PendingCallback {
    Event {
        session_id: u32,
        event: QkEventType,
        detail: String,
        value: u64,
    },
    Video {
        session_id: u32,
        codec: u8,
        is_key: bool,
        pts_us: u64,
        data: Vec<u8>,
    },
    Audio {
        session_id: u32,
        is_uplink_mic: bool,
        pts_us: u64,
        pcm: Vec<f32>,
    },
    Control {
        session_id: u32,
        channel_type: u8,
        data: Vec<u8>,
    },
}

struct PendingHostHandshake {
    session_id: u32,
    client_ed25519_pk: [u8; 32],
    client_x25519_pk: [u8; 32],
    client_challenge: [u8; 32],
    client_has_secret: bool,
    server_x25519_secret: Option<EphemeralSecret>,
    server_x25519_pk: [u8; 32],
    server_challenge: [u8; 32],
    created_at: Instant,
    trust_decision: PeerTrustDecision,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum ClientConnectStatus {
    Connecting,
    Connected(u32),
    Failed(i32),
}

struct PendingClientHandshake {
    peer_addr: SocketAddr,
    secret_20: String,
    expected_fp: Option<String>,
    client_x25519_secret: Option<EphemeralSecret>,
    client_x25519_pk: [u8; 32],
    client_challenge: [u8; 32],
    last_hello_sent: Instant,
    status: ClientConnectStatus,
    assigned_session_id: Option<u32>,
    finish_msg: Option<Vec<u8>>,
    last_finish_sent: Option<Instant>,
    staged_crypto: Option<SessionCrypto>,
    staged_peer_fp: Option<String>,
    staged_tofu: bool,
}

struct SessionState {
    peer_addr: SocketAddr,
    crypto: SessionCrypto,
    video_tx: VideoTxFec,
    video_rx: VideoRxAssembler,
    audio_tx_down: Option<AudioSenderPipeline>,
    audio_tx_up: Option<AudioSenderPipeline>,
    audio_rx_down: Option<AudioReceiverPipeline>,
    audio_rx_up: Option<AudioReceiverPipeline>,
    reliable_tx: ReliableSender,
    reliable_rx: ReliableReceiver,
    pacer: BitratePacer,
    rtt_us: u64,
    tx_bytes: u64,
    rx_bytes: u64,
    last_rx_at: Instant,
    last_keepalive_at: Instant,
    last_reliable_poll: Instant,
}

impl SessionState {
    fn new(_session_id: u32, peer_addr: SocketAddr, crypto: SessionCrypto, cfg: &QkConfig, now: Instant) -> Self {
        Self {
            peer_addr,
            crypto,
            video_tx: VideoTxFec::new(cfg.fec_parity_pct),
            video_rx: VideoRxAssembler::new(),
            audio_tx_down: AudioSenderPipeline::new().ok(),
            audio_tx_up: AudioSenderPipeline::new().ok(),
            audio_rx_down: AudioReceiverPipeline::new(cfg.target_audio_jitter_ms, cfg.enable_asrc).ok(),
            audio_rx_up: AudioReceiverPipeline::new(cfg.target_audio_jitter_ms, cfg.enable_asrc).ok(),
            reliable_tx: ReliableSender::new(),
            reliable_rx: ReliableReceiver::new(),
            pacer: BitratePacer::new(40_000_000),
            rtt_us: 0,
            tx_bytes: 0,
            rx_bytes: 0,
            last_rx_at: now,
            last_keepalive_at: now,
            last_reliable_poll: now,
        }
    }
}

struct EngineState {
    socket: Option<Arc<UdpSocket>>,
    host_listening: bool,
    host_secret_20: String,
    allow_direct_connect: bool,
    next_session_id: u32,
    sessions: HashMap<u32, SessionState>,
    addr_to_session: HashMap<SocketAddr, u32>,
    pending_host: HashMap<SocketAddr, PendingHostHandshake>,
    pending_client: Option<PendingClientHandshake>,
    running: bool,
    start_instant: Instant,
}

pub struct EngineInner {
    pub role: QkRole,
    pub config: QkConfig,
    callbacks: QkCallbacks,
    pub identity: IdentityKeypair,
    trust_store: Mutex<TrustStore>,
    state: Mutex<EngineState>,
    connect_cv: Condvar,
    worker: Mutex<Option<JoinHandle<()>>>,
}

impl EngineInner {
    pub fn new(
        role: QkRole,
        identity_dir: Option<&Path>,
        config: QkConfig,
        callbacks: QkCallbacks,
    ) -> Result<Arc<Self>, String> {
        let identity = IdentityKeypair::load_or_create(identity_dir)
            .map_err(|e| format!("identity error: {e:?}"))?;
        let trust_store = TrustStore::load(identity_dir);

        Ok(Arc::new(Self {
            role,
            config,
            callbacks,
            identity,
            trust_store: Mutex::new(trust_store),
            state: Mutex::new(EngineState {
                socket: None,
                host_listening: false,
                host_secret_20: String::new(),
                allow_direct_connect: false,
                next_session_id: 1,
                sessions: HashMap::new(),
                addr_to_session: HashMap::new(),
                pending_host: HashMap::new(),
                pending_client: None,
                running: false,
                start_instant: Instant::now(),
            }),
            connect_cv: Condvar::new(),
            worker: Mutex::new(None),
        }))
    }

    fn ensure_worker_started(self: &Arc<Self>) {
        let mut guard = self.worker.lock().unwrap();
        if guard.is_some() {
            return;
        }
        {
            let mut st = self.state.lock().unwrap();
            st.running = true;
        }
        let engine = Arc::clone(self);
        let handle = thread::Builder::new()
            .name("qingkong-net".to_string())
            .spawn(move || engine.worker_loop())
            .expect("spawn qingkong-net worker");
        *guard = Some(handle);
    }

    pub fn host_start(
        self: &Arc<Self>,
        bind_ip: &str,
        secret_20: &str,
        allow_direct_connect: bool,
    ) -> Result<u16, i32> {
        let ip_str = if bind_ip.trim().is_empty() {
            "0.0.0.0"
        } else {
            bind_ip.trim()
        };
        let ip: IpAddr = ip_str.parse().map_err(|_| -1)?;
        let addr = SocketAddr::new(ip, self.config.udp_port);
        let sock = UdpSocket::bind(addr).map_err(|_| -2)?;
        let _ = sock.set_read_timeout(Some(Duration::from_millis(2)));
        let local_port = sock.local_addr().map(|a| a.port()).map_err(|_| -2)?;

        {
            let mut st = self.state.lock().unwrap();
            st.socket = Some(Arc::new(sock));
            st.host_listening = true;
            st.host_secret_20 = secret_20.to_string();
            st.allow_direct_connect = allow_direct_connect;
        }
        self.ensure_worker_started();
        Ok(local_port)
    }

    pub fn host_stop(self: &Arc<Self>) {
        let mut cbs = Vec::new();
        {
            let mut st = self.state.lock().unwrap();
            st.host_listening = false;
            st.pending_host.clear();
            let sids: Vec<u32> = st.sessions.keys().copied().collect();
            for sid in sids {
                st.sessions.remove(&sid);
                cbs.push(PendingCallback::Event {
                    session_id: sid,
                    event: QkEventType::Disconnected,
                    detail: "host stopped".to_string(),
                    value: 0,
                });
            }
            st.addr_to_session.clear();
            st.socket = None;
        }
        self.dispatch_callbacks(cbs);
    }

    pub fn client_connect(
        self: &Arc<Self>,
        host_ip: &str,
        port: u16,
        secret_20: &str,
        expected_fingerprint_hex: Option<&str>,
    ) -> Result<u32, i32> {
        let ip: IpAddr = host_ip.trim().parse().map_err(|_| -1)?;
        let peer_addr = SocketAddr::new(ip, port);

        let eph_secret = EphemeralSecret::random_from_rng(OsRng);
        let eph_pk = X25519PublicKey::from(&eph_secret).to_bytes();
        let mut challenge = [0u8; 32];
        OsRng.fill_bytes(&mut challenge);

        let sign_msg = client_hello_sign_transcript(&eph_pk, &challenge);
        let sig = self.identity.sign(&sign_msg);
        let hello = HandshakeMsg::ClientHello {
            client_ed25519_pk: self.identity.public_bytes(),
            client_x25519_pk: eph_pk,
            challenge,
            has_secret: !secret_20.is_empty(),
            client_sig: sig,
        };
        let pkt = Self::wrap_plain_handshake(0, &hello.encode());

        let sock = {
            let mut st = self.state.lock().unwrap();
            if st.socket.is_none() {
                let bind_addr = if peer_addr.is_ipv6() { "[::]:0" } else { "0.0.0.0:0" };
                let s = UdpSocket::bind(bind_addr).map_err(|_| -2)?;
                let _ = s.set_read_timeout(Some(Duration::from_millis(2)));
                st.socket = Some(Arc::new(s));
            }
            let s = st.socket.clone().unwrap();
            st.pending_client = Some(PendingClientHandshake {
                peer_addr,
                secret_20: secret_20.to_string(),
                expected_fp: expected_fingerprint_hex
                    .map(|v| v.trim().to_ascii_lowercase())
                    .filter(|v| !v.is_empty()),
                client_x25519_secret: Some(eph_secret),
                client_x25519_pk: eph_pk,
                client_challenge: challenge,
                last_hello_sent: Instant::now(),
                status: ClientConnectStatus::Connecting,
                assigned_session_id: None,
                finish_msg: None,
                last_finish_sent: None,
                staged_crypto: None,
                staged_peer_fp: None,
                staged_tofu: false,
            });
            s
        };

        self.ensure_worker_started();
        let _ = sock.send_to(&pkt, peer_addr);

        let deadline = Instant::now() + Duration::from_millis(2500);
        let mut st = self.state.lock().unwrap();
        loop {
            if !st.running {
                return Err(-4);
            }
            if let Some(pending) = &st.pending_client {
                match pending.status {
                    ClientConnectStatus::Connected(sid) => {
                        st.pending_client = None;
                        return Ok(sid);
                    }
                    ClientConnectStatus::Failed(code) => {
                        st.pending_client = None;
                        return Err(code);
                    }
                    ClientConnectStatus::Connecting => {}
                }
            } else {
                return Err(-4);
            }
            let now = Instant::now();
            if now >= deadline {
                st.pending_client = None;
                return Err(-4);
            }
            let wait_dur = (deadline - now).min(Duration::from_millis(50));
            let (guard, _) = self.connect_cv.wait_timeout(st, wait_dur).unwrap();
            st = guard;
        }
    }

    pub fn session_close(self: &Arc<Self>, session_id: u32) {
        let mut cbs = Vec::new();
        {
            let mut st = self.state.lock().unwrap();
            if let Some(sess) = st.sessions.remove(&session_id) {
                st.addr_to_session.remove(&sess.peer_addr);
                cbs.push(PendingCallback::Event {
                    session_id,
                    event: QkEventType::Disconnected,
                    detail: "closed".to_string(),
                    value: 0,
                });
            }
        }
        self.dispatch_callbacks(cbs);
    }

    pub fn send_video(
        self: &Arc<Self>,
        session_id: u32,
        codec: u8,
        is_key: bool,
        pts_us: u64,
        data: &[u8],
    ) -> i32 {
        let now = Instant::now();
        let to_send: Vec<(SocketAddr, Arc<UdpSocket>, Vec<u8>)>;
        {
            let mut st = self.state.lock().unwrap();
            let Some(sock) = st.socket.clone() else {
                return -1;
            };
            let Some(sess) = st.sessions.get_mut(&session_id) else {
                return -2;
            };
            let (_fid, payloads) = sess.video_tx.packetize_frame(codec, is_key, pts_us, data, now);
            let mut out = Vec::with_capacity(payloads.len());
            let mut flags = 0u8;
            if is_key {
                flags |= FLAG_KEYFRAME_HINT;
            }
            for (ch, pl) in payloads {
                let hdr = QktpHeader::new(ch, flags, session_id, 0);
                if let Ok(wire) = sess.crypto.seal(hdr, &pl) {
                    sess.tx_bytes += wire.len() as u64;
                    sess.pacer.account_tx(wire.len(), now);
                    out.push((sess.peer_addr, Arc::clone(&sock), wire));
                }
            }
            to_send = out;
        }
        for (addr, sock, wire) in to_send {
            let _ = sock.send_to(&wire, addr);
        }
        0
    }

    pub fn send_audio_pcm(
        self: &Arc<Self>,
        session_id: u32,
        is_uplink_mic: bool,
        pts_us: u64,
        pcm: &[f32],
        frames: usize,
    ) -> i32 {
        let to_send: Vec<(SocketAddr, Arc<UdpSocket>, Vec<u8>)>;
        {
            let mut st = self.state.lock().unwrap();
            let Some(sock) = st.socket.clone() else {
                return -1;
            };
            let Some(sess) = st.sessions.get_mut(&session_id) else {
                return -2;
            };
            let ch = if is_uplink_mic {
                ChannelType::AudioUplink
            } else {
                ChannelType::AudioDownlink
            };
            let tx_pipe = if is_uplink_mic {
                sess.audio_tx_up.as_mut()
            } else {
                sess.audio_tx_down.as_mut()
            };
            let Some(pipe) = tx_pipe else {
                return -3;
            };
            let packets = pipe.push_pcm(pts_us, pcm, frames);
            let mut out = Vec::with_capacity(packets.len());
            for ap in packets {
                let payload = ap.encode();
                let hdr = QktpHeader::new(ch, FLAG_URGENT, session_id, 0);
                if let Ok(wire) = sess.crypto.seal(hdr, &payload) {
                    sess.tx_bytes += wire.len() as u64;
                    out.push((sess.peer_addr, Arc::clone(&sock), wire));
                }
            }
            to_send = out;
        }
        for (addr, sock, wire) in to_send {
            let _ = sock.send_to(&wire, addr);
        }
        0
    }

    pub fn send_packet(
        self: &Arc<Self>,
        session_id: u32,
        channel_type: u8,
        data: &[u8],
    ) -> i32 {
        let Some(ch) = ChannelType::from_u8(channel_type) else {
            return -1;
        };
        let to_send: Vec<(SocketAddr, Arc<UdpSocket>, Vec<u8>)>;
        {
            let mut st = self.state.lock().unwrap();
            let Some(sock) = st.socket.clone() else {
                return -1;
            };
            let Some(sess) = st.sessions.get_mut(&session_id) else {
                return -2;
            };
            let mut out = Vec::new();
            if ch.is_reliable() {
                let segs = sess.reliable_tx.enqueue_message(ch, data);
                for (seg_ch, seg_bytes) in segs {
                    let hdr = QktpHeader::new(seg_ch, 0, session_id, 0);
                    if let Ok(wire) = sess.crypto.seal(hdr, &seg_bytes) {
                        sess.tx_bytes += wire.len() as u64;
                        out.push((sess.peer_addr, Arc::clone(&sock), wire));
                    }
                }
            } else {
                if data.len() > MAX_UDP_PAYLOAD {
                    return -3;
                }
                let flags = if ch == ChannelType::InputEvent { FLAG_URGENT } else { 0 };
                let hdr = QktpHeader::new(ch, flags, session_id, 0);
                if let Ok(wire) = sess.crypto.seal(hdr, data) {
                    sess.tx_bytes += wire.len() as u64;
                    out.push((sess.peer_addr, Arc::clone(&sock), wire));
                }
            }
            to_send = out;
        }
        for (addr, sock, wire) in to_send {
            let _ = sock.send_to(&wire, addr);
        }
        0
    }

    pub fn get_stats(&self, session_id: u32) -> Option<QkStats> {
        let st = self.state.lock().unwrap();
        let sess = st.sessions.get(&session_id)?;
        let asrc_ppm = match self.role {
            QkRole::Client => sess.audio_rx_down.as_ref().map(|a| a.asrc_ppm()).unwrap_or(0),
            QkRole::Host => sess.audio_rx_up.as_ref().map(|a| a.asrc_ppm()).unwrap_or(0),
        };
        Some(QkStats {
            rtt_us: sess.rtt_us.max(sess.reliable_tx.rtt_us()),
            loss_ppm: sess.video_rx.loss_ppm(),
            fec_recovered: sess.video_rx.fec_recovered_count,
            nack_sent: sess.video_rx.nack_sent_count,
            asrc_ppm,
            tx_bytes: sess.tx_bytes,
            rx_bytes: sess.rx_bytes,
        })
    }

    pub fn destroy(self: &Arc<Self>) {
        {
            let mut st = self.state.lock().unwrap();
            st.running = false;
            st.host_listening = false;
            st.socket = None;
            st.sessions.clear();
            st.addr_to_session.clear();
            st.pending_host.clear();
            st.pending_client = None;
        }
        self.connect_cv.notify_all();
        let handle = { self.worker.lock().unwrap().take() };
        if let Some(h) = handle {
            let _ = h.join();
        }
    }

    fn wrap_plain_handshake(session_id: u32, payload: &[u8]) -> Vec<u8> {
        let hdr = QktpHeader::new(ChannelType::Handshake, 0, session_id, 0);
        let mut out = Vec::with_capacity(QKTP_HEADER_LEN + payload.len());
        out.extend_from_slice(&hdr.to_bytes());
        out.extend_from_slice(payload);
        out
    }

    fn worker_loop(self: Arc<Self>) {
        let mut rx_buf = [0u8; 4096];
        loop {
            let sock_opt = {
                let st = self.state.lock().unwrap();
                if !st.running {
                    break;
                }
                st.socket.clone()
            };

            let Some(sock) = sock_opt else {
                thread::sleep(Duration::from_millis(5));
                continue;
            };

            // Drain up to 64 packets per tick before running timers
            for _ in 0..64 {
                match sock.recv_from(&mut rx_buf) {
                    Ok((n, peer_addr)) => {
                        self.handle_datagram(&rx_buf[..n], peer_addr);
                    }
                    Err(e)
                        if e.kind() == std::io::ErrorKind::WouldBlock
                            || e.kind() == std::io::ErrorKind::TimedOut =>
                    {
                        break;
                    }
                    Err(_) => {
                        break;
                    }
                }
            }

            self.run_timers();
        }
    }

    fn handle_datagram(self: &Arc<Self>, pkt: &[u8], peer_addr: SocketAddr) {
        let Ok(hdr) = QktpHeader::decode(pkt) else {
            return;
        };
        if hdr.channel == ChannelType::Handshake {
            self.handle_handshake_packet(hdr, &pkt[QKTP_HEADER_LEN..], peer_addr);
            return;
        }

        let now = Instant::now();
        let mut cbs = Vec::new();
        let mut tx_packets: Vec<(SocketAddr, Arc<UdpSocket>, Vec<u8>)> = Vec::new();

        {
            let mut st = self.state.lock().unwrap();
            let start_instant = st.start_instant;
            let Some(sock) = st.socket.clone() else {
                return;
            };
            let sid = if hdr.session_id != 0 && st.sessions.contains_key(&hdr.session_id) {
                hdr.session_id
            } else if let Some(&mapped) = st.addr_to_session.get(&peer_addr) {
                mapped
            } else {
                return;
            };

            let Some(sess) = st.sessions.get_mut(&sid) else {
                return;
            };

            let Ok((dec_hdr, pt)) = sess.crypto.open(pkt) else {
                return;
            };
            sess.rx_bytes += pkt.len() as u64;
            sess.last_rx_at = now;

            match dec_hdr.channel {
                ChannelType::Keepalive => {
                    if let Ok(ka) = KeepalivePacket::decode(&pt) {
                        if ka.is_pong {
                            let now_us = now.saturating_duration_since(start_instant).as_micros() as u64;
                            if now_us >= ka.echo_ts_us {
                                sess.rtt_us = now_us - ka.echo_ts_us;
                            }
                        } else {
                            let pong = KeepalivePacket {
                                is_pong: true,
                                tx_ts_us: now.saturating_duration_since(start_instant).as_micros() as u64,
                                echo_ts_us: ka.tx_ts_us,
                            };
                            let ph = QktpHeader::new(ChannelType::Keepalive, 0, sid, 0);
                            if let Ok(w) = sess.crypto.seal(ph, &pong.encode()) {
                                sess.tx_bytes += w.len() as u64;
                                tx_packets.push((sess.peer_addr, Arc::clone(&sock), w));
                            }
                        }
                    }
                }
                ChannelType::VideoSlice => {
                    if let Ok((vh, vdata)) = VideoSliceHeader::decode(&pt) {
                        if let Some(frame) = sess.video_rx.on_slice(vh, vdata, now) {
                            cbs.push(PendingCallback::Video {
                                session_id: sid,
                                codec: frame.codec,
                                is_key: frame.is_key,
                                pts_us: frame.pts_us,
                                data: frame.data,
                            });
                        }
                    }
                }
                ChannelType::VideoFecParity => {
                    if let Ok((fh, pdata)) = VideoFecParityHeader::decode(&pt) {
                        if let Some(frame) = sess.video_rx.on_fec_parity(fh, pdata, now) {
                            cbs.push(PendingCallback::Video {
                                session_id: sid,
                                codec: frame.codec,
                                is_key: frame.is_key,
                                pts_us: frame.pts_us,
                                data: frame.data,
                            });
                        }
                    }
                }
                ChannelType::VideoNack => {
                    if let Ok(nack) = VideoNackMsg::decode(&pt) {
                        let (retx_list, need_pli) = sess.video_tx.handle_nack(nack, now);
                        for slice_payload in retx_list {
                            let sh = QktpHeader::new(ChannelType::VideoSlice, FLAG_URGENT, sid, 0);
                            if let Ok(w) = sess.crypto.seal(sh, &slice_payload) {
                                sess.tx_bytes += w.len() as u64;
                                tx_packets.push((sess.peer_addr, Arc::clone(&sock), w));
                            }
                        }
                        if need_pli {
                            cbs.push(PendingCallback::Event {
                                session_id: sid,
                                event: QkEventType::KeyframeRequested,
                                detail: "pli".to_string(),
                                value: nack.frame_id as u64,
                            });
                        }
                    }
                }
                ChannelType::AudioDownlink | ChannelType::AudioUplink => {
                    let is_uplink = dec_hdr.channel == ChannelType::AudioUplink;
                    if let Ok(ap) = AudioWirePacket::decode(&pt) {
                        let pipe_opt = if is_uplink {
                            sess.audio_rx_up.as_mut()
                        } else {
                            sess.audio_rx_down.as_mut()
                        };
                        if let Some(pipe) = pipe_opt {
                            for (pts, pcm) in pipe.push_packet(ap) {
                                cbs.push(PendingCallback::Audio {
                                    session_id: sid,
                                    is_uplink_mic: is_uplink,
                                    pts_us: pts,
                                    pcm,
                                });
                            }
                        }
                    }
                }
                ChannelType::InputEvent => {
                    cbs.push(PendingCallback::Control {
                        session_id: sid,
                        channel_type: dec_hdr.channel as u8,
                        data: pt,
                    });
                }
                ChannelType::ControlJson | ChannelType::DetailPng | ChannelType::FileTransfer => {
                    if let Ok(seg) = ReliableSegment::decode(&pt, dec_hdr.channel) {
                        for (msg_ch, msg_data) in sess.reliable_rx.on_segment(seg) {
                            cbs.push(PendingCallback::Control {
                                session_id: sid,
                                channel_type: msg_ch as u8,
                                data: msg_data,
                            });
                        }
                        if let Some(ack) = sess.reliable_rx.take_ack() {
                            let ah = QktpHeader::new(ChannelType::ReliableAck, FLAG_URGENT, sid, 0);
                            if let Ok(w) = sess.crypto.seal(ah, &ack.encode()) {
                                sess.tx_bytes += w.len() as u64;
                                tx_packets.push((sess.peer_addr, Arc::clone(&sock), w));
                            }
                        }
                    }
                }
                ChannelType::ReliableAck => {
                    if let Ok(ack) = ReliableAckMsg::decode(&pt) {
                        let retx = sess.reliable_tx.on_ack(ack, now);
                        for (rch, rbytes) in retx {
                            let rh = QktpHeader::new(rch, 0, sid, 0);
                            if let Ok(w) = sess.crypto.seal(rh, &rbytes) {
                                sess.tx_bytes += w.len() as u64;
                                tx_packets.push((sess.peer_addr, Arc::clone(&sock), w));
                            }
                        }
                    }
                }
                ChannelType::Handshake => {}
            }
        }

        for (addr, sock, wire) in tx_packets {
            let _ = sock.send_to(&wire, addr);
        }
        self.dispatch_callbacks(cbs);
    }

    fn handle_handshake_packet(self: &Arc<Self>, _hdr: QktpHeader, payload: &[u8], peer_addr: SocketAddr) {
        let Ok(msg) = HandshakeMsg::decode(payload) else {
            return;
        };
        let mut cbs = Vec::new();
        let mut send_list: Vec<(SocketAddr, Arc<UdpSocket>, Vec<u8>)> = Vec::new();
        let mut notify_client = false;

        match msg {
            HandshakeMsg::ClientHello {
                client_ed25519_pk,
                client_x25519_pk,
                challenge,
                has_secret,
                client_sig,
            } => {
                let sign_msg = client_hello_sign_transcript(&client_x25519_pk, &challenge);
                if !verify_peer_sig(&client_ed25519_pk, &sign_msg, &client_sig) {
                    return;
                }
                let mut st = self.state.lock().unwrap();
                if !st.host_listening {
                    return;
                }
                let Some(sock) = st.socket.clone() else {
                    return;
                };

                if !st.allow_direct_connect && !has_secret {
                    let rej = HandshakeMsg::Reject {
                        code: 2,
                        reason: "direct connect disabled; secret required".to_string(),
                    };
                    send_list.push((peer_addr, sock, Self::wrap_plain_handshake(0, &rej.encode())));
                } else if st.allow_direct_connect && !has_secret && !is_lan_or_loopback_ip(peer_addr.ip()) {
                    let rej = HandshakeMsg::Reject {
                        code: 2,
                        reason: "direct connect restricted to private LAN".to_string(),
                    };
                    send_list.push((peer_addr, sock, Self::wrap_plain_handshake(0, &rej.encode())));
                } else {
                    let trust_decision = self
                        .trust_store
                        .lock()
                        .unwrap()
                        .check_peer(peer_addr.ip(), &client_ed25519_pk, None);
                    if let PeerTrustDecision::KeyMutationConflict { ip, pinned, actual } = trust_decision {
                        let rej = HandshakeMsg::Reject {
                            code: 3,
                            reason: format!("key mismatch on {ip}"),
                        };
                        send_list.push((peer_addr, sock, Self::wrap_plain_handshake(0, &rej.encode())));
                        cbs.push(PendingCallback::Event {
                            session_id: 0,
                            event: QkEventType::Error,
                            detail: format!("TOFU key conflict on {ip}: pinned={pinned}, got={actual}"),
                            value: 3,
                        });
                    } else {
                        let sid = st.next_session_id;
                        st.next_session_id = st.next_session_id.wrapping_add(1).max(1);

                        let srv_eph = EphemeralSecret::random_from_rng(OsRng);
                        let srv_eph_pk = X25519PublicKey::from(&srv_eph).to_bytes();
                        let mut srv_chal = [0u8; 32];
                        OsRng.fill_bytes(&mut srv_chal);

                        let chal_tr = combined_challenge_transcript(&challenge, &srv_chal);
                        let hmac_tag = if !st.allow_direct_connect || has_secret {
                            compute_pairing_mac(
                                &st.host_secret_20,
                                &client_x25519_pk,
                                &srv_eph_pk,
                                &client_ed25519_pk,
                                &self.identity.public_bytes(),
                                &chal_tr,
                            )
                        } else {
                            [0u8; 32]
                        };
                        let s_sig_msg = server_hello_sign_transcript(
                            &srv_eph_pk,
                            &client_x25519_pk,
                            &challenge,
                            &srv_chal,
                            &client_ed25519_pk,
                        );
                        let server_sig = self.identity.sign(&s_sig_msg);
                        let sh = HandshakeMsg::ServerHello {
                            session_id: sid,
                            server_ed25519_pk: self.identity.public_bytes(),
                            server_x25519_pk: srv_eph_pk,
                            server_challenge: srv_chal,
                            client_challenge_echo: challenge,
                            hmac_tag,
                            server_sig,
                        };
                        send_list.push((peer_addr, sock, Self::wrap_plain_handshake(sid, &sh.encode())));
                        st.pending_host.insert(
                            peer_addr,
                            PendingHostHandshake {
                                session_id: sid,
                                client_ed25519_pk,
                                client_x25519_pk,
                                client_challenge: challenge,
                                client_has_secret: has_secret,
                                server_x25519_secret: Some(srv_eph),
                                server_x25519_pk: srv_eph_pk,
                                server_challenge: srv_chal,
                                created_at: Instant::now(),
                                trust_decision,
                            },
                        );
                    }
                }
            }
            HandshakeMsg::ServerHello {
                session_id,
                server_ed25519_pk,
                server_x25519_pk,
                server_challenge,
                client_challenge_echo,
                hmac_tag,
                server_sig,
            } => {
                let mut st = self.state.lock().unwrap();
                let Some(sock) = st.socket.clone() else {
                    return;
                };
                let client_ed_pk = self.identity.public_bytes();
                let Some(pending) = st.pending_client.as_mut() else {
                    return;
                };
                if pending.peer_addr != peer_addr || pending.client_challenge != client_challenge_echo {
                    return;
                }
                if pending.finish_msg.is_some() {
                    // Duplicate ServerHello: re-send ClientFinish
                    if let Some(ref fmsg) = pending.finish_msg {
                        send_list.push((peer_addr, sock, fmsg.clone()));
                    }
                } else {
                    let s_sig_msg = server_hello_sign_transcript(
                        &server_x25519_pk,
                        &pending.client_x25519_pk,
                        &pending.client_challenge,
                        &server_challenge,
                        &client_ed_pk,
                    );
                    if !verify_peer_sig(&server_ed25519_pk, &s_sig_msg, &server_sig) {
                        pending.status = ClientConnectStatus::Failed(-3);
                        notify_client = true;
                    } else {
                        let trust_decision = self.trust_store.lock().unwrap().check_peer(
                            peer_addr.ip(),
                            &server_ed25519_pk,
                            pending.expected_fp.as_deref(),
                        );
                        match trust_decision {
                            PeerTrustDecision::ExpectedFingerprintMismatch { expected, actual } => {
                                pending.status = ClientConnectStatus::Failed(-3);
                                notify_client = true;
                                cbs.push(PendingCallback::Event {
                                    session_id: 0,
                                    event: QkEventType::Error,
                                    detail: format!(
                                        "fingerprint mismatch: expected={expected}, actual={actual}"
                                    ),
                                    value: 3,
                                });
                            }
                            PeerTrustDecision::KeyMutationConflict { ip, pinned, actual } => {
                                pending.status = ClientConnectStatus::Failed(-3);
                                notify_client = true;
                                cbs.push(PendingCallback::Event {
                                    session_id: 0,
                                    event: QkEventType::Error,
                                    detail: format!(
                                        "MITM key mutation on {ip}: pinned={pinned}, actual={actual}"
                                    ),
                                    value: 3,
                                });
                            }
                            PeerTrustDecision::Trusted(fp) | PeerTrustDecision::UnknownTofu(fp) => {
                                let is_tofu = matches!(
                                    self.trust_store.lock().unwrap().check_peer(
                                        peer_addr.ip(),
                                        &server_ed25519_pk,
                                        pending.expected_fp.as_deref()
                                    ),
                                    PeerTrustDecision::UnknownTofu(_)
                                );
                                let chal_tr = combined_challenge_transcript(
                                    &pending.client_challenge,
                                    &server_challenge,
                                );
                                let secret_ok = if !pending.secret_20.is_empty() {
                                    verify_pairing_mac(
                                        &pending.secret_20,
                                        &pending.client_x25519_pk,
                                        &server_x25519_pk,
                                        &client_ed_pk,
                                        &server_ed25519_pk,
                                        &chal_tr,
                                        &hmac_tag,
                                    )
                                } else {
                                    true
                                };

                                if !secret_ok {
                                    pending.status = ClientConnectStatus::Failed(-2);
                                    notify_client = true;
                                    cbs.push(PendingCallback::Event {
                                        session_id: 0,
                                        event: QkEventType::Error,
                                        detail: "pairing secret HMAC mismatch".to_string(),
                                        value: 1,
                                    });
                                } else if let Some(eph_sec) = pending.client_x25519_secret.take() {
                                    let srv_pub = X25519PublicKey::from(server_x25519_pk);
                                    let shared = eph_sec.diffie_hellman(&srv_pub);
                                    let mut full_tr = Vec::with_capacity(128);
                                    full_tr.extend_from_slice(&pending.client_x25519_pk);
                                    full_tr.extend_from_slice(&server_x25519_pk);
                                    full_tr.extend_from_slice(&chal_tr);
                                    if let Ok(crypto) =
                                        SessionCrypto::derive(shared.as_bytes(), &full_tr, false)
                                    {
                                        self.trust_store
                                            .lock()
                                            .unwrap()
                                            .pin_peer(peer_addr.ip(), &server_ed25519_pk);

                                        let c_hmac = if !pending.secret_20.is_empty() {
                                            compute_pairing_mac(
                                                &pending.secret_20,
                                                &pending.client_x25519_pk,
                                                &server_x25519_pk,
                                                &client_ed_pk,
                                                &server_ed25519_pk,
                                                &chal_tr,
                                            )
                                        } else {
                                            [0u8; 32]
                                        };
                                        let cf_msg = client_finish_sign_transcript(
                                            &server_x25519_pk,
                                            &pending.client_x25519_pk,
                                            &server_challenge,
                                            &c_hmac,
                                        );
                                        let c_sig = self.identity.sign(&cf_msg);
                                        let cf = HandshakeMsg::ClientFinish {
                                            session_id,
                                            client_hmac_tag: c_hmac,
                                            server_challenge_echo: server_challenge,
                                            client_sig: c_sig,
                                        };
                                        let wire = Self::wrap_plain_handshake(session_id, &cf.encode());
                                        pending.assigned_session_id = Some(session_id);
                                        pending.staged_crypto = Some(crypto);
                                        pending.staged_peer_fp = Some(fp);
                                        pending.staged_tofu = is_tofu;
                                        pending.finish_msg = Some(wire.clone());
                                        pending.last_finish_sent = Some(Instant::now());
                                        send_list.push((peer_addr, sock, wire));
                                    } else {
                                        pending.status = ClientConnectStatus::Failed(-3);
                                        notify_client = true;
                                    }
                                }
                            }
                        }
                    }
                }
            }
            HandshakeMsg::ClientFinish {
                session_id,
                client_hmac_tag,
                server_challenge_echo,
                client_sig,
            } => {
                let now = Instant::now();
                let mut st = self.state.lock().unwrap();
                let Some(sock) = st.socket.clone() else {
                    return;
                };
                if st.sessions.contains_key(&session_id) {
                    // Already established (retransmitted ClientFinish) -> re-send ServerEstablished
                    let est = HandshakeMsg::ServerEstablished { session_id };
                    send_list.push((peer_addr, sock, Self::wrap_plain_handshake(session_id, &est.encode())));
                } else if let Some(mut ph) = st.pending_host.remove(&peer_addr) {
                    if ph.session_id != session_id || ph.server_challenge != server_challenge_echo {
                        return;
                    }
                    let cf_msg = client_finish_sign_transcript(
                        &ph.server_x25519_pk,
                        &ph.client_x25519_pk,
                        &ph.server_challenge,
                        &client_hmac_tag,
                    );
                    if !verify_peer_sig(&ph.client_ed25519_pk, &cf_msg, &client_sig) {
                        return;
                    }
                    let chal_tr = combined_challenge_transcript(&ph.client_challenge, &ph.server_challenge);
                    let need_secret = !st.allow_direct_connect || ph.client_has_secret;
                    let secret_ok = if need_secret {
                        verify_pairing_mac(
                            &st.host_secret_20,
                            &ph.client_x25519_pk,
                            &ph.server_x25519_pk,
                            &ph.client_ed25519_pk,
                            &self.identity.public_bytes(),
                            &chal_tr,
                            &client_hmac_tag,
                        )
                    } else {
                        true
                    };

                    if !secret_ok {
                        let rej = HandshakeMsg::Reject {
                            code: 1,
                            reason: "invalid pairing secret".to_string(),
                        };
                        send_list.push((peer_addr, sock, Self::wrap_plain_handshake(session_id, &rej.encode())));
                        cbs.push(PendingCallback::Event {
                            session_id: 0,
                            event: QkEventType::Error,
                            detail: "rejected client: invalid pairing secret".to_string(),
                            value: 1,
                        });
                    } else if let Some(srv_eph) = ph.server_x25519_secret.take() {
                        let cli_pub = X25519PublicKey::from(ph.client_x25519_pk);
                        let shared = srv_eph.diffie_hellman(&cli_pub);
                        let mut full_tr = Vec::with_capacity(128);
                        full_tr.extend_from_slice(&ph.client_x25519_pk);
                        full_tr.extend_from_slice(&ph.server_x25519_pk);
                        full_tr.extend_from_slice(&chal_tr);
                        if let Ok(crypto) = SessionCrypto::derive(shared.as_bytes(), &full_tr, true) {
                            let fp = sha256_hex(&ph.client_ed25519_pk);
                            if matches!(ph.trust_decision, PeerTrustDecision::UnknownTofu(_)) {
                                self.trust_store
                                    .lock()
                                    .unwrap()
                                    .pin_peer(peer_addr.ip(), &ph.client_ed25519_pk);
                                cbs.push(PendingCallback::Event {
                                    session_id,
                                    event: QkEventType::PeerVerifyTofu,
                                    detail: fp.clone(),
                                    value: 0,
                                });
                            }
                            let sess = SessionState::new(session_id, peer_addr, crypto, &self.config, now);
                            st.sessions.insert(session_id, sess);
                            st.addr_to_session.insert(peer_addr, session_id);
                            let est = HandshakeMsg::ServerEstablished { session_id };
                            send_list.push((
                                peer_addr,
                                sock,
                                Self::wrap_plain_handshake(session_id, &est.encode()),
                            ));
                            cbs.push(PendingCallback::Event {
                                session_id,
                                event: QkEventType::Connected,
                                detail: fp,
                                value: 0,
                            });
                        }
                    }
                }
            }
            HandshakeMsg::ServerEstablished { session_id } => {
                let now = Instant::now();
                let mut st = self.state.lock().unwrap();
                if let Some(pending) = st.pending_client.as_mut() {
                    if pending.peer_addr == peer_addr
                        && pending.assigned_session_id == Some(session_id)
                        && pending.status == ClientConnectStatus::Connecting
                    {
                        if let Some(crypto) = pending.staged_crypto.take() {
                            let fp = pending.staged_peer_fp.take().unwrap_or_default();
                            let tofu = pending.staged_tofu;
                            pending.status = ClientConnectStatus::Connected(session_id);
                            let sess = SessionState::new(session_id, peer_addr, crypto, &self.config, now);
                            st.sessions.insert(session_id, sess);
                            st.addr_to_session.insert(peer_addr, session_id);
                            if tofu {
                                cbs.push(PendingCallback::Event {
                                    session_id,
                                    event: QkEventType::PeerVerifyTofu,
                                    detail: fp.clone(),
                                    value: 0,
                                });
                            }
                            cbs.push(PendingCallback::Event {
                                session_id,
                                event: QkEventType::Connected,
                                detail: fp,
                                value: 0,
                            });
                            notify_client = true;
                        }
                    }
                }
            }
            HandshakeMsg::Reject { code, reason } => {
                let mut st = self.state.lock().unwrap();
                if let Some(pending) = st.pending_client.as_mut() {
                    if pending.peer_addr == peer_addr {
                        pending.status = ClientConnectStatus::Failed(-(code as i32) - 1);
                        notify_client = true;
                        cbs.push(PendingCallback::Event {
                            session_id: 0,
                            event: QkEventType::Error,
                            detail: reason,
                            value: code as u64,
                        });
                    }
                }
            }
        }

        for (addr, sock, wire) in send_list {
            let _ = sock.send_to(&wire, addr);
        }
        self.dispatch_callbacks(cbs);
        if notify_client {
            self.connect_cv.notify_all();
        }
    }

    fn run_timers(self: &Arc<Self>) {
        let now = Instant::now();
        let mut tx_packets: Vec<(SocketAddr, Arc<UdpSocket>, Vec<u8>)> = Vec::new();
        let mut cbs = Vec::new();

        {
            let mut st = self.state.lock().unwrap();
            let start_instant = st.start_instant;
            let Some(sock) = st.socket.clone() else {
                return;
            };

            // Expire stale pending host handshakes (> 5s)
            st.pending_host
                .retain(|_, p| now.saturating_duration_since(p.created_at) < Duration::from_secs(5));

            // Re-send client handshake packets if waiting
            let client_ed_pk = self.identity.public_bytes();
            if let Some(pending) = st.pending_client.as_mut() {
                if pending.status == ClientConnectStatus::Connecting {
                    if let Some(ref fmsg) = pending.finish_msg {
                        if pending
                            .last_finish_sent
                            .map(|t| now.saturating_duration_since(t) >= Duration::from_millis(80))
                            .unwrap_or(true)
                        {
                            pending.last_finish_sent = Some(now);
                            tx_packets.push((pending.peer_addr, Arc::clone(&sock), fmsg.clone()));
                        }
                    } else if now.saturating_duration_since(pending.last_hello_sent)
                        >= Duration::from_millis(120)
                    {
                        pending.last_hello_sent = now;
                        let sign_msg =
                            client_hello_sign_transcript(&pending.client_x25519_pk, &pending.client_challenge);
                        let sig = self.identity.sign(&sign_msg);
                        let hello = HandshakeMsg::ClientHello {
                            client_ed25519_pk: client_ed_pk,
                            client_x25519_pk: pending.client_x25519_pk,
                            challenge: pending.client_challenge,
                            has_secret: !pending.secret_20.is_empty(),
                            client_sig: sig,
                        };
                        tx_packets.push((
                            pending.peer_addr,
                            Arc::clone(&sock),
                            Self::wrap_plain_handshake(0, &hello.encode()),
                        ));
                    }
                }
            }

            let enable_nack = self.config.enable_nack;
            for (&sid, sess) in st.sessions.iter_mut() {
                // 1. Poll video NACKs / PLI
                for nack in sess.video_rx.poll_nacks(enable_nack, now) {
                    let nh = QktpHeader::new(ChannelType::VideoNack, FLAG_URGENT, sid, 0);
                    if let Ok(w) = sess.crypto.seal(nh, &nack.encode()) {
                        sess.tx_bytes += w.len() as u64;
                        tx_packets.push((sess.peer_addr, Arc::clone(&sock), w));
                    }
                }

                // 2. Poll reliable ARQ retransmits
                if now.saturating_duration_since(sess.last_reliable_poll) >= Duration::from_millis(10) {
                    sess.last_reliable_poll = now;
                    for (rch, rbytes) in sess.reliable_tx.poll_retransmits(now) {
                        let rh = QktpHeader::new(rch, 0, sid, 0);
                        if let Ok(w) = sess.crypto.seal(rh, &rbytes) {
                            sess.tx_bytes += w.len() as u64;
                            tx_packets.push((sess.peer_addr, Arc::clone(&sock), w));
                        }
                    }
                }

                // 3. Keepalive & Bitrate adapt
                if now.saturating_duration_since(sess.last_keepalive_at) >= Duration::from_millis(200) {
                    sess.last_keepalive_at = now;
                    let ka = KeepalivePacket {
                        is_pong: false,
                        tx_ts_us: now.saturating_duration_since(start_instant).as_micros() as u64,
                        echo_ts_us: 0,
                    };
                    let kh = QktpHeader::new(ChannelType::Keepalive, 0, sid, 0);
                    if let Ok(w) = sess.crypto.seal(kh, &ka.encode()) {
                        sess.tx_bytes += w.len() as u64;
                        tx_packets.push((sess.peer_addr, Arc::clone(&sock), w));
                    }
                    let loss_ppm = sess.video_rx.loss_ppm();
                    if let Some(new_bps) = sess.pacer.on_loss_signal(loss_ppm, now) {
                        cbs.push(PendingCallback::Event {
                            session_id: sid,
                            event: QkEventType::BitrateAdapt,
                            detail: "loss_adapt".to_string(),
                            value: new_bps,
                        });
                    }
                }
            }
        }

        for (addr, sock, wire) in tx_packets {
            let _ = sock.send_to(&wire, addr);
        }
        self.dispatch_callbacks(cbs);
    }

    fn dispatch_callbacks(&self, cbs: Vec<PendingCallback>) {
        // CRITICAL: Never hold any internal Mutex while calling into user C callbacks!
        for cb in cbs {
            match cb {
                PendingCallback::Event {
                    session_id,
                    event,
                    detail,
                    value,
                } => {
                    if let Some(f) = self.callbacks.on_event {
                        let c_detail = CString::new(detail.replace('\0', " "))
                            .unwrap_or_else(|_| CString::new("").unwrap());
                        f(self.callbacks.ctx, session_id, event as i32, c_detail.as_ptr(), value);
                    }
                }
                PendingCallback::Video {
                    session_id,
                    codec,
                    is_key,
                    pts_us,
                    data,
                } => {
                    if let Some(f) = self.callbacks.on_video {
                        f(
                            self.callbacks.ctx,
                            session_id,
                            codec,
                            is_key,
                            pts_us,
                            data.as_ptr(),
                            data.len(),
                        );
                    }
                }
                PendingCallback::Audio {
                    session_id,
                    is_uplink_mic,
                    pts_us,
                    pcm,
                } => {
                    if let Some(f) = self.callbacks.on_audio {
                        let frames = pcm.len() / 2;
                        f(
                            self.callbacks.ctx,
                            session_id,
                            is_uplink_mic,
                            pts_us,
                            pcm.as_ptr(),
                            frames,
                        );
                    }
                }
                PendingCallback::Control {
                    session_id,
                    channel_type,
                    data,
                } => {
                    if let Some(f) = self.callbacks.on_control {
                        f(
                            self.callbacks.ctx,
                            session_id,
                            channel_type,
                            data.as_ptr(),
                            data.len(),
                        );
                    }
                }
            }
        }
    }
}
