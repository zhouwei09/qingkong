use std::collections::{BTreeMap, VecDeque};
use std::time::{Duration, Instant};

pub const QKTP_MAGIC: u16 = 0x514B; // 'QK'
pub const QKTP_VERSION: u8 = 1;
pub const QKTP_HEADER_LEN: usize = 16;
pub const AEAD_TAG_LEN: usize = 16;

/// Maximum plaintext payload per UDP datagram for video/data fragments.
/// With 16B QKTP header + 16B AEAD tag = 1232B total UDP payload (fits inside 1280B IPv6/tunnel MTU).
pub const MAX_UDP_PAYLOAD: usize = 1200;

pub const FLAG_ENCRYPTED: u8 = 0x01;
pub const FLAG_KEYFRAME_HINT: u8 = 0x02;
pub const FLAG_URGENT: u8 = 0x04;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[repr(u8)]
pub enum ChannelType {
    Handshake = 0x01,
    Keepalive = 0x02,
    VideoSlice = 0x10,
    VideoFecParity = 0x11,
    VideoNack = 0x12,
    AudioDownlink = 0x20,
    AudioUplink = 0x21,
    InputEvent = 0x30,
    ControlJson = 0x40,
    ReliableAck = 0x41,
    DetailPng = 0x50,
    FileTransfer = 0x60,
}

impl ChannelType {
    pub fn from_u8(v: u8) -> Option<Self> {
        match v {
            0x01 => Some(Self::Handshake),
            0x02 => Some(Self::Keepalive),
            0x10 => Some(Self::VideoSlice),
            0x11 => Some(Self::VideoFecParity),
            0x12 => Some(Self::VideoNack),
            0x20 => Some(Self::AudioDownlink),
            0x21 => Some(Self::AudioUplink),
            0x30 => Some(Self::InputEvent),
            0x40 => Some(Self::ControlJson),
            0x41 => Some(Self::ReliableAck),
            0x50 => Some(Self::DetailPng),
            0x60 => Some(Self::FileTransfer),
            _ => None,
        }
    }

    pub fn is_reliable(self) -> bool {
        matches!(self, Self::ControlJson | Self::DetailPng | Self::FileTransfer)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ProtocolError {
    Truncated,
    BadMagic,
    UnsupportedVersion(u8),
    UnknownChannel(u8),
    InvalidField,
}

/// Fixed 16-byte plaintext QKTP header (serves as ChaCha20-Poly1305 AAD).
/// Layout:
/// - [0..2]:   Magic = 0x514B ('QK')
/// - [2..3]:   Ver (high 4 bits = 1) | Flags (low 4 bits)
/// - [3..4]:   ChannelType
/// - [4..8]:   SessionID (u32 big-endian)
/// - [8..16]:  PacketSeq / Nonce counter (u64 big-endian)
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct QktpHeader {
    pub version: u8,
    pub flags: u8,
    pub channel: ChannelType,
    pub session_id: u32,
    pub packet_seq: u64,
}

impl QktpHeader {
    pub fn new(channel: ChannelType, flags: u8, session_id: u32, packet_seq: u64) -> Self {
        Self {
            version: QKTP_VERSION,
            flags: flags & 0x0F,
            channel,
            session_id,
            packet_seq,
        }
    }

    pub fn encode(&self, out: &mut [u8; QKTP_HEADER_LEN]) {
        out[0..2].copy_from_slice(&QKTP_MAGIC.to_be_bytes());
        out[2] = ((self.version & 0x0F) << 4) | (self.flags & 0x0F);
        out[3] = self.channel as u8;
        out[4..8].copy_from_slice(&self.session_id.to_be_bytes());
        out[8..16].copy_from_slice(&self.packet_seq.to_be_bytes());
    }

    pub fn to_bytes(&self) -> [u8; QKTP_HEADER_LEN] {
        let mut out = [0u8; QKTP_HEADER_LEN];
        self.encode(&mut out);
        out
    }

    pub fn decode(buf: &[u8]) -> Result<Self, ProtocolError> {
        if buf.len() < QKTP_HEADER_LEN {
            return Err(ProtocolError::Truncated);
        }
        let magic = u16::from_be_bytes([buf[0], buf[1]]);
        if magic != QKTP_MAGIC {
            return Err(ProtocolError::BadMagic);
        }
        let ver = (buf[2] >> 4) & 0x0F;
        if ver != QKTP_VERSION {
            return Err(ProtocolError::UnsupportedVersion(ver));
        }
        let flags = buf[2] & 0x0F;
        let channel = ChannelType::from_u8(buf[3]).ok_or(ProtocolError::UnknownChannel(buf[3]))?;
        let session_id = u32::from_be_bytes([buf[4], buf[5], buf[6], buf[7]]);
        let packet_seq = u64::from_be_bytes([
            buf[8], buf[9], buf[10], buf[11], buf[12], buf[13], buf[14], buf[15],
        ]);
        Ok(Self {
            version: ver,
            flags,
            channel,
            session_id,
            packet_seq,
        })
    }
}

/// 22-byte VideoSlice header inside `0x10` payload.
pub const VIDEO_SLICE_HEADER_LEN: usize = 22;
pub const MAX_VIDEO_FRAG_DATA: usize = MAX_UDP_PAYLOAD - VIDEO_SLICE_HEADER_LEN; // 1178 bytes

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct VideoSliceHeader {
    pub frame_id: u32,
    pub block_id: u16,      // frag_idx / 32
    pub frag_in_block: u8,  // frag_idx % 32 (0..31)
    pub block_k: u8,        // 1..=32
    pub frag_idx: u16,
    pub frag_total: u16,
    pub codec: u8,
    pub is_key: bool,
    pub pts_us: u64,
}

impl VideoSliceHeader {
    pub fn encode(&self, out: &mut Vec<u8>) {
        out.extend_from_slice(&self.frame_id.to_be_bytes());
        out.extend_from_slice(&self.block_id.to_be_bytes());
        out.push(self.frag_in_block);
        out.push(self.block_k);
        out.extend_from_slice(&self.frag_idx.to_be_bytes());
        out.extend_from_slice(&self.frag_total.to_be_bytes());
        out.push(self.codec);
        out.push(if self.is_key { 1 } else { 0 });
        out.extend_from_slice(&self.pts_us.to_be_bytes());
    }

    pub fn decode(buf: &[u8]) -> Result<(Self, &[u8]), ProtocolError> {
        if buf.len() < VIDEO_SLICE_HEADER_LEN {
            return Err(ProtocolError::Truncated);
        }
        let frame_id = u32::from_be_bytes([buf[0], buf[1], buf[2], buf[3]]);
        let block_id = u16::from_be_bytes([buf[4], buf[5]]);
        let frag_in_block = buf[6];
        let block_k = buf[7];
        let frag_idx = u16::from_be_bytes([buf[8], buf[9]]);
        let frag_total = u16::from_be_bytes([buf[10], buf[11]]);
        let codec = buf[12];
        let is_key = buf[13] != 0;
        let pts_us = u64::from_be_bytes([
            buf[14], buf[15], buf[16], buf[17], buf[18], buf[19], buf[20], buf[21],
        ]);
        if block_k == 0 || block_k > 32 || frag_in_block >= block_k || frag_total == 0 || frag_idx >= frag_total {
            return Err(ProtocolError::InvalidField);
        }
        if block_id != frag_idx / 32 || frag_in_block != (frag_idx % 32) as u8 {
            return Err(ProtocolError::InvalidField);
        }
        Ok((
            Self {
                frame_id,
                block_id,
                frag_in_block,
                block_k,
                frag_idx,
                frag_total,
                codec,
                is_key,
                pts_us,
            },
            &buf[VIDEO_SLICE_HEADER_LEN..],
        ))
    }
}

/// 9-byte VideoFecParity header inside `0x11` payload.
pub const VIDEO_FEC_HEADER_LEN: usize = 9;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct VideoFecParityHeader {
    pub frame_id: u32,
    pub block_id: u16,
    pub k: u8,
    pub m: u8,
    pub parity_idx: u8,
}

impl VideoFecParityHeader {
    pub fn encode(&self, out: &mut Vec<u8>) {
        out.extend_from_slice(&self.frame_id.to_be_bytes());
        out.extend_from_slice(&self.block_id.to_be_bytes());
        out.push(self.k);
        out.push(self.m);
        out.push(self.parity_idx);
    }

    pub fn decode(buf: &[u8]) -> Result<(Self, &[u8]), ProtocolError> {
        if buf.len() < VIDEO_FEC_HEADER_LEN {
            return Err(ProtocolError::Truncated);
        }
        let frame_id = u32::from_be_bytes([buf[0], buf[1], buf[2], buf[3]]);
        let block_id = u16::from_be_bytes([buf[4], buf[5]]);
        let k = buf[6];
        let m = buf[7];
        let parity_idx = buf[8];
        if k == 0 || k > 32 || m == 0 || parity_idx >= m {
            return Err(ProtocolError::InvalidField);
        }
        Ok((
            Self {
                frame_id,
                block_id,
                k,
                m,
                parity_idx,
            },
            &buf[VIDEO_FEC_HEADER_LEN..],
        ))
    }
}

/// 11-byte VideoNack message inside `0x12` payload.
pub const VIDEO_NACK_LEN: usize = 11;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct VideoNackMsg {
    pub frame_id: u32,
    pub block_id: u16,
    pub missing_bitmap: u32,
    pub pli_requested: bool,
}

impl VideoNackMsg {
    pub fn encode(&self) -> [u8; VIDEO_NACK_LEN] {
        let mut out = [0u8; VIDEO_NACK_LEN];
        out[0..4].copy_from_slice(&self.frame_id.to_be_bytes());
        out[4..6].copy_from_slice(&self.block_id.to_be_bytes());
        out[6..10].copy_from_slice(&self.missing_bitmap.to_be_bytes());
        out[10] = if self.pli_requested { 1 } else { 0 };
        out
    }

    pub fn decode(buf: &[u8]) -> Result<Self, ProtocolError> {
        if buf.len() < VIDEO_NACK_LEN {
            return Err(ProtocolError::Truncated);
        }
        Ok(Self {
            frame_id: u32::from_be_bytes([buf[0], buf[1], buf[2], buf[3]]),
            block_id: u16::from_be_bytes([buf[4], buf[5]]),
            missing_bitmap: u32::from_be_bytes([buf[6], buf[7], buf[8], buf[9]]),
            pli_requested: buf[10] != 0,
        })
    }
}

/// 13-byte Audio frame wire header (`0x20` / `0x21`).
pub const AUDIO_WIRE_HEADER_LEN: usize = 13;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AudioWirePacket {
    pub seq: u32,
    pub pts_us: u64,
    pub dtx_silence: bool,
    pub opus_payload: Vec<u8>,
}

impl AudioWirePacket {
    pub fn encode(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(AUDIO_WIRE_HEADER_LEN + self.opus_payload.len());
        out.extend_from_slice(&self.seq.to_be_bytes());
        out.extend_from_slice(&self.pts_us.to_be_bytes());
        out.push(if self.dtx_silence { 1 } else { 0 });
        out.extend_from_slice(&self.opus_payload);
        out
    }

    pub fn decode(buf: &[u8]) -> Result<Self, ProtocolError> {
        if buf.len() < AUDIO_WIRE_HEADER_LEN {
            return Err(ProtocolError::Truncated);
        }
        let seq = u32::from_be_bytes([buf[0], buf[1], buf[2], buf[3]]);
        let pts_us = u64::from_be_bytes([
            buf[4], buf[5], buf[6], buf[7], buf[8], buf[9], buf[10], buf[11],
        ]);
        let dtx_silence = buf[12] != 0;
        Ok(Self {
            seq,
            pts_us,
            dtx_silence,
            opus_payload: buf[AUDIO_WIRE_HEADER_LEN..].to_vec(),
        })
    }
}

/// 17-byte Keepalive/RTT probe (`0x02`).
pub const KEEPALIVE_LEN: usize = 17;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct KeepalivePacket {
    pub is_pong: bool,
    pub tx_ts_us: u64,
    pub echo_ts_us: u64,
}

impl KeepalivePacket {
    pub fn encode(&self) -> [u8; KEEPALIVE_LEN] {
        let mut out = [0u8; KEEPALIVE_LEN];
        out[0] = if self.is_pong { 1 } else { 0 };
        out[1..9].copy_from_slice(&self.tx_ts_us.to_be_bytes());
        out[9..17].copy_from_slice(&self.echo_ts_us.to_be_bytes());
        out
    }

    pub fn decode(buf: &[u8]) -> Result<Self, ProtocolError> {
        if buf.len() < KEEPALIVE_LEN {
            return Err(ProtocolError::Truncated);
        }
        Ok(Self {
            is_pong: buf[0] != 0,
            tx_ts_us: u64::from_be_bytes([
                buf[1], buf[2], buf[3], buf[4], buf[5], buf[6], buf[7], buf[8],
            ]),
            echo_ts_us: u64::from_be_bytes([
                buf[9], buf[10], buf[11], buf[12], buf[13], buf[14], buf[15], buf[16],
            ]),
        })
    }
}

/// Reliable ARQ segment header (6 bytes) for `0x40 ControlJson`, `0x50 DetailPng`, `0x60 FileTransfer`.
pub const RELIABLE_SEG_HEADER_LEN: usize = 6;
pub const MAX_RELIABLE_SEG_DATA: usize = MAX_UDP_PAYLOAD - RELIABLE_SEG_HEADER_LEN; // 1194 bytes
pub const RELIABLE_FLAG_FIRST: u8 = 0x01;
pub const RELIABLE_FLAG_LAST: u8 = 0x02;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReliableSegment {
    pub reliable_seq: u32,
    pub channel: ChannelType,
    pub seg_flags: u8,
    pub payload: Vec<u8>,
}

impl ReliableSegment {
    pub fn encode(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(RELIABLE_SEG_HEADER_LEN + self.payload.len());
        out.extend_from_slice(&self.reliable_seq.to_be_bytes());
        out.push(self.channel as u8);
        out.push(self.seg_flags);
        out.extend_from_slice(&self.payload);
        out
    }

    pub fn decode(buf: &[u8], outer_channel: ChannelType) -> Result<Self, ProtocolError> {
        if buf.len() < RELIABLE_SEG_HEADER_LEN {
            return Err(ProtocolError::Truncated);
        }
        let reliable_seq = u32::from_be_bytes([buf[0], buf[1], buf[2], buf[3]]);
        let ch = ChannelType::from_u8(buf[4]).unwrap_or(outer_channel);
        let seg_flags = buf[5];
        Ok(Self {
            reliable_seq,
            channel: ch,
            seg_flags,
            payload: buf[RELIABLE_SEG_HEADER_LEN..].to_vec(),
        })
    }
}

/// 16-byte `0x41 ReliableAck` payload.
pub const RELIABLE_ACK_LEN: usize = 16;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ReliableAckMsg {
    pub cum_ack: u32,     // highest contiguous reliable_seq received (0 = none yet if seq starts at 1)
    pub sack_bitmap: u64, // bit i corresponds to seq = cum_ack + 1 + i (i in 0..64)
    pub rwnd: u32,        // remaining receive window in segments
}

impl ReliableAckMsg {
    pub fn encode(&self) -> [u8; RELIABLE_ACK_LEN] {
        let mut out = [0u8; RELIABLE_ACK_LEN];
        out[0..4].copy_from_slice(&self.cum_ack.to_be_bytes());
        out[4..12].copy_from_slice(&self.sack_bitmap.to_be_bytes());
        out[12..16].copy_from_slice(&self.rwnd.to_be_bytes());
        out
    }

    pub fn decode(buf: &[u8]) -> Result<Self, ProtocolError> {
        if buf.len() < RELIABLE_ACK_LEN {
            return Err(ProtocolError::Truncated);
        }
        Ok(Self {
            cum_ack: u32::from_be_bytes([buf[0], buf[1], buf[2], buf[3]]),
            sack_bitmap: u64::from_be_bytes([
                buf[4], buf[5], buf[6], buf[7], buf[8], buf[9], buf[10], buf[11],
            ]),
            rwnd: u32::from_be_bytes([buf[12], buf[13], buf[14], buf[15]]),
        })
    }
}

#[derive(Debug, Clone)]
struct InflightReliableSeg {
    seg: ReliableSegment,
    wire_bytes: Vec<u8>,
    last_sent: Instant,
    tx_count: u32,
}

/// Reliable ARQ sender with sliding window, adaptive SRTT/RTO, SACK handling, and rwnd backpressure.
pub struct ReliableSender {
    next_seq: u32, // starts at 1
    inflight: BTreeMap<u32, InflightReliableSeg>,
    pending: VecDeque<ReliableSegment>,
    peer_rwnd: u32,
    max_window: usize,
    srtt_us: f64,
    rttvar_us: f64,
    rto: Duration,
}

impl ReliableSender {
    pub fn new() -> Self {
        Self {
            next_seq: 1,
            inflight: BTreeMap::new(),
            pending: VecDeque::new(),
            peer_rwnd: 256,
            max_window: 256,
            srtt_us: 20_000.0,
            rttvar_us: 10_000.0,
            rto: Duration::from_millis(60),
        }
    }

    pub fn enqueue_message(&mut self, channel: ChannelType, data: &[u8]) -> Vec<(ChannelType, Vec<u8>)> {
        let now = Instant::now();
        if data.is_empty() {
            let seq = self.next_seq;
            self.next_seq = self.next_seq.wrapping_add(1).max(1);
            self.pending.push_back(ReliableSegment {
                reliable_seq: seq,
                channel,
                seg_flags: RELIABLE_FLAG_FIRST | RELIABLE_FLAG_LAST,
                payload: Vec::new(),
            });
        } else {
            let total_chunks = (data.len() + MAX_RELIABLE_SEG_DATA - 1) / MAX_RELIABLE_SEG_DATA;
            for (idx, chunk) in data.chunks(MAX_RELIABLE_SEG_DATA).enumerate() {
                let seq = self.next_seq;
                self.next_seq = self.next_seq.wrapping_add(1).max(1);
                let mut flags = 0u8;
                if idx == 0 {
                    flags |= RELIABLE_FLAG_FIRST;
                }
                if idx + 1 == total_chunks {
                    flags |= RELIABLE_FLAG_LAST;
                }
                self.pending.push_back(ReliableSegment {
                    reliable_seq: seq,
                    channel,
                    seg_flags: flags,
                    payload: chunk.to_vec(),
                });
            }
        }
        self.drain_sendable(now)
    }

    pub fn drain_sendable(&mut self, now: Instant) -> Vec<(ChannelType, Vec<u8>)> {
        let mut out = Vec::new();
        let allowed = (self.peer_rwnd as usize).min(self.max_window).max(1);
        while self.inflight.len() < allowed {
            let Some(seg) = self.pending.pop_front() else {
                break;
            };
            let wire_bytes = seg.encode();
            let ch = seg.channel;
            let seq = seg.reliable_seq;
            out.push((ch, wire_bytes.clone()));
            self.inflight.insert(
                seq,
                InflightReliableSeg {
                    seg,
                    wire_bytes,
                    last_sent: now,
                    tx_count: 1,
                },
            );
        }
        out
    }

    pub fn on_ack(&mut self, ack: ReliableAckMsg, now: Instant) -> Vec<(ChannelType, Vec<u8>)> {
        self.peer_rwnd = ack.rwnd.max(1);

        // Remove all segments <= cum_ack (using serial arithmetic for u32 > 0)
        let mut acked_seqs = Vec::new();
        for (&seq, entry) in &self.inflight {
            if seq <= ack.cum_ack {
                acked_seqs.push((seq, entry.tx_count == 1, entry.last_sent));
            } else {
                let offset = seq - ack.cum_ack;
                if offset >= 1 && offset <= 64 {
                    let bit = 1u64 << (offset - 1);
                    if (ack.sack_bitmap & bit) != 0 {
                        acked_seqs.push((seq, entry.tx_count == 1, entry.last_sent));
                    }
                }
            }
        }

        for (seq, first_tx, sent_at) in acked_seqs {
            if first_tx {
                let sample_us = now.saturating_duration_since(sent_at).as_micros() as f64;
                if sample_us > 0.0 {
                    self.update_rto(sample_us);
                }
            }
            self.inflight.remove(&seq);
        }

        // Fast retransmit holes skipped by SACK
        let mut out = Vec::new();
        if ack.sack_bitmap != 0 {
            let max_sacked_offset = 64 - ack.sack_bitmap.leading_zeros();
            let min_retransmit_interval = Duration::from_millis(8);
            for entry in self.inflight.values_mut() {
                if entry.seg.reliable_seq > ack.cum_ack
                    && entry.seg.reliable_seq < ack.cum_ack + max_sacked_offset
                    && now.saturating_duration_since(entry.last_sent) >= min_retransmit_interval
                {
                    entry.last_sent = now;
                    entry.tx_count += 1;
                    out.push((entry.seg.channel, entry.wire_bytes.clone()));
                }
            }
        }

        out.extend(self.drain_sendable(now));
        out
    }

    pub fn poll_retransmits(&mut self, now: Instant) -> Vec<(ChannelType, Vec<u8>)> {
        let mut out = Vec::new();
        let rto = self.rto;
        for entry in self.inflight.values_mut() {
            let backoff = 1u32 << entry.tx_count.saturating_sub(1).min(4);
            let wait = rto.saturating_mul(backoff).min(Duration::from_millis(1500));
            if now.saturating_duration_since(entry.last_sent) >= wait {
                entry.last_sent = now;
                entry.tx_count += 1;
                out.push((entry.seg.channel, entry.wire_bytes.clone()));
            }
        }
        out
    }

    pub fn inflight_count(&self) -> usize {
        self.inflight.len() + self.pending.len()
    }

    pub fn rtt_us(&self) -> u64 {
        self.srtt_us.max(0.0) as u64
    }

    fn update_rto(&mut self, sample_us: f64) {
        let err = (sample_us - self.srtt_us).abs();
        self.rttvar_us = 0.75 * self.rttvar_us + 0.25 * err;
        self.srtt_us = 0.875 * self.srtt_us + 0.125 * sample_us;
        let rto_us = (self.srtt_us + 4.0 * self.rttvar_us).clamp(20_000.0, 2_000_000.0);
        self.rto = Duration::from_micros(rto_us as u64);
    }
}

/// Reliable ARQ receiver: reorders segments, reassembles chunked messages, emits `0x41 ReliableAck`.
pub struct ReliableReceiver {
    next_expected_seq: u32, // starts at 1
    ooo_buf: BTreeMap<u32, ReliableSegment>,
    max_buf: usize,
    assembling_channel: Option<ChannelType>,
    assembling_buf: Vec<u8>,
    needs_ack: bool,
}

impl ReliableReceiver {
    pub fn new() -> Self {
        Self {
            next_expected_seq: 1,
            ooo_buf: BTreeMap::new(),
            max_buf: 512,
            assembling_channel: None,
            assembling_buf: Vec::new(),
            needs_ack: false,
        }
    }

    pub fn on_segment(&mut self, seg: ReliableSegment) -> Vec<(ChannelType, Vec<u8>)> {
        self.needs_ack = true;
        if seg.reliable_seq >= self.next_expected_seq && self.ooo_buf.len() < self.max_buf {
            self.ooo_buf.entry(seg.reliable_seq).or_insert(seg);
        }

        let mut delivered = Vec::new();
        while let Some(next_seg) = self.ooo_buf.remove(&self.next_expected_seq) {
            self.next_expected_seq = self.next_expected_seq.wrapping_add(1).max(1);
            if (next_seg.seg_flags & RELIABLE_FLAG_FIRST) != 0 {
                self.assembling_channel = Some(next_seg.channel);
                self.assembling_buf.clear();
            }
            if self.assembling_channel.is_none() {
                self.assembling_channel = Some(next_seg.channel);
            }
            self.assembling_buf.extend_from_slice(&next_seg.payload);
            if (next_seg.seg_flags & RELIABLE_FLAG_LAST) != 0 {
                let ch = self.assembling_channel.take().unwrap_or(next_seg.channel);
                let msg = std::mem::take(&mut self.assembling_buf);
                delivered.push((ch, msg));
            }
        }
        delivered
    }

    pub fn take_ack(&mut self) -> Option<ReliableAckMsg> {
        if !self.needs_ack {
            return None;
        }
        self.needs_ack = false;
        Some(self.build_ack())
    }

    pub fn build_ack(&self) -> ReliableAckMsg {
        let cum_ack = self.next_expected_seq.saturating_sub(1);
        let mut sack_bitmap = 0u64;
        for &seq in self.ooo_buf.keys() {
            if seq > cum_ack {
                let offset = seq - cum_ack;
                if offset >= 1 && offset <= 64 {
                    sack_bitmap |= 1u64 << (offset - 1);
                }
            }
        }
        let rwnd = self.max_buf.saturating_sub(self.ooo_buf.len()) as u32;
        ReliableAckMsg {
            cum_ack,
            sack_bitmap,
            rwnd: rwnd.max(1),
        }
    }
}

/// Lightweight token-bucket bitrate pacer + congestion advisor.
pub struct BitratePacer {
    target_bps: u64,
    tokens_bytes: f64,
    max_burst_bytes: f64,
    last_refill: Instant,
    last_adapt_at: Instant,
}

impl BitratePacer {
    pub fn new(initial_bps: u64) -> Self {
        let now = Instant::now();
        Self {
            target_bps: initial_bps.clamp(4_000_000, 120_000_000),
            tokens_bytes: 256_000.0,
            max_burst_bytes: 512_000.0,
            last_refill: now,
            last_adapt_at: now,
        }
    }

    pub fn account_tx(&mut self, bytes: usize, now: Instant) {
        let dt = now.saturating_duration_since(self.last_refill).as_secs_f64();
        self.last_refill = now;
        let rate_bytes_per_sec = (self.target_bps as f64) / 8.0;
        self.tokens_bytes = (self.tokens_bytes + dt * rate_bytes_per_sec).min(self.max_burst_bytes);
        self.tokens_bytes -= bytes as f64;
    }

    pub fn target_bps(&self) -> u64 {
        self.target_bps
    }

    pub fn on_loss_signal(&mut self, loss_ppm: u32, now: Instant) -> Option<u64> {
        if now.saturating_duration_since(self.last_adapt_at) < Duration::from_millis(500) {
            return None;
        }
        if loss_ppm > 30_000 {
            self.last_adapt_at = now;
            let next = ((self.target_bps as f64) * 0.80) as u64;
            self.target_bps = next.clamp(4_000_000, 120_000_000);
            Some(self.target_bps)
        } else if loss_ppm < 2_000 && self.target_bps < 80_000_000 {
            self.last_adapt_at = now;
            let next = ((self.target_bps as f64) * 1.05) as u64;
            self.target_bps = next.clamp(4_000_000, 120_000_000);
            Some(self.target_bps)
        } else {
            None
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn qktp_header_roundtrip() {
        let hdr = QktpHeader::new(ChannelType::VideoSlice, FLAG_ENCRYPTED | FLAG_KEYFRAME_HINT, 0x1234ABCD, 0x0102030405060708);
        let bytes = hdr.to_bytes();
        assert_eq!(bytes.len(), 16);
        let dec = QktpHeader::decode(&bytes).unwrap();
        assert_eq!(dec, hdr);
    }

    #[test]
    fn qktp_header_rejects_bad_magic_and_short() {
        assert_eq!(QktpHeader::decode(&[0u8; 10]), Err(ProtocolError::Truncated));
        let mut bad = QktpHeader::new(ChannelType::Keepalive, 0, 1, 1).to_bytes();
        bad[0] = 0x00;
        assert_eq!(QktpHeader::decode(&bad), Err(ProtocolError::BadMagic));
    }

    #[test]
    fn reliable_arq_reorders_and_retransmits() {
        let mut tx = ReliableSender::new();
        let mut rx = ReliableReceiver::new();
        let now = Instant::now();

        // 3000-byte payload spans 3 reliable segments (> 1194 B each)
        let payload: Vec<u8> = (0..3000).map(|i| (i % 251) as u8).collect();
        let segs = tx.enqueue_message(ChannelType::DetailPng, &payload);
        assert_eq!(segs.len(), 3);

        // Simulate dropping segment 0, delivering segments 1 and 2 out of order
        assert!(rx.on_segment(ReliableSegment::decode(&segs[1].1, segs[1].0).unwrap()).is_empty());
        assert!(rx.on_segment(ReliableSegment::decode(&segs[2].1, segs[2].0).unwrap()).is_empty());
        let ack = rx.take_ack().unwrap();
        assert_eq!(ack.cum_ack, 0);
        // seq=1 is missing (bit 0 = 0), seq=2 (bit 1) and seq=3 (bit 2) are SACKed => 0b110
        assert_eq!(ack.sack_bitmap & 0b111, 0b110);

        // Sender receives SACK and fast-retransmits missing segment 0
        let retx = tx.on_ack(ack, now + Duration::from_millis(20));
        assert_eq!(retx.len(), 1);
        let delivered = rx.on_segment(ReliableSegment::decode(&retx[0].1, retx[0].0).unwrap());
        assert_eq!(delivered.len(), 1);
        assert_eq!(delivered[0].0, ChannelType::DetailPng);
        assert_eq!(delivered[0].1, payload);

        let ack2 = rx.take_ack().unwrap();
        assert_eq!(ack2.cum_ack, 3);
        tx.on_ack(ack2, now + Duration::from_millis(30));
        assert_eq!(tx.inflight_count(), 0);
    }
}
