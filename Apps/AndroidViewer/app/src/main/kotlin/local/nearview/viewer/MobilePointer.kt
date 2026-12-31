package local.nearview.viewer

import android.animation.ValueAnimator
import android.os.Handler
import android.os.Looper
import android.view.Choreographer
import android.view.ViewConfiguration
import local.nearview.core.MobileFrame
import local.nearview.core.ViewportMode
import local.nearview.core.followCursor
import local.nearview.core.frameForMode
import local.nearview.core.keyboardFrame
import local.nearview.core.stepPan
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

/** The remote image, marker and inverse projection use the same displayed
 * transform. Only the SurfaceView's compositor transform changes on a pan.
 * Screen and finger coordinates are dp, insets and drawing are physical px. */
internal class MobilePointer(
    private val density: Double,
    private val draw: (Double, Double, Double, Double, Double) -> Unit,
) {
    enum class Mode { INSPECT, TOUCH, TRACKPAD }
    var mode = Mode.INSPECT
        private set
    var preset: ViewportMode? = null
        private set
    var logicalWidth = 0
    var edge = 0.18
        set(value) { field = value.coerceIn(0.0, 0.45) }
    var collapse: () -> Unit = {}
    var toggleKeyboard: () -> Unit = {}
    private val tapIds = IntArray(3)
    private val tapX = FloatArray(3)
    private val tapY = FloatArray(3)
    private var firstDown = 0L
    private var view: MobileViewport? = null
    private var rendered: MobileFrame? = null
    private var imeBase: MobileViewport? = null
    private var inset = 0
    private var focus: Pair<Double, Double>? = null
    private var destination: Pair<Double, Double>? = null
    private var tick: Long? = null
    private var fingers = 0
    private var x = 0.0
    private var y = 0.0
    private var span = 0.0
    private var initialSpan = 0.0
    private var began = 0L
    private var last = 0L
    private var candidate = false
    private var moved = false
    private var pinching = false
    private var dragging = false
    val frames = PointerFrames()
    var paint: (Pair<Double, Double>?) -> Unit = {}
    private var cursor = CursorProjection()
    private var scheduled = false
    private var target: Controls? = null
    private val clock = Choreographer.FrameCallback { now -> display(now) }

    private fun display(now: Long) {
        scheduled = false
        frames.send(now, target)
        val reduced = !ValueAnimator.areAnimatorsEnabled()
        if (cursor.correcting) {
            cursor.step(reduced)
            paintCursor()
            if (mode == Mode.TRACKPAD) follow()
        }
        val current = view
        val goal = destination
        if (goal != null && current != null) {
            val ms = tick?.let { (now - it).coerceAtLeast(0L) / 1e6 } ?: 16.0
            tick = now
            val next = stepPan(current, goal.first, goal.second, ms, density, reduced)
            render(next)
            if (next.panX == goal.first && next.panY == goal.second) stopPan()
        }
        if (frames.pending || cursor.correcting || destination != null) schedule()
    }

    private fun schedule() {
        if (!scheduled) {
            scheduled = true
            Choreographer.getInstance().postFrameCallback(clock)
        }
    }

    private fun paintCursor() {
        val frame = rendered
        paint(if (mode != Mode.TRACKPAD || frame == null) null else cursor.local(
            frame.left * density, frame.top * density, frame.width * density, frame.height * density))
    }

    fun flush(input: Controls?) = frames.send(System.nanoTime(), input, edge = true)

    fun clear() {
        val base = imeBase
        if (scheduled) Choreographer.getInstance().removeFrameCallback(clock)
        scheduled = false
        stopPan()
        cancelTap()
        frames.clear()
        target = null
        cursor = CursorProjection()
        focus = null
        paint(null)
        // A safety cutoff must not leave the image at a keyboard-only pan.
        if (base != null) render(stepPan(base, base.panX, base.panY, 0.0, density, true))
        imeBase = null
        inset = 0
    }

    fun reconcile(sample: SessionEvent.Cursor) {
        val previous = cursor.unit
        cursor.reconcile(sample, frames.pending)
        if (mode == Mode.TRACKPAD) {
            paintCursor()
            if (previous != cursor.unit) follow()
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
        val rotated = old == null || (old.width < old.height) != (w < h)
        val resized = old?.width != w || old.height != h
        val sourceChanged = old?.videoWidth != video.width.toDouble() || old.videoHeight != video.height.toDouble()
        if (!reset && !resized && !sourceChanged) return
        val previousInset = inset
        val unobscured = imeBase ?: old
        cancel(input)
        stopPan()
        imeBase = null
        inset = 0
        if (reset) clear()
        if (reset || rotated) preset = if (w < h) ViewportMode.READABLE else ViewportMode.FIT
        val current = MobileViewport(w, h, video.width.toDouble(), video.height.toDouble(),
            unobscured?.scale ?: 1.0, unobscured?.panX ?: 0.0, unobscured?.panY ?: 0.0)
        view = current
        val selection = preset
        val frame = if (selection != null && (reset || rotated || selection == ViewportMode.ACTUAL)) {
            frameForMode(current, selection, density)
        } else adjustViewport(current, 1.0, 0.0, 0.0, 0.0, 0.0)
        render(frame)
        if (!reset && previousInset > 0) keyboard(previousInset)
    }

    fun select(mode: ViewportMode, input: Controls?) {
        val current = view ?: return
        cancel(input)
        stopPan()
        preset = mode
        render(frameForMode(current, mode, density))
        if (inset > 0) {
            imeBase = view
            updateKeyboard()
        }
    }

    private fun render(frame: MobileFrame) {
        val current = view ?: return
        view = current.copy(scale = frame.scale, panX = frame.panX, panY = frame.panY)
        rendered = frame
        paintCursor()
        draw(frame.scale, density * frame.panX, density * frame.panY, density * frame.width, density * frame.height)
    }

    private fun stopPan() {
        if (inset == 0) imeBase = null
        destination = null
        tick = null
    }

    private fun aim(px: Double, py: Double) {
        val current = view ?: return
        if (current.panX == px && current.panY == py) return stopPan()
        if (!ValueAnimator.areAnimatorsEnabled()) {
            stopPan()
            render(stepPan(current, px, py, 0.0, density, true))
        } else {
            destination = px to py
            schedule()
        }
    }

    private fun follow() {
        val current = view ?: return
        val point = cursor.unit ?: return
        if (inset > 0) return updateKeyboard()
        if (current.scale <= 1.0) return
        val goal = followCursor(current, point.first, point.second, edge)
        aim(goal.panX, goal.panY)
    }

    fun keyboard(pixels: Int) {
        val current = view ?: return
        val next = pixels.coerceAtLeast(0)
        if (next == inset) return
        inset = next
        if (next == 0) {
            // Retain the base through the return animation. A new IME or
            // grant cutoff arriving mid-restoration needs the same origin.
            val base = imeBase ?: return
            aim(base.panX, base.panY)
        } else {
            if (imeBase == null) imeBase = current
            updateKeyboard()
        }
    }

    private fun updateKeyboard() {
        val base = imeBase ?: return
        val point = if (mode == Mode.TRACKPAD) cursor.unit else focus ?: cursor.unit
        val goal = keyboardFrame(base, inset.toDouble(), density, point?.first ?: 0.5, point?.second ?: 0.5)
        aim(goal.panX, goal.panY)
    }

    private fun adjust(factor: Double, dx: Double, dy: Double) {
        val current = view ?: return
        stopPan()
        val frame = adjustViewport(current, factor, x, y, dx, dy)
        if (factor != 1.0) preset = if (frame.scale == 1.0) ViewportMode.FIT else null
        render(frame)
        if (inset > 0) imeBase = view
    }

    private fun point(px: Double, py: Double): Pair<UInt, UInt>? {
        val projected = projectTouch(view ?: return null, px, py) ?: return null
        return (projected.x * 1_000_000).roundToInt().toUInt() to (projected.y * 1_000_000).roundToInt().toUInt()
    }

    private fun direct(input: Controls, point: Pair<UInt, UInt>?, secondary: Boolean) {
        if (point == null || !input.click(point, secondary)) return
        focus = point.first.toDouble() / 1e6 to point.second.toDouble() / 1e6
        if (inset > 0) updateKeyboard()
    }

    fun activate(secondary: Boolean, input: Controls) {
        flush(input)
        val current = view ?: return
        when (mode) {
            Mode.INSPECT -> Unit
            Mode.TOUCH -> direct(input, point(current.width / 2, current.height / 2), secondary)
            Mode.TRACKPAD -> input.relativeClick(secondary)
        }
    }

    fun longPress(input: Controls?) {
        if (mode != Mode.TOUCH || fingers != 1 || moved || pinching || input?.interactive != true) return
        val target = point(x, y) ?: return
        cancel(input)
        direct(input, target, true)
    }

    // A double tap is a local command, including during Interactive. Defer
    // the first click until it cannot be the start of zoom or collapse.
    private data class Tap(
        val time: Long, val x: Double, val y: Double, val count: Int,
        val position: Pair<UInt, UInt>?, val mode: Mode, val input: Controls?, val grant: ULong?,
    )

    private val taps = Handler(Looper.getMainLooper())
    private var pending: Tap? = null
    private val click = Runnable { commitTap() }
    private val timeout = ViewConfiguration.getDoubleTapTimeout().toLong()

    private fun cancelTap() {
        taps.removeCallbacks(click)
        pending = null
    }

    fun commitTap() {
        val tap = pending ?: return
        cancelTap()
        val input = tap.input ?: return
        if (input.grant != tap.grant || !input.interactive || tap.mode != mode) return
        if (mode == Mode.TOUCH) direct(input, tap.position, tap.count == 2)
        else if (mode == Mode.TRACKPAD) input.relativeClick(tap.count == 2)
    }

    private fun tap(time: Long, n: Int, input: Controls?) {
        val current = view ?: return
        val first = pending
        if (first != null && first.count == n && began - first.time in 0L..timeout &&
            hypot(first.x - x, first.y - y) <= 36) {
            cancelTap()
            if (n == 2) collapse()
            else if (current.scale != 1.0) select(ViewportMode.FIT, input)
            else adjust(2.0, 0.0, 0.0)
        } else {
            commitTap()
            pending = Tap(time, x, y, n, point(x, y), mode, input, input?.grant)
            taps.postDelayed(click, timeout)
        }
    }

    private fun finish(input: Controls?) {
        flush(input)
        if (dragging) input?.drag(false)
        dragging = false
        fingers = 0
        moved = false
        pinching = false
        candidate = false
    }

    fun cancel(input: Controls?) {
        cancelTap()
        finish(input)
    }

    // A third contact claims this entire gesture locally. Track each
    // contact by ID, so opposing movement cannot look like a still centroid.
    // Finish on the first lift and ignore every subsequent finger-up.
    private fun threeFingers(e: MotionEvent, input: Controls?) {
        if (moved || dragging || pinching || e.eventTime - firstDown !in 0L..350L) return cancel(input)
        if (e.actionMasked == MotionEvent.ACTION_POINTER_DOWN && fingers == 2) {
            cancelTap()
            fingers = 3
            for (i in tapIds.indices) {
                tapIds[i] = e.getPointerId(i)
                tapX[i] = e.getX(i)
                tapY[i] = e.getY(i)
            }
            return
        }
        if (fingers != 3) return cancel(input)
        for (i in tapIds.indices) {
            val index = e.findPointerIndex(tapIds[i])
            if (index < 0 || !(hypot(e.getX(index) - tapX[i], e.getY(index) - tapY[i]) <= 8 * density)) {
                return cancel(input)
            }
        }
        if (e.actionMasked == MotionEvent.ACTION_POINTER_UP) {
            finish(input)
            if (mode != Mode.INSPECT && input?.interactive == true) toggleKeyboard()
        }
    }

    fun event(e: MotionEvent, input: Controls?) {
        val current = view ?: return
        val n = e.pointerCount
        if (n !in 1..3 || e.actionMasked == MotionEvent.ACTION_CANCEL) return cancel(input)
        if (e.actionMasked != MotionEvent.ACTION_DOWN && fingers == 0) return
        if (n == 3) return threeFingers(e, input)
        if (fingers == 3) return cancel(input)
        val t = e.eventTime
        if (e.actionMasked == MotionEvent.ACTION_DOWN) firstDown = t
        val px = (e.x + e.getX(n - 1)) / (2 * density)
        val py = (e.y + e.getY(n - 1)) / (2 * density)
        val distance = hypot((e.x - e.getX(n - 1)) / density, (e.y - e.getY(n - 1)) / density)
        if (!px.isFinite() || !py.isFinite() || !distance.isFinite()) return cancel(input)
        val dx = px - x
        val dy = py - y
        when (e.actionMasked) {
            MotionEvent.ACTION_DOWN, MotionEvent.ACTION_POINTER_DOWN -> {
                if (dragging || moved) return cancel(input)
                val first = pending
                // The second gesture may finish after the timeout. Hold
                // the first click once its next down falls in the window.
                if (first != null && t - first.time in 0L..timeout) taps.removeCallbacks(click)
                candidate = n == 1 && mode == Mode.TRACKPAD && first?.count == 1 &&
                    t - first.time in 0L..timeout && hypot(dx, dy) <= 28
                fingers = n
                began = t
                initialSpan = distance
            }
            MotionEvent.ACTION_MOVE -> {
                if (n != fingers) return cancel(input)
                if (abs(distance - initialSpan) > 4) pinching = true
                if (!moved && !pinching && hypot(dx, dy) < 3) return
                if (!moved) {
                    commitTap()
                    if (candidate) dragging = input?.drag(true) == true
                }
                moved = true
                when {
                    mode == Mode.INSPECT || (n == 2 && (mode == Mode.TOUCH || pinching || current.scale > 1)) ->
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
                        follow()
                        paintCursor()
                        schedule()
                    }
                }
            }
            MotionEvent.ACTION_POINTER_UP, MotionEvent.ACTION_UP -> {
                val isTap = !moved && fingers == n && t - began in 0L..449L
                finish(input)
                if (isTap) tap(t, n, input) else cancelTap()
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
