package local.zhou.qingkong.media

import android.media.MediaCodec
import android.media.MediaFormat
import android.os.Build
import android.view.Surface
import local.zhou.qingkong.core.NativeCore
import java.nio.ByteBuffer
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong

// Zero-copy Surface-backed MediaCodec decoder tuned for ultra-low-latency HEVC / H.264 playback.
class VideoDecoderSurface {

    @Volatile
    private var codec: MediaCodec? = null
    @Volatile
    private var surface: Surface? = null
    @Volatile
    private var currentCodecType: Int = NativeCore.CODEC_HEVC
    @Volatile
    private var configured = false
    @Volatile
    private var awaitingKeyframe = true

    private var videoWidth = 2752
    private var videoHeight = 2064
    private var cachedCsd0: ByteArray? = null

    private val renderedFrames = AtomicLong(0L)
    private val lastRenderNs = AtomicLong(0L)
    private val currentFps = AtomicInteger(0)
    private var fpsWindowStartNs = 0L
    private var fpsWindowCount = 0

    private val codecLock = Any()

    fun attachSurface(newSurface: Surface?, width: Int = 2752, height: Int = 2064) {
        synchronized(codecLock) {
            surface = newSurface
            if (width > 0 && height > 0) {
                videoWidth = width
                videoHeight = height
            }
            if (newSurface == null) {
                releaseLocked()
            } else {
                reconfigureLocked(currentCodecType)
            }
        }
    }

    private fun isH264(codecType: Int): Boolean =
        codecType == NativeCore.CODEC_H264_BASELINE || codecType == NativeCore.CODEC_H264

    fun submitAccessUnit(codecType: Int, isKey: Boolean, ptsUs: Long, data: ByteBuffer) {
        synchronized(codecLock) {
            if (surface == null) return

            if (codec == null || isH264(currentCodecType) != isH264(codecType) || !configured) {
                reconfigureLocked(codecType)
            }
            val mc = codec ?: return

            if (awaitingKeyframe && !isKey) {
                return
            }

            // Copy ByteBuffer slice into MediaCodec input buffer (data is valid only for callback duration).
            val len = data.remaining()
            if (len <= 0) return

            val bytes = ByteArray(len)
            data.get(bytes)
            convertAvccHvccToAnnexBInPlaceIfNeeded(bytes)

            if (isKey) {
                val csd = extractParameterSets(codecType, bytes)
                if (csd != null) {
                    cachedCsd0 = csd
                    queueBufferLocked(mc, csd, ptsUs, MediaCodec.BUFFER_FLAG_CODEC_CONFIG)
                }
                awaitingKeyframe = false
            }

            val flags = if (isKey) MediaCodec.BUFFER_FLAG_KEY_FRAME else 0
            queueBufferLocked(mc, bytes, ptsUs, flags)
            drainOutputLocked(mc)
        }
    }

    fun fps(): Int = currentFps.get()
    fun totalRenderedFrames(): Long = renderedFrames.get()

    fun release() {
        synchronized(codecLock) {
            surface = null
            releaseLocked()
        }
    }

    private fun reconfigureLocked(codecType: Int) {
        releaseLocked()
        val targetSurface = surface ?: return
        currentCodecType = codecType

        val mime = if (isH264(codecType)) {
            MediaFormat.MIMETYPE_VIDEO_AVC
        } else {
            MediaFormat.MIMETYPE_VIDEO_HEVC
        }

        val format = MediaFormat.createVideoFormat(mime, videoWidth, videoHeight).apply {
            setInteger(MediaFormat.KEY_PRIORITY, 0) // Realtime priority
            setInteger(MediaFormat.KEY_OPERATING_RATE, 120)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
            }
            setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 2 * 1024 * 1024)
            cachedCsd0?.let { csd ->
                setByteBuffer("csd-0", ByteBuffer.wrap(csd))
            }
        }

        try {
            val mc = MediaCodec.createDecoderByType(mime)
            mc.configure(format, targetSurface, null, 0)
            mc.start()
            codec = mc
            configured = true
            awaitingKeyframe = true
        } catch (_: Throwable) {
            releaseLocked()
        }
    }

    private fun releaseLocked() {
        configured = false
        awaitingKeyframe = true
        val mc = codec
        codec = null
        if (mc != null) {
            try {
                mc.stop()
            } catch (_: Throwable) {
            }
            try {
                mc.release()
            } catch (_: Throwable) {
            }
        }
    }

    private fun queueBufferLocked(mc: MediaCodec, payload: ByteArray, ptsUs: Long, flags: Int) {
        try {
            val inIdx = mc.dequeueInputBuffer(4000L)
            if (inIdx < 0) {
                return
            }
            val buf = mc.getInputBuffer(inIdx) ?: return
            buf.clear()
            if (payload.size > buf.capacity()) {
                return
            }
            buf.put(payload)
            mc.queueInputBuffer(inIdx, 0, payload.size, ptsUs, flags)
        } catch (_: Throwable) {
            configured = false
        }
    }

    private fun drainOutputLocked(mc: MediaCodec) {
        val info = MediaCodec.BufferInfo()
        try {
            while (true) {
                val outIdx = mc.dequeueOutputBuffer(info, 0L)
                if (outIdx >= 0) {
                    // Render immediately to Surface without timestamp pacing delay (lowest latency).
                    mc.releaseOutputBuffer(outIdx, true)
                    val total = renderedFrames.incrementAndGet()
                    val now = System.nanoTime()
                    lastRenderNs.set(now)
                    if (fpsWindowStartNs == 0L) {
                        fpsWindowStartNs = now
                    }
                    fpsWindowCount++
                    if (now - fpsWindowStartNs >= 1_000_000_000L) {
                        currentFps.set(fpsWindowCount)
                        fpsWindowCount = 0
                        fpsWindowStartNs = now
                    }
                    if (total == Long.MAX_VALUE) {
                        renderedFrames.set(0L)
                    }
                } else if (outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                    val outFmt = mc.outputFormat
                    val w = outFmt.getInteger(MediaFormat.KEY_WIDTH)
                    val h = outFmt.getInteger(MediaFormat.KEY_HEIGHT)
                    if (w > 0 && h > 0) {
                        videoWidth = w
                        videoHeight = h
                    }
                } else {
                    break
                }
            }
        } catch (_: Throwable) {
            configured = false
        }
    }

    // Converts 4-byte big-endian length-prefixed AVCC/HVCC NAL streams (e.g. Mac VideoToolbox)
    // in-place into Annex-B (00 00 00 01).
    // Priority: 4B Annex-B (00 00 00 01) -> strict AVCC/HVCC length-boundary match -> fallback 3B Annex-B (00 00 01).
    // Checking AVCC before 3B Annex-B avoids misclassifying 256..511-byte single-NAL frames (00 00 01 xx).
    private fun convertAvccHvccToAnnexBInPlaceIfNeeded(buf: ByteArray) {
        if (buf.size < 5) return
        val startsWithAnnexB4 = (buf[0] == 0.toByte() && buf[1] == 0.toByte() && buf[2] == 0.toByte() && buf[3] == 1.toByte())
        if (startsWithAnnexB4) {
            return
        }

        // Pass 1: validate exact 4-byte big-endian NAL framing boundaries.
        var offset = 0
        var nalCount = 0
        while (offset + 4 <= buf.size) {
            val nalLen = ((buf[offset].toInt() and 0xFF) shl 24) or
                ((buf[offset + 1].toInt() and 0xFF) shl 16) or
                ((buf[offset + 2].toInt() and 0xFF) shl 8) or
                (buf[offset + 3].toInt() and 0xFF)
            if (nalLen <= 0 || offset.toLong() + 4L + nalLen.toLong() > buf.size.toLong()) {
                // Not valid AVCC/HVCC (including 3B Annex-B starting with 00 00 01) -> leave untouched.
                return
            }
            offset += 4 + nalLen
            nalCount++
        }
        if (offset != buf.size || nalCount == 0) {
            return
        }

        // Pass 2: overwrite 4-byte big-endian length prefix with 4-byte Annex-B start code in-place (zero extra allocation).
        var writePos = 0
        while (writePos + 4 <= buf.size) {
            val nalLen = ((buf[writePos].toInt() and 0xFF) shl 24) or
                ((buf[writePos + 1].toInt() and 0xFF) shl 16) or
                ((buf[writePos + 2].toInt() and 0xFF) shl 8) or
                (buf[writePos + 3].toInt() and 0xFF)
            buf[writePos] = 0
            buf[writePos + 1] = 0
            buf[writePos + 2] = 0
            buf[writePos + 3] = 1
            writePos += 4 + nalLen
        }
    }

    // Extracts Annex-B parameter sets (VPS/SPS/PPS) preceding the first VCL slice if present.
    private fun extractParameterSets(codecType: Int, annexB: ByteArray): ByteArray? {
        if (annexB.size < 5) return null
        val offsets = ArrayList<Int>(6)
        var i = 0
        while (i + 3 < annexB.size) {
            if (annexB[i] == 0.toByte() && annexB[i + 1] == 0.toByte()) {
                if (annexB[i + 2] == 1.toByte()) {
                    offsets.add(i)
                    i += 3
                    continue
                } else if (i + 4 < annexB.size && annexB[i + 2] == 0.toByte() && annexB[i + 3] == 1.toByte()) {
                    offsets.add(i)
                    i += 4
                    continue
                }
            }
            i++
        }
        if (offsets.isEmpty()) return null

        val h264 = isH264(codecType)
        var csdEnd = 0
        for (idx in offsets.indices) {
            val start = offsets[idx]
            val scLen = if (annexB[start + 2] == 1.toByte()) 3 else 4
            val hdrIdx = start + scLen
            if (hdrIdx >= annexB.size) break
            val nalType = if (h264) {
                annexB[hdrIdx].toInt() and 0x1F
            } else {
                (annexB[hdrIdx].toInt() ushr 1) and 0x3F
            }
            val isParam = if (h264) {
                nalType == 7 || nalType == 8
            } else {
                nalType == 32 || nalType == 33 || nalType == 34
            }
            if (!isParam) break
            csdEnd = if (idx + 1 < offsets.size) offsets[idx + 1] else annexB.size
        }

        return if (csdEnd > 0) annexB.copyOfRange(0, csdEnd) else null
    }
}
