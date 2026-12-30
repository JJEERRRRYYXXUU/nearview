package local.nearview.viewer

import android.view.Choreographer
import android.view.KeyEvent
import local.nearview.core.SessionEvent
import android.view.MotionEvent
import local.nearview.core.MobileViewport
import local.nearview.core.adjustViewport
import local.nearview.core.projectTouch
import local.nearview.core.trackpadDelta
import kotlin.math.abs
import kotlin.math.hypot
import kotlin.math.roundToInt

// Android key codes are independent of the keyboard's character layout.
// Only forward the USB usages accepted by the shared input ledger.
internal fun usbKey(code: Int): Int? = when (code) {
    in KeyEvent.KEYCODE_A..KeyEvent.KEYCODE_Z -> 4 + code - KeyEvent.KEYCODE_A
    in KeyEvent.KEYCODE_1..KeyEvent.KEYCODE_9 -> 30 + code - KeyEvent.KEYCODE_1
    KeyEvent.KEYCODE_0 -> 39
    KeyEvent.KEYCODE_ENTER -> 40
    KeyEvent.KEYCODE_ESCAPE -> 41
    KeyEvent.KEYCODE_DEL -> 42
    KeyEvent.KEYCODE_TAB -> 43
    KeyEvent.KEYCODE_SPACE -> 44
    KeyEvent.KEYCODE_MINUS -> 45
    KeyEvent.KEYCODE_EQUALS -> 46
    KeyEvent.KEYCODE_LEFT_BRACKET -> 47
    KeyEvent.KEYCODE_RIGHT_BRACKET -> 48
    KeyEvent.KEYCODE_BACKSLASH -> 49
    KeyEvent.KEYCODE_SEMICOLON -> 51
    KeyEvent.KEYCODE_APOSTROPHE -> 52
    KeyEvent.KEYCODE_GRAVE -> 53
    KeyEvent.KEYCODE_COMMA -> 54
    KeyEvent.KEYCODE_PERIOD -> 55
    KeyEvent.KEYCODE_SLASH -> 56
    in KeyEvent.KEYCODE_F1..KeyEvent.KEYCODE_F12 -> 58 + code - KeyEvent.KEYCODE_F1
    KeyEvent.KEYCODE_INSERT -> 73
    KeyEvent.KEYCODE_MOVE_HOME -> 74
    KeyEvent.KEYCODE_PAGE_UP -> 75
    KeyEvent.KEYCODE_FORWARD_DEL -> 76
    KeyEvent.KEYCODE_MOVE_END -> 77
    KeyEvent.KEYCODE_PAGE_DOWN -> 78
    KeyEvent.KEYCODE_DPAD_RIGHT -> 79
    KeyEvent.KEYCODE_DPAD_LEFT -> 80
    KeyEvent.KEYCODE_DPAD_DOWN -> 81
    KeyEvent.KEYCODE_DPAD_UP -> 82
    KeyEvent.KEYCODE_CTRL_LEFT -> 224
    KeyEvent.KEYCODE_SHIFT_LEFT -> 225
    KeyEvent.KEYCODE_ALT_LEFT -> 226
    KeyEvent.KEYCODE_META_LEFT -> 227
    KeyEvent.KEYCODE_CTRL_RIGHT -> 228
    KeyEvent.KEYCODE_SHIFT_RIGHT -> 229
    KeyEvent.KEYCODE_ALT_RIGHT -> 230
    KeyEvent.KEYCODE_META_RIGHT -> 231
    else -> null
}

/** All distances here are dp. The shared core owns both the drawing
 * rectangle and its inverse. Only the secure SurfaceView is transformed. */
internal class MobilePointer(
    private val density: Double,
    private val draw: (Double, Double, Double, Double, Double) -> Unit,
) {
    enum class Mode { INSPECT, TOUCH, TRACKPAD }
    var mode = Mode.INSPECT
        private set
    var logicalWidth = 0
    private var view: MobileViewport? = null
    private var fingers = 0
    private var x = 0.0
    private var y = 0.0
    private var span = 0.0
    private var initialSpan = 0.0
    private var began = 0L
    private var last = 0L
    private var tapTime: Long? = null
    private var candidate = false
    private var moved = false
    private var pinching = false
    private var dragging = false
    val frames = PointerFrames()
    var paint: (Pair<Double, Double>?) -> Unit = {}
    private var cursor = CursorProjection()
    private var box: ((CursorProjection) -> Pair<Double, Double>?)? = null
    private var scheduled = false
    private var target: Controls? = null
    private val clock = Choreographer.FrameCallback { now -> display(now) }
    private fun display(now: Long) {
        scheduled = false
        frames.send(now, target)
        if (cursor.correcting) {
            cursor.step(!android.animation.ValueAnimator.areAnimatorsEnabled())
            paintCursor()
        }
        if (frames.pending || cursor.correcting) schedule()
    }
    private fun schedule() {
        if (!scheduled) {
            scheduled = true
            Choreographer.getInstance().postFrameCallback(clock)
        }
    }
    private fun paintCursor() {
        paint(if (mode == Mode.TRACKPAD) box?.invoke(cursor) else null)
    }
    fun flush(input: Controls?) = frames.send(System.nanoTime(), input, edge = true)
    fun clear() {
        if (scheduled) Choreographer.getInstance().removeFrameCallback(clock)
        scheduled = false
        frames.clear()
        target = null
        cursor = CursorProjection()
        paint(null)
    }
    fun reconcile(sample: SessionEvent.Cursor) {
        cursor.reconcile(sample, frames.pending)
        if (mode == Mode.TRACKPAD) {
            paintCursor()
            if (cursor.correcting) schedule()
        }
    }

    fun mode(value: Mode, input: Controls?) {
        if (mode != value) cancel(input)
        mode = value
        if (mode == Mode.INSPECT) clear() else paintCursor()
    }

    fun layout(width: Int, height: Int, video: Dimensions, reset: Boolean, input: Controls?) {
        if (width < density || height < density) return
        val old = view
        val w = width / density
        val h = height / density
        val resized = old?.width != w || old.height != h
        if (reset) clear()
        if (reset || resized) cancel(input)
        view = MobileViewport(w, h, video.width.toDouble(), video.height.toDouble(),
            if (reset) 1.0 else old?.scale ?: 1.0,
            if (reset || resized) 0.0 else old?.panX ?: 0.0,
            if (reset || resized) 0.0 else old?.panY ?: 0.0)
        adjust(1.0, 0.0, 0.0)
    }

    private fun adjust(factor: Double, dx: Double, dy: Double) {
        val current = view ?: return
        val frame = adjustViewport(current, factor, x, y, dx, dy)
        view = current.copy(scale = frame.scale, panX = frame.panX, panY = frame.panY)
        box = { it.local(frame.left * density, frame.top * density, frame.width * density, frame.height * density) }
        paintCursor()
        draw(frame.scale, density * frame.panX, density * frame.panY, density * frame.width, density * frame.height)
    }

    fun zoom(factor: Double, input: Controls?) {
        val current = view ?: return
        cancel(input)
        x = current.width / 2
        y = current.height / 2
        adjust(factor, 0.0, 0.0)
    }

    private fun point(px: Double, py: Double): Pair<UInt, UInt>? {
        val projected = projectTouch(view ?: return null, px, py) ?: return null
        return (projected.x * 1_000_000).roundToInt().toUInt() to (projected.y * 1_000_000).roundToInt().toUInt()
    }

    fun activate(secondary: Boolean, input: Controls) {
        flush(input)
        val current = view ?: return
        when (mode) {
            Mode.INSPECT -> Unit
            Mode.TOUCH -> input.click(point(current.width / 2, current.height / 2), secondary)
            Mode.TRACKPAD -> input.relativeClick(secondary)
        }
    }

    // Retain Android's Touch-mode hold gesture without interpreting a
    // stationary finger during a pinch or a cancelled tap as a click.
    fun longPress(input: Controls?) {
        if (mode != Mode.TOUCH || fingers != 1 || moved || pinching || input?.interactive != true) return
        val target = point(x, y) ?: return
        cancel(input)
        input.click(target, true)
    }

    fun cancel(input: Controls?) {
        flush(input)
        if (dragging) input?.drag(false)
        dragging = false
        fingers = 0
        moved = false
        pinching = false
        candidate = false
        tapTime = null
    }

    fun event(e: MotionEvent, input: Controls?) {
        val current = view ?: return
        val n = e.pointerCount
        if (n !in 1..2 || e.actionMasked == MotionEvent.ACTION_CANCEL) return cancel(input)
        if (e.actionMasked != MotionEvent.ACTION_DOWN && fingers == 0) return
        val t = e.eventTime
        val px = (e.x + e.getX(n - 1)) / (2 * density)
        val py = (e.y + e.getY(n - 1)) / (2 * density)
        val distance = hypot((e.x - e.getX(n - 1)) / density, (e.y - e.getY(n - 1)) / density)
        if (!px.isFinite() || !py.isFinite() || !distance.isFinite()) return cancel(input)
        val dx = px - x
        val dy = py - y
        when (e.actionMasked) {
            MotionEvent.ACTION_DOWN, MotionEvent.ACTION_POINTER_DOWN -> {
                if (dragging || moved) return cancel(input)
                candidate = n == 1 && mode == Mode.TRACKPAD && tapTime?.let { t - it in 0L..320L } == true &&
                    hypot(dx, dy) <= 28
                tapTime = null
                fingers = n
                began = t
                initialSpan = distance
            }
            MotionEvent.ACTION_MOVE -> {
                if (n != fingers) return cancel(input)
                if (abs(distance - initialSpan) > 4) pinching = true
                if (!moved && !pinching && hypot(dx, dy) < 3) return
                if (!moved && candidate) dragging = input?.drag(true) == true
                moved = true
                when {
                    mode == Mode.INSPECT || (n == 2 && (mode == Mode.TOUCH || pinching)) ->
                        adjust(if (pinching && distance > 0 && span > 0) distance / span else 1.0, dx, dy)
                    n == 2 -> {
                        flush(input)
                        input?.move(dx, dy, true)
                    }
                    mode == Mode.TOUCH -> point(px, py)?.let {
                        target = input
                        frames.position(it)
                        schedule()
                    }
                    else -> {
                        val width = if (logicalWidth > 0) logicalWidth.toDouble() else current.videoWidth
                        val delta = trackpadDelta(current, dx, dy, (t - last).coerceAtLeast(1).toDouble(), 1.0, width)
                        target = input
                        frames.move(delta.x, delta.y)
                        cursor.move(delta.x, delta.y, width, width * current.videoHeight / current.videoWidth)
                        paintCursor()
                        schedule()
                    }
                }
            }
            MotionEvent.ACTION_POINTER_UP, MotionEvent.ACTION_UP -> {
                val tap = !moved && fingers == n && t - began in 0L..449L && mode != Mode.INSPECT
                cancel(input)
                if (tap) {
                    if (mode == Mode.TOUCH) point(x, y)?.let { input?.click(it, n == 2) }
                    else input?.relativeClick(n == 2)
                    if (n == 1) tapTime = t
                }
                return // Any remaining finger must lift before a new gesture.
            }
            else -> return
        }
        x = px
        y = py
        last = t
        span = distance
    }
}
