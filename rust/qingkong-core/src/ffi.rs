use std::ffi::{c_void, CStr};
use std::os::raw::c_char;
use std::path::PathBuf;
use std::sync::Arc;

use crate::transport::{EngineInner, QkCallbacks, QkConfig, QkRole, QkStats};

pub struct QkEngine {
    pub inner: Arc<EngineInner>,
}

unsafe fn opt_cstr_to_string(ptr: *const c_char) -> Option<String> {
    if ptr.is_null() {
        return None;
    }
    CStr::from_ptr(ptr).to_str().ok().map(|s| s.to_string())
}

#[no_mangle]
pub unsafe extern "C" fn qk_engine_create(
    role: i32,
    identity_dir_utf8: *const c_char,
    cfg: *const QkConfig,
    callbacks: QkCallbacks,
) -> *mut QkEngine {
    let qk_role = match role {
        1 => QkRole::Host,
        2 => QkRole::Client,
        _ => return std::ptr::null_mut(),
    };
    let dir_opt = opt_cstr_to_string(identity_dir_utf8)
        .filter(|s| !s.trim().is_empty())
        .map(PathBuf::from);
    let config = if cfg.is_null() {
        QkConfig::default()
    } else {
        *cfg
    };

    match EngineInner::new(qk_role, dir_opt.as_deref(), config, callbacks) {
        Ok(inner) => Box::into_raw(Box::new(QkEngine { inner })),
        Err(_) => std::ptr::null_mut(),
    }
}

#[no_mangle]
pub unsafe extern "C" fn qk_engine_destroy(engine: *mut QkEngine) {
    if engine.is_null() {
        return;
    }
    let boxed = Box::from_raw(engine);
    boxed.inner.destroy();
}

#[no_mangle]
pub unsafe extern "C" fn qk_host_start(
    engine: *mut QkEngine,
    bind_ip_utf8: *const c_char,
    secret_20_utf8: *const c_char,
    allow_direct_connect: bool,
    out_port: *mut u16,
) -> i32 {
    if engine.is_null() {
        return -1;
    }
    let eng = &*engine;
    let bind_ip = opt_cstr_to_string(bind_ip_utf8).unwrap_or_else(|| "0.0.0.0".to_string());
    let secret = opt_cstr_to_string(secret_20_utf8).unwrap_or_default();
    match eng.inner.host_start(&bind_ip, &secret, allow_direct_connect) {
        Ok(port) => {
            if !out_port.is_null() {
                *out_port = port;
            }
            0
        }
        Err(code) => code,
    }
}

#[no_mangle]
pub unsafe extern "C" fn qk_host_stop(engine: *mut QkEngine) {
    if engine.is_null() {
        return;
    }
    let eng = &*engine;
    eng.inner.host_stop();
}

#[no_mangle]
pub unsafe extern "C" fn qk_client_connect(
    engine: *mut QkEngine,
    host_ip_utf8: *const c_char,
    port: u16,
    secret_20_utf8: *const c_char,
    expected_fingerprint_hex: *const c_char,
    out_session_id: *mut u32,
) -> i32 {
    if engine.is_null() || host_ip_utf8.is_null() {
        return -1;
    }
    let eng = &*engine;
    let Some(host_ip) = opt_cstr_to_string(host_ip_utf8) else {
        return -1;
    };
    let secret = opt_cstr_to_string(secret_20_utf8).unwrap_or_default();
    let expected_fp = opt_cstr_to_string(expected_fingerprint_hex);
    match eng
        .inner
        .client_connect(&host_ip, port, &secret, expected_fp.as_deref())
    {
        Ok(sid) => {
            if !out_session_id.is_null() {
                *out_session_id = sid;
            }
            0
        }
        Err(code) => code,
    }
}

#[no_mangle]
pub unsafe extern "C" fn qk_session_close(engine: *mut QkEngine, session_id: u32) {
    if engine.is_null() {
        return;
    }
    let eng = &*engine;
    eng.inner.session_close(session_id);
}

#[no_mangle]
pub unsafe extern "C" fn qk_get_identity_fingerprint(
    engine: *mut QkEngine,
    out_buf: *mut c_char,
    buf_len: usize,
) -> i32 {
    if engine.is_null() || out_buf.is_null() || buf_len == 0 {
        return -1;
    }
    let eng = &*engine;
    let fp = eng.inner.identity.fingerprint_hex.as_bytes();
    if buf_len < fp.len() + 1 {
        return -2;
    }
    let dst = std::slice::from_raw_parts_mut(out_buf as *mut u8, buf_len);
    dst[..fp.len()].copy_from_slice(fp);
    dst[fp.len()] = 0;
    0
}

#[no_mangle]
pub unsafe extern "C" fn qk_send_video(
    engine: *mut QkEngine,
    session_id: u32,
    codec: u8,
    is_key: bool,
    pts_us: u64,
    data: *const u8,
    len: usize,
) -> i32 {
    if engine.is_null() || (data.is_null() && len > 0) {
        return -1;
    }
    let eng = &*engine;
    let slice = if len == 0 {
        &[]
    } else {
        std::slice::from_raw_parts(data, len)
    };
    eng.inner.send_video(session_id, codec, is_key, pts_us, slice)
}

#[no_mangle]
pub unsafe extern "C" fn qk_send_audio_pcm(
    engine: *mut QkEngine,
    session_id: u32,
    is_uplink_mic: bool,
    pts_us: u64,
    interleaved_pcm: *const f32,
    frames: usize,
) -> i32 {
    if engine.is_null() || (interleaved_pcm.is_null() && frames > 0) {
        return -1;
    }
    let eng = &*engine;
    let slice = if frames == 0 {
        &[]
    } else {
        std::slice::from_raw_parts(interleaved_pcm, frames * 2)
    };
    eng.inner
        .send_audio_pcm(session_id, is_uplink_mic, pts_us, slice, frames)
}

#[no_mangle]
pub unsafe extern "C" fn qk_send_packet(
    engine: *mut QkEngine,
    session_id: u32,
    channel_type: u8,
    data: *const u8,
    len: usize,
) -> i32 {
    if engine.is_null() || (data.is_null() && len > 0) {
        return -1;
    }
    let eng = &*engine;
    let slice = if len == 0 {
        &[]
    } else {
        std::slice::from_raw_parts(data, len)
    };
    eng.inner.send_packet(session_id, channel_type, slice)
}

#[no_mangle]
pub unsafe extern "C" fn qk_get_stats(
    engine: *mut QkEngine,
    session_id: u32,
    out_stats: *mut QkStats,
) -> i32 {
    if engine.is_null() || out_stats.is_null() {
        return -1;
    }
    let eng = &*engine;
    match eng.inner.get_stats(session_id) {
        Some(stats) => {
            *out_stats = stats;
            0
        }
        None => -2,
    }
}

// Keep unused import suppression unnecessary if c_void is used directly in signature types
#[allow(dead_code)]
fn _assert_callbacks_ffi_layout(_: *mut c_void) {}
