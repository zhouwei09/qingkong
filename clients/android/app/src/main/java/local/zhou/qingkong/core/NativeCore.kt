package local.zhou.qingkong.core

import android.net.Uri
import java.nio.ByteBuffer

enum class QkEventType(val code: Int) {
    CONNECTED(1),
    DISCONNECTED(2),
    PEER_VERIFY_TOFU(3),
    KEYFRAME_REQUESTED(4),
    BITRATE_ADAPT(5),
    ERROR(6);

    companion object {
        fun fromCode(code: Int): QkEventType? = values().firstOrNull { it.code == code }
    }
}

data class QkConfig(
    val udpPort: Int = 0,
    val fecParityPct: Int = 15,
    val enableNack: Boolean = true,
    val enableAsrc: Boolean = true,
    val targetAudioJitterMs: Int = 24
)

data class QkStats(
    val rttUs: Long,
    val lossPpm: Long,
    val fecRecovered: Long,
    val nackSent: Long,
    val asrcPpm: Long,
    val txBytes: Long,
    val rxBytes: Long
)

data class PairingUri(
    val host: String,
    val port: Int,
    val secret: String = "",
    val fingerprint: String = "",
    val allowDirect: Boolean = false
) {
    companion object {
        fun parse(raw: String): PairingUri? {
            val trimmed = raw.trim()
            if (trimmed.isEmpty()) return null
            val normalized = if (trimmed.startsWith("qingkong://") || trimmed.startsWith("qk://")) {
                trimmed
            } else {
                "qk://$trimmed"
            }
            val uri = Uri.parse(normalized)
            val isPairRoute = (uri.scheme == "qingkong" && uri.host == "pair")
            val host = if (isPairRoute) {
                uri.getQueryParameter("ip") ?: uri.getQueryParameter("host")
            } else {
                uri.host ?: uri.getQueryParameter("ip") ?: uri.getQueryParameter("host")
            }
            if (host.isNullOrBlank()) return null

            val port = if (isPairRoute || uri.port !in 1..65535) {
                uri.getQueryParameter("port")?.toIntOrNull() ?: -1
            } else {
                uri.port
            }
            if (port !in 1..65535) return null

            val secret = uri.getQueryParameter("code")
                ?: uri.getQueryParameter("secret")
                ?: uri.getQueryParameter("s")
                ?: ""
            val fp = uri.getQueryParameter("fp")
                ?: uri.getQueryParameter("fingerprint")
                ?: ""
            val directVal = uri.getQueryParameter("direct") ?: ""
            val allowDirect = (directVal == "1" || directVal.equals("true", ignoreCase = true))
            return PairingUri(
                host = host,
                port = port,
                secret = secret,
                fingerprint = fp,
                allowDirect = allowDirect
            )
        }
    }
}

interface NativeCoreListener {
    fun onEvent(sessionId: Int, event: QkEventType?, detail: String, value: Long)
    fun onVideoFrame(sessionId: Int, codec: Int, isKey: Boolean, ptsUs: Long, data: ByteBuffer)
    fun onControlPacket(sessionId: Int, channelType: Int, data: ByteArray)
}

class NativeCore(
    identityDir: String,
    config: QkConfig = QkConfig(),
    private val listener: NativeCoreListener
) {
    companion object {
        const val ROLE_HOST = 1
        const val ROLE_CLIENT = 2

        const val CHANNEL_INPUT_EVENT = 0x30
        const val CHANNEL_CONTROL_JSON = 0x40

        const val CODEC_H264_BASELINE = 0
        const val CODEC_H264 = 1
        const val CODEC_HEVC = 2

        init {
            System.loadLibrary("qingkong_jni")
        }
    }

    private var nativeHandle: Long = 0L
    @Volatile
    var activeSessionId: Int = 0
        private set

    private val callbackBridge = object {
        @Suppress("unused")
        fun onNativeEvent(sessionId: Int, eventCode: Int, detail: String, value: Long) {
            val ev = QkEventType.fromCode(eventCode)
            if (ev == QkEventType.CONNECTED) {
                activeSessionId = sessionId
            } else if (ev == QkEventType.DISCONNECTED && activeSessionId == sessionId) {
                activeSessionId = 0
            }
            listener.onEvent(sessionId, ev, detail, value)
        }

        @Suppress("unused")
        fun onNativeVideoFrame(sessionId: Int, codec: Int, isKey: Boolean, ptsUs: Long, data: ByteBuffer) {
            listener.onVideoFrame(sessionId, codec, isKey, ptsUs, data)
        }

        @Suppress("unused")
        fun onNativeControlPacket(sessionId: Int, channelType: Int, data: ByteArray) {
            listener.onControlPacket(sessionId, channelType, data)
        }
    }

    init {
        nativeHandle = nativeCreateEngine(
            ROLE_CLIENT,
            identityDir,
            config.udpPort,
            config.fecParityPct,
            config.enableNack,
            config.enableAsrc,
            config.targetAudioJitterMs,
            callbackBridge
        )
    }

    val isValid: Boolean
        get() = nativeHandle != 0L

    fun getIdentityFingerprint(): String {
        if (nativeHandle == 0L) return ""
        return nativeGetIdentityFingerprint(nativeHandle)
    }

    fun connect(uri: PairingUri): Int {
        if (nativeHandle == 0L) return -1
        val sid = nativeClientConnect(
            nativeHandle,
            uri.host,
            uri.port,
            uri.secret,
            uri.fingerprint
        )
        if (sid > 0) {
            activeSessionId = sid
        }
        return sid
    }

    fun disconnect() {
        val sid = activeSessionId
        if (nativeHandle != 0L && sid > 0) {
            nativeSessionClose(nativeHandle, sid)
            activeSessionId = 0
        }
    }

    fun sendPacket(channelType: Int, payload: ByteArray, length: Int = payload.size): Boolean {
        val sid = activeSessionId
        if (nativeHandle == 0L || sid <= 0) return false
        return nativeSendPacket(nativeHandle, sid, channelType, payload, length) == 0
    }

    fun startAudio(enableMic: Boolean): Boolean {
        if (nativeHandle == 0L) return false
        return nativeStartAudio(nativeHandle, enableMic)
    }

    fun stopAudio() {
        if (nativeHandle != 0L) {
            nativeStopAudio(nativeHandle)
        }
    }

    fun setMicEnabled(enabled: Boolean) {
        if (nativeHandle != 0L) {
            nativeSetMicEnabled(nativeHandle, enabled)
        }
    }

    fun getStats(): QkStats? {
        val sid = activeSessionId
        if (nativeHandle == 0L || sid <= 0) return null
        val out = LongArray(7)
        if (!nativeGetStats(nativeHandle, sid, out)) return null
        return QkStats(
            rttUs = out[0],
            lossPpm = out[1],
            fecRecovered = out[2],
            nackSent = out[3],
            asrcPpm = out[4],
            txBytes = out[5],
            rxBytes = out[6]
        )
    }

    fun destroy() {
        if (nativeHandle != 0L) {
            stopAudio()
            disconnect()
            nativeDestroyEngine(nativeHandle)
            nativeHandle = 0L
        }
    }

    private external fun nativeCreateEngine(
        role: Int,
        identityDir: String,
        udpPort: Int,
        fecParityPct: Int,
        enableNack: Boolean,
        enableAsrc: Boolean,
        targetAudioJitterMs: Int,
        listener: Any
    ): Long

    private external fun nativeDestroyEngine(handle: Long)
    private external fun nativeGetIdentityFingerprint(handle: Long): String
    private external fun nativeClientConnect(
        handle: Long,
        hostIp: String,
        port: Int,
        secret20: String,
        expectedFingerprintHex: String
    ): Int
    private external fun nativeSessionClose(handle: Long, sessionId: Int)
    private external fun nativeSendPacket(
        handle: Long,
        sessionId: Int,
        channelType: Int,
        data: ByteArray,
        length: Int
    ): Int
    private external fun nativeStartAudio(handle: Long, enableMic: Boolean): Boolean
    private external fun nativeStopAudio(handle: Long)
    private external fun nativeSetMicEnabled(handle: Long, enabled: Boolean)
    private external fun nativeGetStats(handle: Long, sessionId: Int, outFields7: LongArray): Boolean
}
