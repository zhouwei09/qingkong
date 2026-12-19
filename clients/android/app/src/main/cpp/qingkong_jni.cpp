#include "aaudio_engine.hpp"
#include "qingkong_core.h"

#include <android/log.h>
#include <jni.h>

#include <atomic>
#include <cstdint>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

#define QK_JNI_TAG "QingKongJNI"
#define QK_JNI_ERR(...) __android_log_print(ANDROID_LOG_ERROR, QK_JNI_TAG, __VA_ARGS__)

namespace {

JavaVM* g_jvm = nullptr;

class JniThreadScope {
public:
    JniThreadScope() {
        if (g_jvm == nullptr) {
            return;
        }
        const jint status = g_jvm->GetEnv(reinterpret_cast<void**>(&env_), JNI_VERSION_1_6);
        if (status == JNI_EDETACHED) {
            if (g_jvm->AttachCurrentThread(&env_, nullptr) == JNI_OK) {
                attached_ = true;
            } else {
                env_ = nullptr;
            }
        } else if (status != JNI_OK) {
            env_ = nullptr;
        }
    }

    ~JniThreadScope() {
        if (attached_ && g_jvm != nullptr) {
            g_jvm->DetachCurrentThread();
        }
    }

    JNIEnv* env() const noexcept { return env_; }

private:
    JNIEnv* env_ = nullptr;
    bool attached_ = false;
};

struct NativeContext {
    QkEngine* engine = nullptr;
    qingkong::android::AAudioEngine aaudio;
    std::atomic<uint32_t> active_session_id{0};
    std::atomic<bool> shutting_down{false};

    jobject listener_global = nullptr;
    jmethodID on_event_method = nullptr;
    jmethodID on_video_method = nullptr;
    jmethodID on_control_method = nullptr;
};

std::string jstring_to_utf8(JNIEnv* env, jstring jstr) {
    if (env == nullptr || jstr == nullptr) {
        return {};
    }
    const char* chars = env->GetStringUTFChars(jstr, nullptr);
    if (chars == nullptr) {
        return {};
    }
    std::string out(chars);
    env->ReleaseStringUTFChars(jstr, chars);
    return out;
}

void c_on_event(void* ctx, uint32_t session_id, QkEventType event, const char* detail_utf8, uint64_t value) {
    auto* native = static_cast<NativeContext*>(ctx);
    if (native == nullptr || native->shutting_down.load(std::memory_order_acquire)) {
        return;
    }
    if (event == QK_EVENT_CONNECTED) {
        native->active_session_id.store(session_id, std::memory_order_release);
    } else if (event == QK_EVENT_DISCONNECTED) {
        uint32_t expected = session_id;
        native->active_session_id.compare_exchange_strong(expected, 0, std::memory_order_acq_rel);
    }

    JniThreadScope scope;
    JNIEnv* env = scope.env();
    if (env == nullptr || native->listener_global == nullptr || native->on_event_method == nullptr) {
        return;
    }

    jstring jdetail = env->NewStringUTF(detail_utf8 != nullptr ? detail_utf8 : "");
    env->CallVoidMethod(
        native->listener_global,
        native->on_event_method,
        static_cast<jint>(session_id),
        static_cast<jint>(event),
        jdetail,
        static_cast<jlong>(value));
    if (jdetail != nullptr) {
        env->DeleteLocalRef(jdetail);
    }
    if (env->ExceptionCheck()) {
        env->ExceptionClear();
    }
}

void c_on_video(void* ctx,
                uint32_t session_id,
                uint8_t codec,
                bool is_key,
                uint64_t pts_us,
                const uint8_t* data,
                size_t len) {
    auto* native = static_cast<NativeContext*>(ctx);
    if (native == nullptr || native->shutting_down.load(std::memory_order_acquire) || data == nullptr || len == 0) {
        return;
    }

    JniThreadScope scope;
    JNIEnv* env = scope.env();
    if (env == nullptr || native->listener_global == nullptr || native->on_video_method == nullptr) {
        return;
    }

    // Zero-copy DirectByteBuffer wrapping `data` strictly for the duration of the synchronous callback.
    jobject direct_buf = env->NewDirectByteBuffer(const_cast<uint8_t*>(data), static_cast<jlong>(len));
    if (direct_buf == nullptr) {
        return;
    }
    env->CallVoidMethod(
        native->listener_global,
        native->on_video_method,
        static_cast<jint>(session_id),
        static_cast<jint>(codec),
        static_cast<jboolean>(is_key ? JNI_TRUE : JNI_FALSE),
        static_cast<jlong>(pts_us),
        direct_buf);
    env->DeleteLocalRef(direct_buf);
    if (env->ExceptionCheck()) {
        env->ExceptionClear();
    }
}

void c_on_audio(void* ctx,
                uint32_t session_id,
                bool is_uplink_mic,
                uint64_t pts_us,
                const float* interleaved_pcm,
                size_t frames) {
    (void)session_id;
    (void)is_uplink_mic;
    (void)pts_us;
    auto* native = static_cast<NativeContext*>(ctx);
    if (native == nullptr || native->shutting_down.load(std::memory_order_acquire) ||
        interleaved_pcm == nullptr || frames == 0) {
        return;
    }
    // Direct C++ -> AAudio lock-free ring buffer without JNI hop overhead in steady state!
    native->aaudio.enqueue_playback(interleaved_pcm, frames);
}

void c_on_control(void* ctx, uint32_t session_id, uint8_t channel_type, const uint8_t* data, size_t len) {
    auto* native = static_cast<NativeContext*>(ctx);
    if (native == nullptr || native->shutting_down.load(std::memory_order_acquire) || data == nullptr || len == 0) {
        return;
    }

    JniThreadScope scope;
    JNIEnv* env = scope.env();
    if (env == nullptr || native->listener_global == nullptr || native->on_control_method == nullptr) {
        return;
    }

    jbyteArray arr = env->NewByteArray(static_cast<jsize>(len));
    if (arr == nullptr) {
        return;
    }
    env->SetByteArrayRegion(arr, 0, static_cast<jsize>(len), reinterpret_cast<const jbyte*>(data));
    env->CallVoidMethod(
        native->listener_global,
        native->on_control_method,
        static_cast<jint>(session_id),
        static_cast<jint>(channel_type),
        arr);
    env->DeleteLocalRef(arr);
    if (env->ExceptionCheck()) {
        env->ExceptionClear();
    }
}

}  // namespace

extern "C" {

JNIEXPORT jint JNICALL JNI_OnLoad(JavaVM* vm, void* reserved) {
    (void)reserved;
    g_jvm = vm;
    return JNI_VERSION_1_6;
}

JNIEXPORT jlong JNICALL
Java_local_zhou_qingkong_core_NativeCore_nativeCreateEngine(
    JNIEnv* env,
    jobject thiz,
    jint role,
    jstring identity_dir,
    jint udp_port,
    jint fec_parity_pct,
    jboolean enable_nack,
    jboolean enable_asrc,
    jint target_audio_jitter_ms,
    jobject listener) {
    (void)thiz;
    auto native = std::make_unique<NativeContext>();

    if (listener != nullptr) {
        native->listener_global = env->NewGlobalRef(listener);
        jclass cls = env->GetObjectClass(listener);
        if (cls != nullptr) {
            native->on_event_method = env->GetMethodID(cls, "onNativeEvent", "(IILjava/lang/String;J)V");
            native->on_video_method = env->GetMethodID(cls, "onNativeVideoFrame", "(IIZJLjava/nio/ByteBuffer;)V");
            native->on_control_method = env->GetMethodID(cls, "onNativeControlPacket", "(II[B)V");
            env->DeleteLocalRef(cls);
        }
        if (native->on_event_method == nullptr ||
            native->on_video_method == nullptr ||
            native->on_control_method == nullptr) {
            QK_JNI_ERR("Failed to resolve Kotlin callback methods");
            if (env->ExceptionCheck()) {
                env->ExceptionClear();
            }
            if (native->listener_global != nullptr) {
                env->DeleteGlobalRef(native->listener_global);
            }
            return 0;
        }
    }

    QkConfig cfg{};
    cfg.udp_port = static_cast<uint16_t>(udp_port);
    cfg.fec_parity_pct = static_cast<uint8_t>(fec_parity_pct);
    cfg.enable_nack = (enable_nack == JNI_TRUE);
    cfg.enable_asrc = (enable_asrc == JNI_TRUE);
    cfg.target_audio_jitter_ms = static_cast<uint32_t>(target_audio_jitter_ms);

    QkCallbacks cbs{};
    cbs.ctx = native.get();
    cbs.on_event = &c_on_event;
    cbs.on_video = &c_on_video;
    cbs.on_audio = &c_on_audio;
    cbs.on_control = &c_on_control;

    const std::string dir = jstring_to_utf8(env, identity_dir);
    native->engine = qk_engine_create(
        static_cast<QkRole>(role),
        dir.empty() ? nullptr : dir.c_str(),
        &cfg,
        cbs);

    if (native->engine == nullptr) {
        if (native->listener_global != nullptr) {
            env->DeleteGlobalRef(native->listener_global);
        }
        return 0;
    }

    return reinterpret_cast<jlong>(native.release());
}

JNIEXPORT void JNICALL
Java_local_zhou_qingkong_core_NativeCore_nativeDestroyEngine(JNIEnv* env, jobject thiz, jlong handle) {
    (void)thiz;
    auto* native = reinterpret_cast<NativeContext*>(handle);
    if (native == nullptr) {
        return;
    }
    native->shutting_down.store(true, std::memory_order_release);
    native->aaudio.stop();
    if (native->engine != nullptr) {
        qk_engine_destroy(native->engine);
        native->engine = nullptr;
    }
    if (native->listener_global != nullptr) {
        env->DeleteGlobalRef(native->listener_global);
        native->listener_global = nullptr;
    }
    delete native;
}

JNIEXPORT jstring JNICALL
Java_local_zhou_qingkong_core_NativeCore_nativeGetIdentityFingerprint(JNIEnv* env, jobject thiz, jlong handle) {
    (void)thiz;
    auto* native = reinterpret_cast<NativeContext*>(handle);
    if (native == nullptr || native->engine == nullptr) {
        return env->NewStringUTF("");
    }
    char buf[128]{};
    if (qk_get_identity_fingerprint(native->engine, buf, sizeof(buf)) != 0) {
        return env->NewStringUTF("");
    }
    buf[sizeof(buf) - 1] = '\0';
    return env->NewStringUTF(buf);
}

JNIEXPORT jint JNICALL
Java_local_zhou_qingkong_core_NativeCore_nativeClientConnect(
    JNIEnv* env,
    jobject thiz,
    jlong handle,
    jstring host_ip,
    jint port,
    jstring secret_20,
    jstring expected_fingerprint_hex) {
    (void)thiz;
    auto* native = reinterpret_cast<NativeContext*>(handle);
    if (native == nullptr || native->engine == nullptr) {
        return -1;
    }
    const std::string host = jstring_to_utf8(env, host_ip);
    const std::string secret = jstring_to_utf8(env, secret_20);
    const std::string fp = jstring_to_utf8(env, expected_fingerprint_hex);

    uint32_t sid = 0;
    const int32_t rc = qk_client_connect(
        native->engine,
        host.c_str(),
        static_cast<uint16_t>(port),
        secret.empty() ? nullptr : secret.c_str(),
        fp.empty() ? nullptr : fp.c_str(),
        &sid);
    if (rc != 0) {
        return -1;
    }
    native->active_session_id.store(sid, std::memory_order_release);
    return static_cast<jint>(sid);
}

JNIEXPORT void JNICALL
Java_local_zhou_qingkong_core_NativeCore_nativeSessionClose(JNIEnv* env, jobject thiz, jlong handle, jint session_id) {
    (void)env;
    (void)thiz;
    auto* native = reinterpret_cast<NativeContext*>(handle);
    if (native == nullptr || native->engine == nullptr) {
        return;
    }
    native->active_session_id.store(0, std::memory_order_release);
    qk_session_close(native->engine, static_cast<uint32_t>(session_id));
}

JNIEXPORT jint JNICALL
Java_local_zhou_qingkong_core_NativeCore_nativeSendPacket(
    JNIEnv* env,
    jobject thiz,
    jlong handle,
    jint session_id,
    jint channel_type,
    jbyteArray data,
    jint length) {
    (void)thiz;
    auto* native = reinterpret_cast<NativeContext*>(handle);
    if (native == nullptr || native->engine == nullptr || data == nullptr || length <= 0) {
        return -1;
    }
    jbyte* raw = env->GetByteArrayElements(data, nullptr);
    if (raw == nullptr) {
        return -1;
    }
    const int32_t rc = qk_send_packet(
        native->engine,
        static_cast<uint32_t>(session_id),
        static_cast<uint8_t>(channel_type),
        reinterpret_cast<const uint8_t*>(raw),
        static_cast<size_t>(length));
    env->ReleaseByteArrayElements(data, raw, JNI_ABORT);
    return static_cast<jint>(rc);
}

JNIEXPORT jboolean JNICALL
Java_local_zhou_qingkong_core_NativeCore_nativeStartAudio(
    JNIEnv* env,
    jobject thiz,
    jlong handle,
    jboolean enable_mic) {
    (void)env;
    (void)thiz;
    auto* native = reinterpret_cast<NativeContext*>(handle);
    if (native == nullptr || native->engine == nullptr) {
        return JNI_FALSE;
    }
    const bool ok = native->aaudio.start(
        enable_mic == JNI_TRUE,
        [native](const float* interleaved_pcm, size_t frames, uint64_t pts_us) {
            const uint32_t sid = native->active_session_id.load(std::memory_order_acquire);
            if (sid != 0 && native->engine != nullptr && !native->shutting_down.load(std::memory_order_acquire)) {
                // Direct C++ mic uplink feed -> Rust Opus encoder without JNI hop!
                qk_send_audio_pcm(native->engine, sid, true, pts_us, interleaved_pcm, frames);
            }
        });
    return ok ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT void JNICALL
Java_local_zhou_qingkong_core_NativeCore_nativeStopAudio(JNIEnv* env, jobject thiz, jlong handle) {
    (void)env;
    (void)thiz;
    auto* native = reinterpret_cast<NativeContext*>(handle);
    if (native != nullptr) {
        native->aaudio.stop();
    }
}

JNIEXPORT void JNICALL
Java_local_zhou_qingkong_core_NativeCore_nativeSetMicEnabled(
    JNIEnv* env,
    jobject thiz,
    jlong handle,
    jboolean enabled) {
    (void)env;
    (void)thiz;
    auto* native = reinterpret_cast<NativeContext*>(handle);
    if (native != nullptr) {
        native->aaudio.set_mic_enabled(enabled == JNI_TRUE);
    }
}

JNIEXPORT jboolean JNICALL
Java_local_zhou_qingkong_core_NativeCore_nativeGetStats(
    JNIEnv* env,
    jobject thiz,
    jlong handle,
    jint session_id,
    jlongArray out_fields_7) {
    (void)thiz;
    auto* native = reinterpret_cast<NativeContext*>(handle);
    if (native == nullptr || native->engine == nullptr || out_fields_7 == nullptr) {
        return JNI_FALSE;
    }
    if (env->GetArrayLength(out_fields_7) < 7) {
        return JNI_FALSE;
    }

    QkStats st{};
    if (qk_get_stats(native->engine, static_cast<uint32_t>(session_id), &st) != 0) {
        return JNI_FALSE;
    }

    jlong vals[7] = {
        static_cast<jlong>(st.rtt_us),
        static_cast<jlong>(st.loss_ppm),
        static_cast<jlong>(st.fec_recovered),
        static_cast<jlong>(st.nack_sent),
        static_cast<jlong>(st.asrc_ppm),
        static_cast<jlong>(st.tx_bytes),
        static_cast<jlong>(st.rx_bytes),
    };
    env->SetLongArrayRegion(out_fields_7, 0, 7, vals);
    return JNI_TRUE;
}

}  // extern "C"
