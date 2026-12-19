use std::ffi::{c_void, CStr};
use std::os::raw::c_char;
use std::path::PathBuf;
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

use qingkong_core::ffi::{
    qk_client_connect, qk_engine_create, qk_engine_destroy, qk_get_identity_fingerprint,
    qk_get_stats, qk_host_start, qk_host_stop, qk_send_audio_pcm, qk_send_packet,
    qk_send_video, qk_session_close, QkEngine,
};
use qingkong_core::transport::{QkCallbacks, QkConfig, QkEventType, QkRole, QkStats};

#[derive(Default)]
struct SinkData {
    events: Vec<(u32, i32, String, u64)>,
    videos: Vec<(u32, u8, bool, u64, Vec<u8>)>,
    audios: Vec<(u32, bool, u64, usize, f32)>,
    controls: Vec<(u32, u8, Vec<u8>)>,
    reentrant_engine: Option<usize>,
}

struct TestSink {
    data: Mutex<SinkData>,
    cv: Condvar,
}

impl TestSink {
    fn new() -> Arc<Self> {
        Arc::new(Self {
            data: Mutex::new(SinkData::default()),
            cv: Condvar::new(),
        })
    }

    fn wait_until<F: FnMut(&SinkData) -> bool>(&self, timeout: Duration, mut pred: F) {
        let mut g = self.data.lock().unwrap();
        let deadline = Instant::now() + timeout;
        while !pred(&g) {
            let rem = deadline.saturating_duration_since(Instant::now());
            assert!(!rem.is_zero(), "timed out waiting for callback condition");
            let (next, _) = self.cv.wait_timeout(g, rem).unwrap();
            g = next;
        }
    }
}

extern "C" fn on_event(
    ctx: *mut c_void,
    session_id: u32,
    event: i32,
    detail_utf8: *const c_char,
    value: u64,
) {
    let sink = unsafe { &*(ctx as *const TestSink) };
    let detail = if detail_utf8.is_null() {
        String::new()
    } else {
        unsafe { CStr::from_ptr(detail_utf8) }.to_string_lossy().to_string()
    };
    sink.data
        .lock()
        .unwrap()
        .events
        .push((session_id, event, detail, value));
    sink.cv.notify_all();
}

extern "C" fn on_video(
    ctx: *mut c_void,
    session_id: u32,
    codec: u8,
    is_key: bool,
    pts_us: u64,
    data: *const u8,
    len: usize,
) {
    let sink = unsafe { &*(ctx as *const TestSink) };
    let bytes = if data.is_null() || len == 0 {
        Vec::new()
    } else {
        unsafe { std::slice::from_raw_parts(data, len) }.to_vec()
    };
    sink.data
        .lock()
        .unwrap()
        .videos
        .push((session_id, codec, is_key, pts_us, bytes));
    sink.cv.notify_all();
}

extern "C" fn on_audio(
    ctx: *mut c_void,
    session_id: u32,
    is_uplink_mic: bool,
    pts_us: u64,
    interleaved_pcm: *const f32,
    frames: usize,
) {
    let sink = unsafe { &*(ctx as *const TestSink) };
    let energy = if interleaved_pcm.is_null() || frames == 0 {
        0.0
    } else {
        let s = unsafe { std::slice::from_raw_parts(interleaved_pcm, frames * 2) };
        s.iter().map(|v| v * v).sum()
    };
    sink.data
        .lock()
        .unwrap()
        .audios
        .push((session_id, is_uplink_mic, pts_us, frames, energy));
    sink.cv.notify_all();
}

extern "C" fn on_control(
    ctx: *mut c_void,
    session_id: u32,
    channel_type: u8,
    data: *const u8,
    len: usize,
) {
    let sink = unsafe { &*(ctx as *const TestSink) };
    let bytes = if data.is_null() || len == 0 {
        Vec::new()
    } else {
        unsafe { std::slice::from_raw_parts(data, len) }.to_vec()
    };

    let eng_ptr = sink.data.lock().unwrap().reentrant_engine;
    if let Some(ptr) = eng_ptr {
        if bytes == b"PING_REENTRANT" {
            let engine = ptr as *mut QkEngine;
            let reply = b"PONG_REENTRANT";
            unsafe {
                qk_send_packet(engine, session_id, 0x40, reply.as_ptr(), reply.len());
            }
        } else if bytes == b"CLOSE_REENTRANT" {
            let engine = ptr as *mut QkEngine;
            unsafe {
                qk_session_close(engine, session_id);
            }
        }
    }

    sink.data
        .lock()
        .unwrap()
        .controls
        .push((session_id, channel_type, bytes));
    sink.cv.notify_all();
}

fn make_callbacks(sink: &Arc<TestSink>) -> QkCallbacks {
    QkCallbacks {
        ctx: Arc::as_ptr(sink) as *mut c_void,
        on_event: Some(on_event),
        on_video: Some(on_video),
        on_audio: Some(on_audio),
        on_control: Some(on_control),
    }
}

fn temp_dir(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!(
        "qk_test_{name}_{}_{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

#[test]
fn ffi_udp_loopback_video_audio_reliable_and_reentrant_callbacks() {
    let host_dir = temp_dir("host_loop");
    let client_dir = temp_dir("cli_loop");
    let host_dir_c = std::ffi::CString::new(host_dir.to_str().unwrap()).unwrap();
    let client_dir_c = std::ffi::CString::new(client_dir.to_str().unwrap()).unwrap();

    let host_sink = TestSink::new();
    let client_sink = TestSink::new();

    let cfg = QkConfig {
        udp_port: 0,
        fec_parity_pct: 15,
        enable_nack: true,
        enable_asrc: true,
        target_audio_jitter_ms: 15,
    };

    unsafe {
        let host = qk_engine_create(
            QkRole::Host as i32,
            host_dir_c.as_ptr(),
            &cfg,
            make_callbacks(&host_sink),
        );
        let client = qk_engine_create(
            QkRole::Client as i32,
            client_dir_c.as_ptr(),
            &cfg,
            make_callbacks(&client_sink),
        );
        assert!(!host.is_null());
        assert!(!client.is_null());

        client_sink.data.lock().unwrap().reentrant_engine = Some(client as usize);

        let mut host_fp = [0 as c_char; 128];
        assert_eq!(qk_get_identity_fingerprint(host, host_fp.as_mut_ptr(), host_fp.len()), 0);
        let host_fp_str = CStr::from_ptr(host_fp.as_ptr()).to_str().unwrap().to_string();
        assert_eq!(host_fp_str.len(), 64);

        let bind_ip = std::ffi::CString::new("127.0.0.1").unwrap();
        let secret = std::ffi::CString::new("1234567890abcdefghij").unwrap();
        let mut port: u16 = 0;
        assert_eq!(
            qk_host_start(host, bind_ip.as_ptr(), secret.as_ptr(), false, &mut port),
            0
        );
        assert!(port > 0);

        let mut client_sid: u32 = 0;
        let rc = qk_client_connect(
            client,
            bind_ip.as_ptr(),
            port,
            secret.as_ptr(),
            host_fp.as_ptr(),
            &mut client_sid,
        );
        assert_eq!(rc, 0);
        assert!(client_sid > 0);

        host_sink.wait_until(Duration::from_secs(2), |d| {
            d.events.iter().any(|e| e.1 == QkEventType::Connected as i32)
        });
        let host_sid = host_sink
            .data
            .lock()
            .unwrap()
            .events
            .iter()
            .find(|e| e.1 == QkEventType::Connected as i32)
            .unwrap()
            .0;

        // 1. Send large 220 KB 4K keyframe Host -> Client
        let video_payload: Vec<u8> = (0..220_000).map(|i| ((i * 13 + 5) & 0xFF) as u8).collect();
        assert_eq!(
            qk_send_video(
                host,
                host_sid,
                1,
                true,
                777_000,
                video_payload.as_ptr(),
                video_payload.len(),
            ),
            0
        );
        client_sink.wait_until(Duration::from_secs(3), |d| !d.videos.is_empty());
        {
            let d = client_sink.data.lock().unwrap();
            assert_eq!(d.videos[0].1, 1);
            assert!(d.videos[0].2);
            assert_eq!(d.videos[0].3, 777_000);
            assert_eq!(d.videos[0].4, video_payload);
        }

        // 2. Send 32 KiB FileTransfer + ControlJson + Re-entrant Ping
        let file_chunk: Vec<u8> = (0..32_768).map(|i| (i % 251) as u8).collect();
        assert_eq!(
            qk_send_packet(host, host_sid, 0x60, file_chunk.as_ptr(), file_chunk.len()),
            0
        );
        let ping = b"PING_REENTRANT";
        assert_eq!(qk_send_packet(host, host_sid, 0x40, ping.as_ptr(), ping.len()), 0);

        client_sink.wait_until(Duration::from_secs(3), |d| {
            d.controls.iter().any(|c| c.1 == 0x40 && c.2 == ping)
                && d.controls.iter().any(|c| c.1 == 0x60 && c.2 == file_chunk)
        });
        host_sink.wait_until(Duration::from_secs(2), |d| {
            d.controls.iter().any(|c| c.1 == 0x40 && c.2 == b"PONG_REENTRANT")
        });

        // 3. Send 48kHz stereo PCM audio in irregular frame sizes Host -> Client
        let mut pcm = vec![0.0f32; 5000 * 2];
        for i in 0..5000 {
            let v = 0.4 * (2.0 * std::f32::consts::PI * 440.0 * (i as f32) / 48_000.0).sin();
            pcm[i * 2] = v;
            pcm[i * 2 + 1] = v;
        }
        let mut off = 0usize;
        for chunk_frames in [300usize, 700, 1000, 1500, 1500] {
            assert_eq!(
                qk_send_audio_pcm(
                    host,
                    host_sid,
                    false,
                    (off as u64 * 1_000_000) / 48_000,
                    pcm[off * 2..].as_ptr(),
                    chunk_frames,
                ),
                0
            );
            off += chunk_frames;
        }
        client_sink.wait_until(Duration::from_secs(2), |d| !d.audios.is_empty());
        {
            let d = client_sink.data.lock().unwrap();
            assert!(!d.audios[0].1);
            assert_eq!(d.audios[0].3, 960);
            assert!(d.audios[0].4 > 10.0);
        }

        // 4. Stats check
        let mut stats = QkStats::default();
        assert_eq!(qk_get_stats(client, client_sid, &mut stats), 0);
        assert!(stats.rx_bytes > 200_000);
        assert!(stats.tx_bytes > 0);

        // 5. Re-entrant close from inside callback
        let close_cmd = b"CLOSE_REENTRANT";
        assert_eq!(
            qk_send_packet(host, host_sid, 0x40, close_cmd.as_ptr(), close_cmd.len()),
            0
        );
        client_sink.wait_until(Duration::from_secs(2), |d| {
            d.events.iter().any(|e| e.1 == QkEventType::Disconnected as i32)
        });

        qk_host_stop(host);
        qk_engine_destroy(client);
        qk_engine_destroy(host);
    }

    let _ = std::fs::remove_dir_all(&host_dir);
    let _ = std::fs::remove_dir_all(&client_dir);
}

#[test]
fn pairing_security_rejects_bad_secret_and_mitm_fingerprint_and_supports_tofu() {
    let host_dir = temp_dir("host_sec");
    let cli_dir = temp_dir("cli_sec");
    let host_dir_c = std::ffi::CString::new(host_dir.to_str().unwrap()).unwrap();
    let cli_dir_c = std::ffi::CString::new(cli_dir.to_str().unwrap()).unwrap();

    let host_sink = TestSink::new();
    let cli_sink = TestSink::new();
    let cfg = QkConfig::default();

    unsafe {
        let host = qk_engine_create(
            QkRole::Host as i32,
            host_dir_c.as_ptr(),
            &cfg,
            make_callbacks(&host_sink),
        );
        let client = qk_engine_create(
            QkRole::Client as i32,
            cli_dir_c.as_ptr(),
            &cfg,
            make_callbacks(&cli_sink),
        );

        let bind_ip = std::ffi::CString::new("127.0.0.1").unwrap();
        let good_secret = std::ffi::CString::new("correct-secret-20byt").unwrap();
        let bad_secret = std::ffi::CString::new("wrong-secret-20bytes").unwrap();
        let empty_secret = std::ffi::CString::new("").unwrap();
        let wrong_fp = std::ffi::CString::new("0".repeat(64)).unwrap();

        let mut port: u16 = 0;
        assert_eq!(
            qk_host_start(host, bind_ip.as_ptr(), good_secret.as_ptr(), false, &mut port),
            0
        );

        let mut sid: u32 = 0;
        assert!(qk_client_connect(
            client,
            bind_ip.as_ptr(),
            port,
            empty_secret.as_ptr(),
            std::ptr::null(),
            &mut sid
        ) < 0);

        assert!(qk_client_connect(
            client,
            bind_ip.as_ptr(),
            port,
            bad_secret.as_ptr(),
            std::ptr::null(),
            &mut sid
        ) < 0);

        assert!(qk_client_connect(
            client,
            bind_ip.as_ptr(),
            port,
            good_secret.as_ptr(),
            wrong_fp.as_ptr(),
            &mut sid
        ) < 0);

        qk_host_stop(host);

        assert_eq!(
            qk_host_start(host, bind_ip.as_ptr(), good_secret.as_ptr(), true, &mut port),
            0
        );
        assert_eq!(
            qk_client_connect(
                client,
                bind_ip.as_ptr(),
                port,
                empty_secret.as_ptr(),
                std::ptr::null(),
                &mut sid
            ),
            0
        );
        assert!(sid > 0);
        assert!(cli_sink
            .data
            .lock()
            .unwrap()
            .events
            .iter()
            .any(|e| e.1 == QkEventType::PeerVerifyTofu as i32));

        qk_session_close(client, sid);
        qk_host_stop(host);
        qk_engine_destroy(client);

        let rogue_dir = temp_dir("rogue_cli");
        let rogue_dir_c = std::ffi::CString::new(rogue_dir.to_str().unwrap()).unwrap();
        let rogue_sink = TestSink::new();
        let rogue = qk_engine_create(
            QkRole::Client as i32,
            rogue_dir_c.as_ptr(),
            &cfg,
            make_callbacks(&rogue_sink),
        );
        assert_eq!(
            qk_host_start(host, bind_ip.as_ptr(), good_secret.as_ptr(), true, &mut port),
            0
        );
        let mut rogue_sid: u32 = 0;
        assert!(qk_client_connect(
            rogue,
            bind_ip.as_ptr(),
            port,
            empty_secret.as_ptr(),
            std::ptr::null(),
            &mut rogue_sid
        ) < 0);

        qk_host_stop(host);
        qk_engine_destroy(rogue);
        qk_engine_destroy(host);
        let _ = std::fs::remove_dir_all(&rogue_dir);
    }

    let _ = std::fs::remove_dir_all(&host_dir);
    let _ = std::fs::remove_dir_all(&cli_dir);
}
