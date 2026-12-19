package local.zhou.qingkong.input

import android.view.InputDevice
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.View
import local.zhou.qingkong.core.NativeCore
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.atomic.AtomicInteger

// Translates Android multi-touch, stylus/pen, external mouse/trackpad, and hardware keyboard events
// into QKTP 0x30 InputEvent binary packets matching clients/windows/src/input_injector.cpp.
class TouchMouseKeyboardHandler(
    private val sendPacket: (ByteArray) -> Unit
) {
    companion object {
        private const val WIRE_VERSION: Byte = 1

        private const val KIND_MOUSE_MOVE: Byte = 1
        private const val KIND_MOUSE_BUTTON: Byte = 2
        private const val KIND_MOUSE_WHEEL: Byte = 3
        private const val KIND_KEY_EVENT: Byte = 5
        private const val KIND_UNICODE_CHAR: Byte = 6
        private const val KIND_TOUCH_POINT: Byte = 7

        private const val PHASE_DOWN: Byte = 0
        private const val PHASE_MOVE: Byte = 1
        private const val PHASE_UP: Byte = 2
        private const val PHASE_CANCEL: Byte = 3
    }

    private val seqGen = AtomicInteger(1)
    private var lastMouseButtons = 0

    fun onTouch(view: View, event: MotionEvent): Boolean {
        val w = view.width.coerceAtLeast(1).toFloat()
        val h = view.height.coerceAtLeast(1).toFloat()

        val isMouse = event.isFromSource(InputDevice.SOURCE_MOUSE) ||
            (event.pointerCount == 1 && event.getToolType(0) == MotionEvent.TOOL_TYPE_MOUSE)

        if (isMouse) {
            return handleMouseTouch(event, w, h)
        }

        val actionMasked = event.actionMasked
        val actionIndex = event.actionIndex

        when (actionMasked) {
            MotionEvent.ACTION_DOWN,
            MotionEvent.ACTION_POINTER_DOWN -> {
                emitTouchPoint(event, actionIndex, PHASE_DOWN, w, h)
            }
            MotionEvent.ACTION_MOVE -> {
                for (i in 0 until event.pointerCount) {
                    emitTouchPoint(event, i, PHASE_MOVE, w, h)
                }
            }
            MotionEvent.ACTION_UP,
            MotionEvent.ACTION_POINTER_UP -> {
                emitTouchPoint(event, actionIndex, PHASE_UP, w, h)
            }
            MotionEvent.ACTION_CANCEL -> {
                for (i in 0 until event.pointerCount) {
                    emitTouchPoint(event, i, PHASE_CANCEL, w, h)
                }
            }
        }
        return true
    }

    fun onGenericMotion(view: View, event: MotionEvent): Boolean {
        val w = view.width.coerceAtLeast(1).toFloat()
        val h = view.height.coerceAtLeast(1).toFloat()
        val nx = (event.x / w).coerceIn(0f, 1f)
        val ny = (event.y / h).coerceIn(0f, 1f)

        return when (event.actionMasked) {
            MotionEvent.ACTION_HOVER_MOVE -> {
                sendMouseMove(nx, ny)
                true
            }
            MotionEvent.ACTION_SCROLL -> {
                val dx = (event.getAxisValue(MotionEvent.AXIS_HSCROLL) * 120f).toInt().coerceIn(-32000, 32000).toShort()
                val dy = (event.getAxisValue(MotionEvent.AXIS_VSCROLL) * 120f).toInt().coerceIn(-32000, 32000).toShort()
                sendMouseWheel(nx, ny, dx, dy)
                true
            }
            else -> false
        }
    }

    fun onKeyEvent(event: KeyEvent): Boolean {
        if (event.action != KeyEvent.ACTION_DOWN && event.action != KeyEvent.ACTION_UP) {
            return false
        }
        val down = (event.action == KeyEvent.ACTION_DOWN)

        if (down && event.unicodeChar != 0 && !event.isCtrlPressed && !event.isAltPressed && !event.isMetaPressed) {
            val ch = event.unicodeChar
            if (ch in 0x20..0xFFFF) {
                sendUnicodeChar(ch, true)
                sendUnicodeChar(ch, false)
                return true
            }
        }

        val vkey = mapAndroidKeyToVirtualKey(event.keyCode)
        if (vkey == 0) return false
        val scan = (event.scanCode and 0xFF)
        var mods = 0
        val extended = isExtendedKey(event.keyCode)
        if (extended) mods = mods or 0x01
        if (event.isShiftPressed) mods = mods or 0x02
        if (event.isCtrlPressed) mods = mods or 0x04
        if (event.isAltPressed) mods = mods or 0x08
        if (event.isMetaPressed || (event.metaState and KeyEvent.META_META_ON) != 0) mods = mods or 0x10

        sendKey(vkey, scan, down, mods, extended)
        return true
    }

    private fun handleMouseTouch(event: MotionEvent, w: Float, h: Float): Boolean {
        val nx = (event.x / w).coerceIn(0f, 1f)
        val ny = (event.y / h).coerceIn(0f, 1f)
        val btns = event.buttonState

        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN,
            MotionEvent.ACTION_BUTTON_PRESS -> {
                val changed = btns xor lastMouseButtons
                emitButtonDiff(nx, ny, changed, btns)
                lastMouseButtons = btns
                if (changed == 0) {
                    sendMouseButton(nx, ny, 0, true)
                }
            }
            MotionEvent.ACTION_MOVE -> {
                sendMouseMove(nx, ny)
            }
            MotionEvent.ACTION_UP,
            MotionEvent.ACTION_BUTTON_RELEASE -> {
                val changed = btns xor lastMouseButtons
                emitButtonDiff(nx, ny, changed, btns)
                lastMouseButtons = btns
                if (changed == 0 && btns == 0) {
                    sendMouseButton(nx, ny, 0, false)
                }
            }
            MotionEvent.ACTION_CANCEL -> {
                if ((lastMouseButtons and MotionEvent.BUTTON_PRIMARY) != 0) sendMouseButton(nx, ny, 0, false)
                if ((lastMouseButtons and MotionEvent.BUTTON_SECONDARY) != 0) sendMouseButton(nx, ny, 1, false)
                if ((lastMouseButtons and MotionEvent.BUTTON_TERTIARY) != 0) sendMouseButton(nx, ny, 2, false)
                lastMouseButtons = 0
            }
        }
        return true
    }

    private fun emitButtonDiff(nx: Float, ny: Float, changed: Int, current: Int) {
        if ((changed and MotionEvent.BUTTON_PRIMARY) != 0) {
            sendMouseButton(nx, ny, 0, (current and MotionEvent.BUTTON_PRIMARY) != 0)
        }
        if ((changed and MotionEvent.BUTTON_SECONDARY) != 0) {
            sendMouseButton(nx, ny, 1, (current and MotionEvent.BUTTON_SECONDARY) != 0)
        }
        if ((changed and MotionEvent.BUTTON_TERTIARY) != 0) {
            sendMouseButton(nx, ny, 2, (current and MotionEvent.BUTTON_TERTIARY) != 0)
        }
    }

    private fun emitTouchPoint(event: MotionEvent, index: Int, phase: Byte, w: Float, h: Float) {
        val pointerId = event.getPointerId(index)
        val nx = (event.getX(index) / w).coerceIn(0f, 1f)
        val ny = (event.getY(index) / h).coerceIn(0f, 1f)
        val tool = event.getToolType(index)
        val isStylus = (tool == MotionEvent.TOOL_TYPE_STYLUS || tool == MotionEvent.TOOL_TYPE_ERASER)
        val pressure = (event.getPressure(index).coerceIn(0f, 1f) * 1000f).toInt().coerceIn(1, 1024)
        val tiltRad = event.getAxisValue(MotionEvent.AXIS_TILT, index)
        val orientRad = event.getOrientation(index)
        val tiltX = (Math.toDegrees(tiltRad * kotlin.math.sin(orientRad.toDouble()))).toInt().coerceIn(-90, 90).toByte()
        val tiltY = (Math.toDegrees(tiltRad * kotlin.math.cos(orientRad.toDouble()))).toInt().coerceIn(-90, 90).toByte()

        val buf = newPacketBuffer(KIND_TOUCH_POINT, 0, 18)
        buf.putInt(pointerId)
        buf.put(phase)
        buf.put(if (isStylus) 1.toByte() else 0.toByte())
        buf.putShort(pressure.toShort())
        buf.putFloat(nx)
        buf.putFloat(ny)
        buf.put(tiltX)
        buf.put(tiltY)
        sendPacket(buf.array())
    }

    private fun sendMouseMove(nx: Float, ny: Float) {
        val buf = newPacketBuffer(KIND_MOUSE_MOVE, 0, 8)
        buf.putFloat(nx)
        buf.putFloat(ny)
        sendPacket(buf.array())
    }

    private fun sendMouseButton(nx: Float, ny: Float, button: Int, down: Boolean) {
        val buf = newPacketBuffer(KIND_MOUSE_BUTTON, 0, 10)
        buf.putFloat(nx)
        buf.putFloat(ny)
        buf.put(button.toByte())
        buf.put(if (down) 1.toByte() else 0.toByte())
        sendPacket(buf.array())
    }

    private fun sendMouseWheel(nx: Float, ny: Float, dx: Short, dy: Short) {
        val buf = newPacketBuffer(KIND_MOUSE_WHEEL, 0, 12)
        buf.putFloat(nx)
        buf.putFloat(ny)
        buf.putShort(dx)
        buf.putShort(dy)
        sendPacket(buf.array())
    }

    private fun sendKey(vkey: Int, scan: Int, down: Boolean, mods: Int, extended: Boolean) {
        val flags: Short = if (extended) 0x0001 else 0x0000
        val buf = newPacketBuffer(KIND_KEY_EVENT, flags, 5)
        buf.putShort(vkey.toShort())
        buf.put(scan.toByte())
        buf.put(if (down) 1.toByte() else 0.toByte())
        buf.put(mods.toByte())
        sendPacket(buf.array())
    }

    private fun sendUnicodeChar(utf16: Int, down: Boolean) {
        val buf = newPacketBuffer(KIND_UNICODE_CHAR, 0, 3)
        buf.putShort(utf16.toShort())
        buf.put(if (down) 1.toByte() else 0.toByte())
        sendPacket(buf.array())
    }

    private fun newPacketBuffer(kind: Byte, flags: Short, payloadBytes: Int): ByteBuffer {
        val buf = ByteBuffer.allocate(8 + payloadBytes).order(ByteOrder.BIG_ENDIAN)
        buf.put(WIRE_VERSION)
        buf.put(kind)
        buf.putShort(flags)
        buf.putInt(seqGen.getAndIncrement())
        return buf
    }

    private fun mapAndroidKeyToVirtualKey(keyCode: Int): Int = when (keyCode) {
        KeyEvent.KEYCODE_ENTER, KeyEvent.KEYCODE_NUMPAD_ENTER -> 0x0D
        KeyEvent.KEYCODE_ESCAPE -> 0x1B
        KeyEvent.KEYCODE_DEL -> 0x08
        KeyEvent.KEYCODE_FORWARD_DEL -> 0x2E
        KeyEvent.KEYCODE_TAB -> 0x09
        KeyEvent.KEYCODE_SPACE -> 0x20
        KeyEvent.KEYCODE_DPAD_LEFT -> 0x25
        KeyEvent.KEYCODE_DPAD_UP -> 0x26
        KeyEvent.KEYCODE_DPAD_RIGHT -> 0x27
        KeyEvent.KEYCODE_DPAD_DOWN -> 0x28
        KeyEvent.KEYCODE_MOVE_HOME -> 0x24
        KeyEvent.KEYCODE_MOVE_END -> 0x23
        KeyEvent.KEYCODE_PAGE_UP -> 0x21
        KeyEvent.KEYCODE_PAGE_DOWN -> 0x22
        KeyEvent.KEYCODE_SHIFT_LEFT, KeyEvent.KEYCODE_SHIFT_RIGHT -> 0x10
        KeyEvent.KEYCODE_CTRL_LEFT, KeyEvent.KEYCODE_CTRL_RIGHT -> 0x11
        KeyEvent.KEYCODE_ALT_LEFT, KeyEvent.KEYCODE_ALT_RIGHT -> 0x12
        KeyEvent.KEYCODE_META_LEFT -> 0x5B
        KeyEvent.KEYCODE_META_RIGHT -> 0x5C
        in KeyEvent.KEYCODE_A..KeyEvent.KEYCODE_Z -> 0x41 + (keyCode - KeyEvent.KEYCODE_A)
        in KeyEvent.KEYCODE_0..KeyEvent.KEYCODE_9 -> 0x30 + (keyCode - KeyEvent.KEYCODE_0)
        in KeyEvent.KEYCODE_F1..KeyEvent.KEYCODE_F12 -> 0x70 + (keyCode - KeyEvent.KEYCODE_F1)
        else -> 0
    }

    private fun isExtendedKey(keyCode: Int): Boolean = when (keyCode) {
        KeyEvent.KEYCODE_META_LEFT,
        KeyEvent.KEYCODE_META_RIGHT,
        KeyEvent.KEYCODE_FORWARD_DEL,
        KeyEvent.KEYCODE_MOVE_HOME,
        KeyEvent.KEYCODE_MOVE_END,
        KeyEvent.KEYCODE_PAGE_UP,
        KeyEvent.KEYCODE_PAGE_DOWN,
        KeyEvent.KEYCODE_DPAD_LEFT,
        KeyEvent.KEYCODE_DPAD_UP,
        KeyEvent.KEYCODE_DPAD_RIGHT,
        KeyEvent.KEYCODE_DPAD_DOWN -> true
        else -> false
    }
}
