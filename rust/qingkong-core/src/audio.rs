use std::collections::{BTreeMap, VecDeque};
use std::ffi::c_void;
use std::os::raw::{c_float, c_int, c_uchar};

use crate::protocol::AudioWirePacket;

pub const OPUS_SAMPLE_RATE: i32 = 48_000;
pub const OPUS_CHANNELS: usize = 2;
pub const OPUS_FRAME_SAMPLES: usize = 960; // 20 ms @ 48 kHz
pub const OPUS_APPLICATION_AUDIO: c_int = 2049;

extern "C" {
    fn qk_shim_opus_enc_create(
        fs: i32,
        channels: c_int,
        application: c_int,
        err: *mut c_int,
    ) -> *mut c_void;
    fn qk_shim_opus_enc_set_bitrate(st: *mut c_void, bitrate: i32) -> c_int;
    fn qk_shim_opus_enc_set_inband_fec(st: *mut c_void, enabled: i32) -> c_int;
    fn qk_shim_opus_enc_set_dtx(st: *mut c_void, enabled: i32) -> c_int;
    fn qk_shim_opus_enc_set_packet_loss_perc(st: *mut c_void, perc: i32) -> c_int;
    fn qk_shim_opus_enc_set_complexity(st: *mut c_void, complexity: i32) -> c_int;
    fn qk_shim_opus_enc_encode_float(
        st: *mut c_void,
        pcm: *const c_float,
        frame_size: c_int,
        data: *mut c_uchar,
        max_data_bytes: i32,
    ) -> c_int;
    fn qk_shim_opus_enc_destroy(st: *mut c_void);

    fn qk_shim_opus_dec_create(fs: i32, channels: c_int, err: *mut c_int) -> *mut c_void;
    fn qk_shim_opus_dec_decode_float(
        st: *mut c_void,
        data: *const c_uchar,
        len: i32,
        pcm: *mut c_float,
        frame_size: c_int,
        decode_fec: c_int,
    ) -> c_int;
    fn qk_shim_opus_dec_destroy(st: *mut c_void);
}

pub struct OpusEncoder48k {
    ptr: *mut c_void,
}

unsafe impl Send for OpusEncoder48k {}

impl OpusEncoder48k {
    pub fn new() -> Result<Self, i32> {
        let mut err: c_int = 0;
        let ptr = unsafe {
            qk_shim_opus_enc_create(
                OPUS_SAMPLE_RATE,
                OPUS_CHANNELS as c_int,
                OPUS_APPLICATION_AUDIO,
                &mut err,
            )
        };
        if ptr.is_null() || err != 0 {
            return Err(err);
        }
        unsafe {
            qk_shim_opus_enc_set_bitrate(ptr, 128_000);
            qk_shim_opus_enc_set_inband_fec(ptr, 1);
            qk_shim_opus_enc_set_dtx(ptr, 1);
            qk_shim_opus_enc_set_packet_loss_perc(ptr, 10);
            qk_shim_opus_enc_set_complexity(ptr, 5);
        }
        Ok(Self { ptr })
    }

    pub fn encode_frame(&mut self, pcm_960_stereo: &[f32]) -> Result<Vec<u8>, i32> {
        if pcm_960_stereo.len() < OPUS_FRAME_SAMPLES * OPUS_CHANNELS {
            return Err(-1);
        }
        let mut out = vec![0u8; 1024];
        let n = unsafe {
            qk_shim_opus_enc_encode_float(
                self.ptr,
                pcm_960_stereo.as_ptr(),
                OPUS_FRAME_SAMPLES as c_int,
                out.as_mut_ptr(),
                out.len() as i32,
            )
        };
        if n < 0 {
            return Err(n);
        }
        out.truncate(n as usize);
        Ok(out)
    }
}

impl Drop for OpusEncoder48k {
    fn drop(&mut self) {
        if !self.ptr.is_null() {
            unsafe { qk_shim_opus_enc_destroy(self.ptr) };
            self.ptr = std::ptr::null_mut();
        }
    }
}

pub struct OpusDecoder48k {
    ptr: *mut c_void,
}

unsafe impl Send for OpusDecoder48k {}

impl OpusDecoder48k {
    pub fn new() -> Result<Self, i32> {
        let mut err: c_int = 0;
        let ptr = unsafe { qk_shim_opus_dec_create(OPUS_SAMPLE_RATE, OPUS_CHANNELS as c_int, &mut err) };
        if ptr.is_null() || err != 0 {
            return Err(err);
        }
        Ok(Self { ptr })
    }

    pub fn decode_frame(&mut self, packet: Option<&[u8]>, decode_fec: bool) -> Result<Vec<f32>, i32> {
        let mut pcm = vec![0.0f32; OPUS_FRAME_SAMPLES * OPUS_CHANNELS];
        let (ptr, len) = match packet {
            Some(p) => (p.as_ptr(), p.len() as i32),
            None => (std::ptr::null(), 0),
        };
        let n = unsafe {
            qk_shim_opus_dec_decode_float(
                self.ptr,
                ptr,
                len,
                pcm.as_mut_ptr(),
                OPUS_FRAME_SAMPLES as c_int,
                if decode_fec { 1 } else { 0 },
            )
        };
        if n < 0 {
            return Err(n);
        }
        pcm.truncate((n as usize) * OPUS_CHANNELS);
        Ok(pcm)
    }
}

impl Drop for OpusDecoder48k {
    fn drop(&mut self) {
        if !self.ptr.is_null() {
            unsafe { qk_shim_opus_dec_destroy(self.ptr) };
            self.ptr = std::ptr::null_mut();
        }
    }
}

/// Sender-side arbitrary-frame residual FIFO + Opus 48kHz encoder.
pub struct AudioSenderPipeline {
    encoder: OpusEncoder48k,
    fifo: VecDeque<f32>,
    next_seq: u32,
    head_pts_us: Option<u64>,
}

impl AudioSenderPipeline {
    pub fn new() -> Result<Self, i32> {
        Ok(Self {
            encoder: OpusEncoder48k::new()?,
            fifo: VecDeque::with_capacity(OPUS_FRAME_SAMPLES * OPUS_CHANNELS * 4),
            next_seq: 1,
            head_pts_us: None,
        })
    }

    pub fn push_pcm(&mut self, pts_us: u64, interleaved_pcm: &[f32], frames: usize) -> Vec<AudioWirePacket> {
        let needed = frames * OPUS_CHANNELS;
        if interleaved_pcm.len() < needed || frames == 0 {
            return Vec::new();
        }
        if self.head_pts_us.is_none() {
            self.head_pts_us = Some(pts_us);
        }
        self.fifo.extend(&interleaved_pcm[..needed]);

        let chunk_samples = OPUS_FRAME_SAMPLES * OPUS_CHANNELS;
        let mut out = Vec::new();
        let mut chunk_buf = [0.0f32; OPUS_FRAME_SAMPLES * OPUS_CHANNELS];

        while self.fifo.len() >= chunk_samples {
            for s in chunk_buf.iter_mut() {
                *s = self.fifo.pop_front().unwrap_or(0.0);
            }
            let chunk_pts = self.head_pts_us.unwrap_or(pts_us);
            self.head_pts_us = Some(chunk_pts.saturating_add(20_000)); // +20ms

            let peak = chunk_buf
                .iter()
                .fold(0.0f32, |acc, &x| acc.max(x.abs()));
            if let Ok(encoded) = self.encoder.encode_frame(&chunk_buf) {
                let dtx_silence = peak < 1e-5 || encoded.len() <= 2;
                let seq = self.next_seq;
                self.next_seq = self.next_seq.wrapping_add(1).max(1);
                out.push(AudioWirePacket {
                    seq,
                    pts_us: chunk_pts,
                    dtx_silence,
                    opus_payload: encoded,
                });
            }
        }
        out
    }

    pub fn buffered_frames(&self) -> usize {
        self.fifo.len() / OPUS_CHANNELS
    }
}

/// 4-tap Catmull-Rom cubic interpolation ASRC with PI buffer-level controller (`±5000 PPM`).
pub struct PiAsrc {
    enable_asrc: bool,
    target_frames: f64,
    buf: VecDeque<[f32; 2]>,
    history: [[f32; 2]; 4], // [s(-1), s(0), s(1), s(2)]
    history_filled: usize,
    phase: f64,
    integral: f64,
    current_ppm: f64,
}

impl PiAsrc {
    pub fn new(target_jitter_ms: u32, enable_asrc: bool) -> Self {
        let ms = if target_jitter_ms == 0 { 15 } else { target_jitter_ms.clamp(5, 120) };
        let target_frames = (ms as f64) * 48.0; // 48 frames per ms @ 48 kHz
        Self {
            enable_asrc,
            target_frames,
            buf: VecDeque::with_capacity((target_frames as usize) * 4),
            history: [[0.0; 2]; 4],
            history_filled: 0,
            phase: 0.0,
            integral: 0.0,
            current_ppm: 0.0,
        }
    }

    pub fn push_interleaved(&mut self, pcm: &[f32]) {
        for pair in pcm.chunks_exact(2) {
            self.buf.push_back([pair[0], pair[1]]);
        }
        // Prevent unbounded latency buildup if bursts arrive
        let max_cap = (self.target_frames as usize * 6).max(960 * 6);
        while self.buf.len() > max_cap {
            self.buf.pop_front();
        }
    }

    pub fn buffered_frames(&self) -> usize {
        self.buf.len()
    }

    pub fn ppm(&self) -> i32 {
        self.current_ppm.round() as i32
    }

    /// Update PI controller and resample `out_frames` stereo frames.
    pub fn pull_frames(&mut self, out_frames: usize) -> Vec<f32> {
        let mut out = Vec::with_capacity(out_frames * OPUS_CHANNELS);

        // Prime 4-tap window if not yet filled
        while self.history_filled < 4 {
            if let Some(s) = self.buf.pop_front() {
                self.history[self.history_filled] = s;
                self.history_filled += 1;
            } else {
                break;
            }
        }
        if self.history_filled < 4 || self.buf.len() < out_frames / 2 {
            // Not enough data yet; return silence without distorting PI integral
            out.resize(out_frames * OPUS_CHANNELS, 0.0);
            return out;
        }

        let ratio = if self.enable_asrc {
            1.0 + self.current_ppm * 1e-6
        } else {
            self.current_ppm = 0.0;
            1.0
        };

        for _ in 0..out_frames {
            while self.phase >= 1.0 {
                if let Some(next_s) = self.buf.pop_front() {
                    self.history[0] = self.history[1];
                    self.history[1] = self.history[2];
                    self.history[2] = self.history[3];
                    self.history[3] = next_s;
                    self.phase -= 1.0;
                } else {
                    break;
                }
            }
            let t = self.phase.clamp(0.0, 1.0) as f32;
            let l = catmull_rom(self.history[0][0], self.history[1][0], self.history[2][0], self.history[3][0], t);
            let r = catmull_rom(self.history[0][1], self.history[1][1], self.history[2][1], self.history[3][1], t);
            out.push(l);
            out.push(r);
            self.phase += ratio;
        }

        if self.enable_asrc {
            let dt = (out_frames as f64) / (OPUS_SAMPLE_RATE as f64);
            let err = (self.buf.len() as f64) - self.target_frames;
            let kp = 4.0;
            let ki = 1.2;
            let next_integral = (self.integral + err * dt).clamp(-5000.0, 5000.0);
            let raw_ppm = kp * err + ki * next_integral;
            if raw_ppm.abs() < 5000.0 || (err * self.integral) < 0.0 {
                self.integral = next_integral;
            }
            self.current_ppm = (kp * err + ki * self.integral).clamp(-5000.0, 5000.0);
        }
        out
    }
}

#[inline]
fn catmull_rom(y0: f32, y1: f32, y2: f32, y3: f32, t: f32) -> f32 {
    let t2 = t * t;
    let t3 = t2 * t;
    0.5 * ((2.0 * y1)
        + (-y0 + y2) * t
        + (2.0 * y0 - 5.0 * y1 + 4.0 * y2 - y3) * t2
        + (-y0 + 3.0 * y1 - 3.0 * y2 + y3) * t3)
}

/// Receiver-side Jitter Buffer + Opus 48kHz decoder (with FEC/PLC) + PI-ASRC.
pub struct AudioReceiverPipeline {
    decoder: OpusDecoder48k,
    jitter_queue: BTreeMap<u32, AudioWirePacket>,
    next_decode_seq: Option<u32>,
    target_jitter_frames: usize,
    primed: bool,
    asrc: PiAsrc,
    last_pts_us: u64,
}

impl AudioReceiverPipeline {
    pub fn new(target_jitter_ms: u32, enable_asrc: bool) -> Result<Self, i32> {
        let ms = if target_jitter_ms == 0 { 15 } else { target_jitter_ms.clamp(5, 120) };
        Ok(Self {
            decoder: OpusDecoder48k::new()?,
            jitter_queue: BTreeMap::new(),
            next_decode_seq: None,
            target_jitter_frames: (ms as usize) * 48,
            primed: false,
            asrc: PiAsrc::new(ms, enable_asrc),
            last_pts_us: 0,
        })
    }

    /// Push an incoming decoded wire packet into the jitter buffer and emit resampled audio frames if ready.
    pub fn push_packet(&mut self, pkt: AudioWirePacket) -> Vec<(u64, Vec<f32>)> {
        let seq = pkt.seq;
        if let Some(next_s) = self.next_decode_seq {
            if seq < next_s && next_s.wrapping_sub(seq) < 10_000 {
                return Vec::new(); // stale
            }
        }
        self.jitter_queue.entry(seq).or_insert(pkt);
        self.drain_ready()
    }

    /// Decode queued packets up to playout and return `(pts_us, interleaved_pcm)` frames.
    pub fn drain_ready(&mut self) -> Vec<(u64, Vec<f32>)> {
        if !self.primed {
            let queued_frames = self.jitter_queue.len() * OPUS_FRAME_SAMPLES;
            if queued_frames < self.target_jitter_frames {
                return Vec::new();
            }
            self.primed = true;
            self.next_decode_seq = self.jitter_queue.keys().next().copied();
        }

        let mut out = Vec::new();
        while let Some(seq) = self.next_decode_seq {
            if let Some(pkt) = self.jitter_queue.remove(&seq) {
                self.last_pts_us = pkt.pts_us;
                self.next_decode_seq = Some(seq.wrapping_add(1).max(1));
                let pcm = if pkt.dtx_silence && pkt.opus_payload.len() <= 2 {
                    vec![0.0f32; OPUS_FRAME_SAMPLES * OPUS_CHANNELS]
                } else {
                    self.decoder
                        .decode_frame(Some(&pkt.opus_payload), false)
                        .unwrap_or_else(|_| vec![0.0f32; OPUS_FRAME_SAMPLES * OPUS_CHANNELS])
                };
                self.asrc.push_interleaved(&pcm);
            } else if self.jitter_queue.len() >= 2 {
                // Missing `seq`, try Inband FEC from `seq + 1` if available, else PLC
                let next_seq = seq.wrapping_add(1).max(1);
                let pcm = if let Some(next_pkt) = self.jitter_queue.get(&next_seq) {
                    self.decoder
                        .decode_frame(Some(&next_pkt.opus_payload), true)
                        .unwrap_or_else(|_| vec![0.0f32; OPUS_FRAME_SAMPLES * OPUS_CHANNELS])
                } else {
                    self.decoder
                        .decode_frame(None, false)
                        .unwrap_or_else(|_| vec![0.0f32; OPUS_FRAME_SAMPLES * OPUS_CHANNELS])
                };
                self.last_pts_us = self.last_pts_us.saturating_add(20_000);
                self.next_decode_seq = Some(next_seq);
                self.asrc.push_interleaved(&pcm);
            } else {
                break;
            }

            if self.asrc.buffered_frames() >= self.target_jitter_frames + OPUS_FRAME_SAMPLES {
                let resampled = self.asrc.pull_frames(OPUS_FRAME_SAMPLES);
                out.push((self.last_pts_us, resampled));
            }
        }
        out
    }

    pub fn asrc_ppm(&self) -> i32 {
        self.asrc.ppm()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::f32::consts::PI;

    #[test]
    fn opus_48k_arbitrary_frame_fifo_and_roundtrip() {
        let mut tx = AudioSenderPipeline::new().unwrap();
        let mut dec = OpusDecoder48k::new().unwrap();

        // Generate 3000 frames (62.5 ms) of 440 Hz stereo sine wave, feed in odd chunks: 128, 333, 512, 1027, 1000
        let total_frames = 3000usize;
        let mut all_pcm = Vec::with_capacity(total_frames * 2);
        for i in 0..total_frames {
            let v = 0.5 * (2.0 * PI * 440.0 * (i as f32) / 48_000.0).sin();
            all_pcm.push(v);
            all_pcm.push(v);
        }

        let chunks = [128usize, 333, 512, 1027, 1000];
        let mut offset = 0usize;
        let mut packets = Vec::new();
        for &c in &chunks {
            let pts = (offset as u64 * 1_000_000) / 48_000;
            let pkts = tx.push_pcm(pts, &all_pcm[offset * 2..(offset + c) * 2], c);
            packets.extend(pkts);
            offset += c;
        }

        // 3000 / 960 = 3 packets (2880 frames), residual = 120 frames
        assert_eq!(packets.len(), 3);
        assert_eq!(tx.buffered_frames(), 120);

        let mut decoded_energy = 0.0f64;
        for pkt in &packets {
            let pcm = dec.decode_frame(Some(&pkt.opus_payload), false).unwrap();
            assert_eq!(pcm.len(), OPUS_FRAME_SAMPLES * OPUS_CHANNELS);
            decoded_energy += pcm.iter().map(|&x| (x as f64) * (x as f64)).sum::<f64>();
        }
        assert!(decoded_energy > 100.0, "decoded sine energy too low: {decoded_energy}");
    }

    #[test]
    fn pi_asrc_converges_under_300_ppm_clock_drift() {
        // Test +300 PPM drift (sender produces 960.288 frames per 20ms receiver interval)
        let mut asrc = PiAsrc::new(20, true);
        let mut frac_acc = 0.0f64;
        let mut phase = 0usize;

        // Pre-fill near target (20ms = 960 frames)
        let mut blk = vec![0.0f32; 960 * 2];
        for i in 0..960 {
            let s = (2.0 * PI * 440.0 * (phase as f32) / 48_000.0).sin();
            blk[i * 2] = s;
            blk[i * 2 + 1] = s;
            phase += 1;
        }
        asrc.push_interleaved(&blk);

        for _step in 0..400 {
            // Sender produces 960 * 1.0003 frames per tick
            frac_acc += 960.0 * 0.0003;
            let extra = frac_acc.floor() as usize;
            frac_acc -= extra as f64;
            let push_n = 960 + extra;
            let mut blk = vec![0.0f32; push_n * 2];
            for i in 0..push_n {
                let s = (2.0 * PI * 440.0 * (phase as f32) / 48_000.0).sin();
                blk[i * 2] = s;
                blk[i * 2 + 1] = s;
                phase += 1;
            }
            asrc.push_interleaved(&blk);
            let pulled = asrc.pull_frames(960);
            assert_eq!(pulled.len(), 960 * 2);
        }

        let ppm = asrc.ppm();
        // Expect PI controller to converge near +300 PPM and keep buffer bounded near 960 frames
        assert!(ppm > 150 && ppm < 500, "unexpected ASRC ppm: {ppm}");
        assert!(
            (asrc.buffered_frames() as isize - 960).abs() < 120,
            "buffer drifted out of control: {}",
            asrc.buffered_frames()
        );
    }
}
