use std::collections::{BTreeMap, HashMap, VecDeque};
use std::time::{Duration, Instant};

use crate::protocol::{
    ChannelType, VideoFecParityHeader, VideoNackMsg, VideoSliceHeader, MAX_VIDEO_FRAG_DATA,
    VIDEO_FEC_HEADER_LEN, VIDEO_SLICE_HEADER_LEN,
};

// GF(2^8) primitive polynomial 0x11D (x^8 + x^4 + x^3 + x^2 + 1)
struct Gf256Tables {
    exp: [u8; 512],
    log: [u8; 256],
}

const fn build_gf256_tables() -> Gf256Tables {
    let mut exp = [0u8; 512];
    let mut log = [0u8; 256];
    let mut x: u16 = 1;
    let mut i = 0;
    while i < 255 {
        exp[i] = x as u8;
        log[x as usize] = i as u8;
        x <<= 1;
        if (x & 0x100) != 0 {
            x ^= 0x11D;
        }
        i += 1;
    }
    let mut j = 255;
    while j < 512 {
        exp[j] = exp[j - 255];
        j += 1;
    }
    Gf256Tables { exp, log }
}

static GF_TABLES: Gf256Tables = build_gf256_tables();

#[inline]
fn gf_mul(a: u8, b: u8) -> u8 {
    if a == 0 || b == 0 {
        0
    } else {
        GF_TABLES.exp[(GF_TABLES.log[a as usize] as usize) + (GF_TABLES.log[b as usize] as usize)]
    }
}

#[inline]
fn gf_inv(a: u8) -> u8 {
    debug_assert!(a != 0);
    GF_TABLES.exp[255 - (GF_TABLES.log[a as usize] as usize)]
}

#[inline]
fn gf_mul_add_slice(dst: &mut [u8], src: &[u8], coeff: u8) {
    if coeff == 0 {
        return;
    }
    if coeff == 1 {
        for (d, s) in dst.iter_mut().zip(src.iter()) {
            *d ^= *s;
        }
        return;
    }
    let log_c = GF_TABLES.log[coeff as usize] as usize;
    for (d, &s) in dst.iter_mut().zip(src.iter()) {
        if s != 0 {
            *d ^= GF_TABLES.exp[log_c + (GF_TABLES.log[s as usize] as usize)];
        }
    }
}

/// Cauchy encoding matrix entry for systematic RS over GF(2^8):
/// x_i = i (0..m), y_j = 32 + j (0..k). Since x_i != y_j and k <= 32, m <= 32,
/// every square submatrix is guaranteed invertible over GF(2^8).
#[inline]
fn cauchy_entry(parity_row: usize, data_col: usize) -> u8 {
    gf_inv((parity_row as u8) ^ (32u8 + data_col as u8))
}

/// Encode `m` systematic parity shards from `k` equal-length data shards (`k <= 32`, `m <= 32`).
pub fn fec_encode_block(data_shards: &[Vec<u8>], m: usize) -> Vec<Vec<u8>> {
    let k = data_shards.len();
    if k == 0 || m == 0 {
        return Vec::new();
    }
    let shard_len = data_shards[0].len();
    let mut parities = vec![vec![0u8; shard_len]; m];
    if m == 1 {
        // Fast XOR path
        let p = &mut parities[0];
        for shard in data_shards {
            for (d, &s) in p.iter_mut().zip(shard.iter()) {
                *d ^= s;
            }
        }
        return parities;
    }

    for (row, p) in parities.iter_mut().enumerate() {
        for (col, shard) in data_shards.iter().enumerate() {
            let c = cauchy_entry(row, col);
            gf_mul_add_slice(p, shard, c);
        }
    }
    parities
}

/// Recover missing data shards knowing `m` (whether `m == 1` XOR or `m >= 2` Cauchy RS).
pub fn fec_recover_block(
    k: usize,
    m: usize,
    shard_len: usize,
    data_shards: &[Option<Vec<u8>>],
    parity_shards: &[(usize, Vec<u8>)],
) -> Result<Vec<(usize, Vec<u8>)>, ()> {
    if k == 0 || k > 32 || m == 0 || data_shards.len() != k || shard_len == 0 {
        return Err(());
    }
    let missing: Vec<usize> = data_shards
        .iter()
        .enumerate()
        .filter_map(|(i, s)| if s.is_none() { Some(i) } else { None })
        .collect();
    if missing.is_empty() {
        return Ok(Vec::new());
    }
    if parity_shards.len() < missing.len() {
        return Err(());
    }

    // Fast path for m == 1 XOR
    if m == 1 {
        if missing.len() != 1 {
            return Err(());
        }
        let miss_idx = missing[0];
        let (_, p_shard) = parity_shards.iter().find(|(idx, _)| *idx == 0).ok_or(())?;
        if p_shard.len() != shard_len {
            return Err(());
        }
        let mut rec = p_shard.clone();
        for (i, s) in data_shards.iter().enumerate() {
            if i != miss_idx {
                let d = s.as_ref().ok_or(())?;
                if d.len() != shard_len {
                    return Err(());
                }
                for (r, &b) in rec.iter_mut().zip(d.iter()) {
                    *r ^= b;
                }
            }
        }
        return Ok(vec![(miss_idx, rec)]);
    }

    // General GF(2^8) Cauchy elimination using only the `missing.len() x missing.len()` submatrix!
    // First subtract known data shards from the selected `missing.len()` parity shards:
    // sum_{j in missing} C[p_r, j] * D_j = P_{p_r} ^ sum_{j in present} C[p_r, j] * D_j
    let r_count = missing.len();
    let mut mat = vec![vec![0u8; r_count]; r_count];
    let mut rhs = Vec::with_capacity(r_count);

    for row in 0..r_count {
        let (p_idx, p_shard) = &parity_shards[row];
        if p_shard.len() != shard_len {
            return Err(());
        }
        let mut b_vec = p_shard.clone();
        for (j, opt_d) in data_shards.iter().enumerate() {
            if let Some(d) = opt_d {
                if d.len() != shard_len {
                    return Err(());
                }
                let coeff = cauchy_entry(*p_idx, j);
                gf_mul_add_slice(&mut b_vec, d, coeff);
            }
        }
        for (col, &miss_j) in missing.iter().enumerate() {
            mat[row][col] = cauchy_entry(*p_idx, miss_j);
        }
        rhs.push(b_vec);
    }

    // Gauss-Jordan elimination on r_count x r_count over GF(2^8)
    for col in 0..r_count {
        let pivot_row = (col..r_count).find(|&r| mat[r][col] != 0).ok_or(())?;
        if pivot_row != col {
            mat.swap(col, pivot_row);
            rhs.swap(col, pivot_row);
        }
        let inv_piv = gf_inv(mat[col][col]);
        if inv_piv != 1 {
            for c in col..r_count {
                mat[col][c] = gf_mul(mat[col][c], inv_piv);
            }
            for byte in rhs[col].iter_mut() {
                *byte = gf_mul(*byte, inv_piv);
            }
        }
        let (head, rest) = rhs.split_at_mut(col);
        let (pivot_slice, bot_rhs) = rest.split_at_mut(1);
        let pivot_rhs = &pivot_slice[0];
        for r in 0..r_count {
            if r == col {
                continue;
            }
            let factor = mat[r][col];
            if factor == 0 {
                continue;
            }
            for c in col..r_count {
                let p_val = mat[col][c];
                mat[r][c] ^= gf_mul(factor, p_val);
            }
            if r < col {
                gf_mul_add_slice(&mut head[r], pivot_rhs, factor);
            } else {
                gf_mul_add_slice(&mut bot_rhs[r - col - 1], pivot_rhs, factor);
            }
        }
    }

    let mut out = Vec::with_capacity(r_count);
    for (idx, miss_j) in missing.into_iter().enumerate() {
        out.push((miss_j, std::mem::take(&mut rhs[idx])));
    }
    Ok(out)
}

#[inline]
fn encode_len_prefixed_shard(slice_data: &[u8], shard_len: usize) -> Vec<u8> {
    let mut shard = vec![0u8; shard_len];
    let len = slice_data.len().min(u16::MAX as usize) as u16;
    shard[0..2].copy_from_slice(&len.to_be_bytes());
    shard[2..2 + slice_data.len()].copy_from_slice(slice_data);
    shard
}

#[inline]
fn decode_len_prefixed_shard(shard: &[u8]) -> Result<Vec<u8>, ()> {
    if shard.len() < 2 {
        return Err(());
    }
    let len = u16::from_be_bytes([shard[0], shard[1]]) as usize;
    if 2 + len > shard.len() {
        return Err(());
    }
    Ok(shard[2..2 + len].to_vec())
}

/// Sender-side 512ms ring cache + frame packetizer with chunked FEC (`k <= 32`).
struct CachedFrame {
    created_at: Instant,
    slices: Vec<Vec<u8>>, // indexed by frag_idx, stores VideoSlice payload
}

pub struct VideoTxFec {
    next_frame_id: u32,
    fec_parity_pct: u8,
    cache_ttl: Duration,
    cache: BTreeMap<u32, CachedFrame>,
    cache_order: VecDeque<u32>,
}

impl VideoTxFec {
    pub fn new(fec_parity_pct: u8) -> Self {
        Self {
            next_frame_id: 1,
            fec_parity_pct: fec_parity_pct.min(100),
            cache_ttl: Duration::from_millis(512),
            cache: BTreeMap::new(),
            cache_order: VecDeque::new(),
        }
    }

    pub fn packetize_frame(
        &mut self,
        codec: u8,
        is_key: bool,
        pts_us: u64,
        data: &[u8],
        now: Instant,
    ) -> (u32, Vec<(ChannelType, Vec<u8>)>) {
        self.evict_expired(now);

        let frame_id = self.next_frame_id;
        self.next_frame_id = self.next_frame_id.wrapping_add(1).max(1);

        let chunks: Vec<&[u8]> = if data.is_empty() {
            vec![&[]]
        } else {
            data.chunks(MAX_VIDEO_FRAG_DATA).collect()
        };
        let frag_total = chunks.len().min(u16::MAX as usize) as u16;

        let mut packets = Vec::with_capacity(chunks.len() + chunks.len() / 4 + 2);
        let mut cached_slices = Vec::with_capacity(chunks.len());

        let num_blocks = (chunks.len() + 31) / 32;
        for block_idx in 0..num_blocks {
            let start = block_idx * 32;
            let end = (start + 32).min(chunks.len());
            let block_k = (end - start) as u8;

            let max_data_len = chunks[start..end]
                .iter()
                .map(|c| c.len())
                .max()
                .unwrap_or(0);
            let shard_len = 2 + max_data_len;

            let mut block_shards = if self.fec_parity_pct > 0 {
                Vec::with_capacity(block_k as usize)
            } else {
                Vec::new()
            };

            for (in_block, chunk) in chunks[start..end].iter().enumerate() {
                let frag_idx = (start + in_block) as u16;
                let hdr = VideoSliceHeader {
                    frame_id,
                    block_id: block_idx as u16,
                    frag_in_block: in_block as u8,
                    block_k,
                    frag_idx,
                    frag_total,
                    codec,
                    is_key,
                    pts_us,
                };
                let mut payload = Vec::with_capacity(VIDEO_SLICE_HEADER_LEN + chunk.len());
                hdr.encode(&mut payload);
                payload.extend_from_slice(chunk);
                cached_slices.push(payload.clone());
                packets.push((ChannelType::VideoSlice, payload));

                if self.fec_parity_pct > 0 {
                    block_shards.push(encode_len_prefixed_shard(chunk, shard_len));
                }
            }

            if self.fec_parity_pct > 0 {
                let m_raw = ((block_k as u32 * self.fec_parity_pct as u32) + 99) / 100;
                let m = (m_raw as usize).clamp(1, 32);
                let parities = fec_encode_block(&block_shards, m);
                for (p_idx, p_bytes) in parities.into_iter().enumerate() {
                    let fh = VideoFecParityHeader {
                        frame_id,
                        block_id: block_idx as u16,
                        k: block_k,
                        m: m as u8,
                        parity_idx: p_idx as u8,
                    };
                    let mut payload = Vec::with_capacity(VIDEO_FEC_HEADER_LEN + p_bytes.len());
                    fh.encode(&mut payload);
                    payload.extend_from_slice(&p_bytes);
                    packets.push((ChannelType::VideoFecParity, payload));
                }
            }
        }

        self.cache.insert(
            frame_id,
            CachedFrame {
                created_at: now,
                slices: cached_slices,
            },
        );
        self.cache_order.push_back(frame_id);
        (frame_id, packets)
    }

    /// Lookup slices requested by `VideoNackMsg`. Returns `(retransmit_payloads, needs_pli)`.
    pub fn handle_nack(&mut self, nack: VideoNackMsg, now: Instant) -> (Vec<Vec<u8>>, bool) {
        self.evict_expired(now);
        let Some(frame) = self.cache.get(&nack.frame_id) else {
            return (Vec::new(), true);
        };
        let base_idx = (nack.block_id as usize) * 32;
        let mut retx = Vec::new();
        for bit in 0..32 {
            if (nack.missing_bitmap & (1u32 << bit)) != 0 {
                let frag_idx = base_idx + bit;
                if let Some(pkt) = frame.slices.get(frag_idx) {
                    retx.push(pkt.clone());
                }
            }
        }
        let need_pli = nack.pli_requested || retx.is_empty();
        (retx, need_pli)
    }

    fn evict_expired(&mut self, now: Instant) {
        while let Some(&fid) = self.cache_order.front() {
            let expired = self
                .cache
                .get(&fid)
                .map(|c| now.saturating_duration_since(c.created_at) > self.cache_ttl)
                .unwrap_or(true);
            if expired || self.cache_order.len() > 64 {
                self.cache_order.pop_front();
                self.cache.remove(&fid);
            } else {
                break;
            }
        }
    }
}

/// Assembled video frame output.
#[derive(Debug, Clone)]
pub struct AssembledVideoFrame {
    pub frame_id: u32,
    pub codec: u8,
    pub is_key: bool,
    pub pts_us: u64,
    pub data: Vec<u8>,
}

struct BlockRx {
    k: u8,
    m: u8,
    received_mask: u32,
    slices: Vec<Option<Vec<u8>>>,
    parities: HashMap<usize, Vec<u8>>,
    shard_len: usize,
    completed: bool,
    first_seen: Instant,
    last_nack_at: Option<Instant>,
    nack_count: u8,
}

impl BlockRx {
    fn new(k: u8, now: Instant) -> Self {
        Self {
            k,
            m: 0,
            received_mask: 0,
            slices: vec![None; k as usize],
            parities: HashMap::new(),
            shard_len: 0,
            completed: false,
            first_seen: now,
            last_nack_at: None,
            nack_count: 0,
        }
    }

    fn expected_mask(&self) -> u32 {
        if self.k >= 32 {
            u32::MAX
        } else {
            (1u32 << self.k) - 1
        }
    }

    fn try_fec_recover(&mut self) -> u32 {
        if self.completed || self.m == 0 || self.shard_len < 2 {
            return 0;
        }
        let present_data = (self.received_mask & self.expected_mask()).count_ones() as usize;
        let k = self.k as usize;
        if present_data == k {
            self.completed = true;
            return 0;
        }
        if present_data + self.parities.len() < k {
            return 0;
        }

        let mut padded_data: Vec<Option<Vec<u8>>> = Vec::with_capacity(k);
        for opt in &self.slices {
            padded_data.push(opt.as_ref().map(|s| encode_len_prefixed_shard(s, self.shard_len)));
        }
        let mut parity_vec: Vec<(usize, Vec<u8>)> = self
            .parities
            .iter()
            .filter(|(_, p)| p.len() == self.shard_len)
            .map(|(&idx, p)| (idx, p.clone()))
            .collect();
        parity_vec.sort_by_key(|(idx, _)| *idx);

        if let Ok(recovered) = fec_recover_block(k, self.m as usize, self.shard_len, &padded_data, &parity_vec) {
            let mut count = 0u32;
            for (idx, shard) in recovered {
                if let Ok(orig) = decode_len_prefixed_shard(&shard) {
                    self.slices[idx] = Some(orig);
                    self.received_mask |= 1u32 << idx;
                    count += 1;
                }
            }
            if (self.received_mask & self.expected_mask()) == self.expected_mask() {
                self.completed = true;
            }
            return count;
        }
        0
    }
}

struct FrameRx {
    frame_id: u32,
    frag_total: u16,
    codec: u8,
    is_key: bool,
    pts_us: u64,
    blocks: BTreeMap<u16, BlockRx>,
    created_at: Instant,
    delivered: bool,
    highest_block_seen: u16,
}

pub struct VideoRxAssembler {
    frames: BTreeMap<u32, FrameRx>,
    last_delivered_frame_id: u32,
    last_pli_at: Option<Instant>,
    pub fec_recovered_count: u32,
    pub nack_sent_count: u32,
    pub total_expected_frags: u64,
    pub total_lost_frags: u64,
}

impl VideoRxAssembler {
    pub fn new() -> Self {
        Self {
            frames: BTreeMap::new(),
            last_delivered_frame_id: 0,
            last_pli_at: None,
            fec_recovered_count: 0,
            nack_sent_count: 0,
            total_expected_frags: 0,
            total_lost_frags: 0,
        }
    }

    pub fn on_slice(&mut self, hdr: VideoSliceHeader, slice_data: &[u8], now: Instant) -> Option<AssembledVideoFrame> {
        if hdr.frame_id <= self.last_delivered_frame_id && self.last_delivered_frame_id.wrapping_sub(hdr.frame_id) < 10_000 {
            return None;
        }
        let frame = self.frames.entry(hdr.frame_id).or_insert_with(|| FrameRx {
            frame_id: hdr.frame_id,
            frag_total: 0,
            codec: hdr.codec,
            is_key: hdr.is_key,
            pts_us: hdr.pts_us,
            blocks: BTreeMap::new(),
            created_at: now,
            delivered: false,
            highest_block_seen: 0,
        });
        if frame.frag_total == 0 {
            frame.frag_total = hdr.frag_total;
            frame.codec = hdr.codec;
            frame.is_key = hdr.is_key;
            frame.pts_us = hdr.pts_us;
            self.total_expected_frags += hdr.frag_total as u64;
        }
        if frame.delivered || frame.frag_total == 0 {
            return None;
        }
        frame.highest_block_seen = frame.highest_block_seen.max(hdr.block_id);
        let block = frame
            .blocks
            .entry(hdr.block_id)
            .or_insert_with(|| BlockRx::new(hdr.block_k, now));

        let idx = hdr.frag_in_block as usize;
        if idx < block.slices.len() && block.slices[idx].is_none() {
            block.slices[idx] = Some(slice_data.to_vec());
            block.received_mask |= 1u32 << idx;
            block.shard_len = block.shard_len.max(2 + slice_data.len());
            if (block.received_mask & block.expected_mask()) == block.expected_mask() {
                block.completed = true;
            } else {
                let rec = block.try_fec_recover();
                self.fec_recovered_count += rec;
            }
        }

        self.try_complete_frame(hdr.frame_id)
    }

    pub fn on_fec_parity(&mut self, hdr: VideoFecParityHeader, parity_data: &[u8], now: Instant) -> Option<AssembledVideoFrame> {
        if hdr.frame_id <= self.last_delivered_frame_id && self.last_delivered_frame_id.wrapping_sub(hdr.frame_id) < 10_000 {
            return None;
        }
        if hdr.k == 0 || hdr.k > 32 || hdr.m == 0 || hdr.m > 32 || hdr.parity_idx >= hdr.m || parity_data.len() < 2 {
            return None;
        }
        let frame = self.frames.entry(hdr.frame_id).or_insert_with(|| FrameRx {
            frame_id: hdr.frame_id,
            frag_total: 0,
            codec: 0,
            is_key: false,
            pts_us: 0,
            blocks: BTreeMap::new(),
            created_at: now,
            delivered: false,
            highest_block_seen: 0,
        });
        if frame.delivered {
            return None;
        }
        let block = frame
            .blocks
            .entry(hdr.block_id)
            .or_insert_with(|| BlockRx::new(hdr.k, now));
        if block.k != hdr.k {
            return None;
        }
        block.m = block.m.max(hdr.m);
        block.shard_len = block.shard_len.max(parity_data.len());
        block.parities.entry(hdr.parity_idx as usize).or_insert_with(|| parity_data.to_vec());
        let rec = block.try_fec_recover();
        self.fec_recovered_count += rec;

        self.try_complete_frame(hdr.frame_id)
    }

    fn try_complete_frame(&mut self, frame_id: u32) -> Option<AssembledVideoFrame> {
        let frame = self.frames.get_mut(&frame_id)?;
        if frame.delivered || frame.frag_total == 0 {
            return None;
        }
        let expected_blocks = (frame.frag_total as usize + 31) / 32;
        if frame.blocks.len() < expected_blocks {
            return None;
        }
        for b_idx in 0..expected_blocks {
            let Some(b) = frame.blocks.get(&(b_idx as u16)) else {
                return None;
            };
            if !b.completed {
                return None;
            }
        }

        let mut data = Vec::new();
        for b_idx in 0..expected_blocks {
            if let Some(b) = frame.blocks.get(&(b_idx as u16)) {
                for s in &b.slices {
                    if let Some(bytes) = s {
                        data.extend_from_slice(bytes);
                    }
                }
            }
        }
        frame.delivered = true;
        let out = AssembledVideoFrame {
            frame_id: frame.frame_id,
            codec: frame.codec,
            is_key: frame.is_key,
            pts_us: frame.pts_us,
            data,
        };
        self.last_delivered_frame_id = self.last_delivered_frame_id.max(frame_id);
        self.frames.remove(&frame_id);
        Some(out)
    }

    /// Poll pending NACKs / PLI requests and expire stale unrecovered frames.
    pub fn poll_nacks(&mut self, enable_nack: bool, now: Instant) -> Vec<VideoNackMsg> {
        let mut nacks = Vec::new();
        let highest_frame_id = self.frames.keys().copied().max().unwrap_or(0);
        let mut expired_frames = Vec::new();

        for (&fid, frame) in &mut self.frames {
            let age = now.saturating_duration_since(frame.created_at);
            if age > Duration::from_millis(250) {
                expired_frames.push(fid);
                continue;
            }
            if !enable_nack {
                continue;
            }
            let newer_frame_exists = highest_frame_id > fid;
            for (&bid, block) in &mut frame.blocks {
                if block.completed {
                    continue;
                }
                let newer_block_exists = frame.highest_block_seen > bid || newer_frame_exists;
                let gap_age = now.saturating_duration_since(block.first_seen);
                let ready_by_reorder = newer_block_exists || gap_age >= Duration::from_millis(3);
                let retry_ok = block
                    .last_nack_at
                    .map(|t| now.saturating_duration_since(t) >= Duration::from_millis(12))
                    .unwrap_or(true);

                if ready_by_reorder && retry_ok && block.nack_count < 4 {
                    let missing = (!block.received_mask) & block.expected_mask();
                    if missing != 0 {
                        block.last_nack_at = Some(now);
                        block.nack_count += 1;
                        self.nack_sent_count += 1;
                        nacks.push(VideoNackMsg {
                            frame_id: fid,
                            block_id: bid,
                            missing_bitmap: missing,
                            pli_requested: false,
                        });
                    }
                }
            }
        }

        if !expired_frames.is_empty() {
            let mut lost = 0u64;
            for fid in expired_frames {
                if let Some(f) = self.frames.remove(&fid) {
                    let present: usize = f
                        .blocks
                        .values()
                        .map(|b| (b.received_mask & b.expected_mask()).count_ones() as usize)
                        .sum();
                    lost += (f.frag_total as usize).saturating_sub(present) as u64;
                }
            }
            self.total_lost_frags += lost;
            let pli_ok = self
                .last_pli_at
                .map(|t| now.saturating_duration_since(t) >= Duration::from_millis(250))
                .unwrap_or(true);
            if enable_nack && pli_ok {
                self.last_pli_at = Some(now);
                nacks.push(VideoNackMsg {
                    frame_id: highest_frame_id,
                    block_id: 0,
                    missing_bitmap: 0,
                    pli_requested: true,
                });
            }
        }
        nacks
    }

    pub fn loss_ppm(&self) -> u32 {
        if self.total_expected_frags == 0 {
            0
        } else {
            ((self.total_lost_frags * 1_000_000) / self.total_expected_frags).min(1_000_000) as u32
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fec_4k_multi_block_recovers_losses_across_blocks_including_short_tail() {
        // 190 KiB frame -> >160 fragments -> 6 FEC blocks (k=32 for first 5, k<=32 for tail)
        let frame_data: Vec<u8> = (0..195_000).map(|i| ((i * 31 + 7) & 0xFF) as u8).collect();
        let now = Instant::now();
        let mut tx = VideoTxFec::new(15); // ~15% parity => m=5 per 32-frag block
        let mut rx = VideoRxAssembler::new();

        let (fid, packets) = tx.packetize_frame(1, true, 123_456, &frame_data, now);
        let slice_count = packets.iter().filter(|(c, _)| *c == ChannelType::VideoSlice).count();
        assert!(slice_count > 150, "expected >150 frags for 4K frame, got {slice_count}");

        // Drop up to 3 fragments per full 32-frag block (m=5) and 1 fragment in the short tail block (m=1)
        let mut dropped = 0usize;
        let mut assembled = None;
        for (ch, payload) in packets {
            match ch {
                ChannelType::VideoSlice => {
                    let (hdr, data) = VideoSliceHeader::decode(&payload).unwrap();
                    let drop_this = if hdr.block_k == 32 {
                        hdr.frag_in_block == 0 || hdr.frag_in_block == 11 || hdr.frag_in_block == 31
                    } else {
                        hdr.frag_idx + 1 == hdr.frag_total
                    };
                    if drop_this {
                        dropped += 1;
                        continue;
                    }
                    if let Some(f) = rx.on_slice(hdr, data, now) {
                        assembled = Some(f);
                    }
                }
                ChannelType::VideoFecParity => {
                    let (hdr, pdata) = VideoFecParityHeader::decode(&payload).unwrap();
                    if let Some(f) = rx.on_fec_parity(hdr, pdata, now) {
                        assembled = Some(f);
                    }
                }
                _ => {}
            }
        }

        assert!(dropped > 10);
        let out = assembled.expect("FEC must recover all dropped slices across all blocks");
        assert_eq!(out.frame_id, fid);
        assert_eq!(out.data, frame_data);
        assert!(rx.fec_recovered_count as usize >= dropped);
    }

    #[test]
    fn fec_xor_fast_path_m1() {
        let now = Instant::now();
        // 5000 bytes -> 5 slices -> 1 block (k=5), 15% => m=1 (XOR fast path)
        let frame_data: Vec<u8> = (0..5000).map(|i| (i % 199) as u8).collect();
        let mut tx = VideoTxFec::new(15);
        let mut rx = VideoRxAssembler::new();

        let (_fid, packets) = tx.packetize_frame(2, false, 999, &frame_data, now);
        let mut assembled = None;
        for (ch, payload) in packets {
            match ch {
                ChannelType::VideoSlice => {
                    let (hdr, data) = VideoSliceHeader::decode(&payload).unwrap();
                    // Drop the last slice (tail fragment of different length)
                    if hdr.frag_idx + 1 == hdr.frag_total {
                        continue;
                    }
                    assembled = rx.on_slice(hdr, data, now);
                }
                ChannelType::VideoFecParity => {
                    let (hdr, pdata) = VideoFecParityHeader::decode(&payload).unwrap();
                    assembled = rx.on_fec_parity(hdr, pdata, now);
                }
                _ => {}
            }
        }
        assert_eq!(assembled.unwrap().data, frame_data);
    }

    #[test]
    fn nack_retransmission_recovers_when_fec_disabled() {
        let now = Instant::now();
        let frame_data: Vec<u8> = (0..10_000).map(|i| (i % 251) as u8).collect();
        let mut tx = VideoTxFec::new(0); // FEC off
        let mut rx = VideoRxAssembler::new();

        let (_fid, packets) = tx.packetize_frame(1, true, 500, &frame_data, now);
        for (ch, payload) in packets {
            if ch == ChannelType::VideoSlice {
                let (hdr, data) = VideoSliceHeader::decode(&payload).unwrap();
                if hdr.frag_idx == 2 || hdr.frag_idx == 5 {
                    continue;
                }
                assert!(rx.on_slice(hdr, data, now).is_none());
            }
        }

        let nacks = rx.poll_nacks(true, now + Duration::from_millis(5));
        assert_eq!(nacks.len(), 1);
        let (retx, pli) = tx.handle_nack(nacks[0], now + Duration::from_millis(6));
        assert!(!pli);
        assert_eq!(retx.len(), 2);

        let mut assembled = None;
        for payload in retx {
            let (hdr, data) = VideoSliceHeader::decode(&payload).unwrap();
            assembled = rx.on_slice(hdr, data, now + Duration::from_millis(8));
        }
        assert_eq!(assembled.unwrap().data, frame_data);
    }
}
