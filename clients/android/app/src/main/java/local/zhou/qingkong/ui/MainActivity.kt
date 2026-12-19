package local.zhou.qingkong.ui

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.app.AlertDialog
import android.content.pm.PackageManager
import android.graphics.Color
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.view.Gravity
import android.view.KeyEvent
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import android.view.WindowManager
import android.widget.Button
import android.widget.EditText
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView
import local.zhou.qingkong.core.NativeCore
import local.zhou.qingkong.core.NativeCoreListener
import local.zhou.qingkong.core.PairingUri
import local.zhou.qingkong.core.QkConfig
import local.zhou.qingkong.core.QkEventType
import local.zhou.qingkong.input.TouchMouseKeyboardHandler
import local.zhou.qingkong.media.VideoDecoderSurface
import java.io.File
import java.nio.ByteBuffer
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

class MainActivity : Activity(), NativeCoreListener, SurfaceHolder.Callback {

    companion object {
        private const val REQ_RECORD_AUDIO = 1001
    }

    private lateinit var surfaceView: SurfaceView
    private lateinit var hudText: TextView
    private lateinit var uriInput: EditText
    private lateinit var connectBtn: Button
    private lateinit var micBtn: Button
    private lateinit var controlBar: LinearLayout

    private lateinit var nativeCore: NativeCore
    private val decoder = VideoDecoderSurface()
    private lateinit var inputHandler: TouchMouseKeyboardHandler

    private val uiHandler = Handler(Looper.getMainLooper())
    private val connectExecutor = Executors.newSingleThreadExecutor()
    private val connecting = AtomicBoolean(false)
    private var micEnabled = false
    private var connected = false

    private val hudRunnable = object : Runnable {
        override fun run() {
            updateHud()
            uiHandler.postDelayed(this, 500L)
        }
    }

    @SuppressLint("ClickableViewAccessibility")
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)

        val identityDir = File(filesDir, "qk_identity").apply { mkdirs() }.absolutePath
        nativeCore = NativeCore(identityDir, QkConfig(), this)
        inputHandler = TouchMouseKeyboardHandler { bytes ->
            nativeCore.sendPacket(NativeCore.CHANNEL_INPUT_EVENT, bytes)
        }

        val root = FrameLayout(this).apply {
            setBackgroundColor(Color.BLACK)
        }

        surfaceView = SurfaceView(this).apply {
            holder.addCallback(this@MainActivity)
            isFocusable = true
            isFocusableInTouchMode = true
            setOnTouchListener { v, ev -> inputHandler.onTouch(v, ev) }
            setOnGenericMotionListener { v, ev -> inputHandler.onGenericMotion(v, ev) }
        }
        root.addView(
            surfaceView,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT
            )
        )

        hudText = TextView(this).apply {
            setTextColor(Color.GREEN)
            setBackgroundColor(Color.argb(140, 0, 0, 0))
            textSize = 12f
            setPadding(18, 10, 18, 10)
            text = "QK 1.2.0 | Disconnected"
        }
        root.addView(
            hudText,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.WRAP_CONTENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.TOP or Gravity.START
            ).apply {
                setMargins(16, 16, 16, 16)
            }
        )

        uriInput = EditText(this).apply {
            hint = "qingkong://pair?ip=...&port=...&code=..."
            setTextColor(Color.WHITE)
            setHintTextColor(Color.LTGRAY)
            setSingleLine(true)
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
        }

        connectBtn = Button(this).apply {
            text = "Connect"
            setOnClickListener {
                if (connected) {
                    nativeCore.stopAudio()
                    nativeCore.disconnect()
                } else {
                    connectFromInput()
                }
            }
        }

        micBtn = Button(this).apply {
            text = "Mic: OFF"
            setOnClickListener { toggleMic() }
        }

        controlBar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            setBackgroundColor(Color.argb(180, 20, 24, 30))
            setPadding(16, 12, 16, 12)
            addView(uriInput)
            addView(connectBtn)
            addView(micBtn)
        }
        root.addView(
            controlBar,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.BOTTOM
            )
        )

        setContentView(root)
        uiHandler.post(hudRunnable)
    }

    override fun dispatchKeyEvent(event: KeyEvent): Boolean {
        if (connected && !uriInput.hasFocus() && inputHandler.onKeyEvent(event)) {
            return true
        }
        return super.dispatchKeyEvent(event)
    }

    override fun surfaceCreated(holder: SurfaceHolder) {
        decoder.attachSurface(holder.surface, surfaceView.width, surfaceView.height)
    }

    override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {
        decoder.attachSurface(holder.surface, width, height)
    }

    override fun surfaceDestroyed(holder: SurfaceHolder) {
        decoder.attachSurface(null)
    }

    override fun onEvent(sessionId: Int, event: QkEventType?, detail: String, value: Long) {
        uiHandler.post {
            when (event) {
                QkEventType.CONNECTED -> {
                    connected = true
                    connecting.set(false)
                    connectBtn.isEnabled = true
                    connectBtn.text = "Disconnect"
                    controlBar.visibility = View.GONE
                    surfaceView.requestFocus()
                    val hasMicPerm = checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED
                    nativeCore.startAudio(micEnabled && hasMicPerm)
                }
                QkEventType.DISCONNECTED -> {
                    connected = false
                    connecting.set(false)
                    nativeCore.stopAudio()
                    connectBtn.isEnabled = true
                    connectBtn.text = "Connect"
                    controlBar.visibility = View.VISIBLE
                }
                QkEventType.PEER_VERIFY_TOFU -> {
                    AlertDialog.Builder(this)
                        .setTitle("TOFU Peer Verification")
                        .setMessage("Host fingerprint: $detail")
                        .setPositiveButton("Trust", null)
                        .show()
                }
                QkEventType.ERROR -> {
                    connecting.set(false)
                    connectBtn.isEnabled = true
                    if (!connected) {
                        connectBtn.text = "Connect"
                    }
                    hudText.text = "Error ($sessionId): $detail"
                }
                else -> Unit
            }
        }
    }

    override fun onVideoFrame(sessionId: Int, codec: Int, isKey: Boolean, ptsUs: Long, data: ByteBuffer) {
        decoder.submitAccessUnit(codec, isKey, ptsUs, data)
    }

    override fun onControlPacket(sessionId: Int, channelType: Int, data: ByteArray) {
        // Handled for session control/status sync
    }

    private fun connectFromInput() {
        val parsed = PairingUri.parse(uriInput.text.toString())
        if (parsed == null) {
            hudText.text = "Invalid URI (expected qingkong://pair?... or qk://host:port)"
            return
        }
        if (!connecting.compareAndSet(false, true)) {
            return
        }
        connectBtn.isEnabled = false
        connectBtn.text = "Connecting..."
        hudText.text = "Connecting to ${parsed.host}:${parsed.port}..."

        connectExecutor.execute {
            val sid = nativeCore.connect(parsed)
            runOnUiThread {
                connecting.set(false)
                if (isFinishing || isDestroyed) {
                    return@runOnUiThread
                }
                connectBtn.isEnabled = true
                if (sid <= 0) {
                    connectBtn.text = "Connect"
                    hudText.text = "Connect failed to ${parsed.host}:${parsed.port}"
                }
            }
        }
    }

    private fun toggleMic() {
        if (!micEnabled && checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), REQ_RECORD_AUDIO)
            return
        }
        micEnabled = !micEnabled
        micBtn.text = if (micEnabled) "Mic: ON" else "Mic: OFF"
        nativeCore.setMicEnabled(micEnabled)
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == REQ_RECORD_AUDIO && grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED) {
            micEnabled = true
            micBtn.text = "Mic: ON"
            nativeCore.setMicEnabled(true)
        }
    }

    private fun updateHud() {
        if (!connected) {
            return
        }
        val st = nativeCore.getStats()
        if (st != null) {
            val rttMs = st.rttUs / 1000.0
            val lossPct = st.lossPpm / 10000.0
            hudText.text = String.format(
                "FPS:%d | RTT:%.1fms | Loss:%.2f%% | FEC:%d | NACK:%d | ASRC:%+dppm",
                decoder.fps(),
                rttMs,
                lossPct,
                st.fecRecovered,
                st.nackSent,
                st.asrcPpm
            )
        }
    }

    override fun onDestroy() {
        uiHandler.removeCallbacks(hudRunnable)
        connectExecutor.shutdownNow()
        decoder.release()
        nativeCore.destroy()
        super.onDestroy()
    }
}
