package local.nearview.viewer

import android.os.Build
import android.view.MotionEvent
import kotlin.math.hypot
import local.nearview.core.MobilePoint
import local.nearview.core.PadContacts
import local.nearview.core.PadEffect
import local.nearview.core.PadFrame

// Inspect only the existing Trackpad v1 operation tag. The shared recognizer
// owns gesture selection, scale, cadence and the wire format.
private val PadEffect.Send.trackpadTag: Int?
    get() = if (payload.size >= 3 && payload[0].toInt() == 7 && payload[1].toInt() == 1)
        payload[2].toInt() else null

/** Presentation only. Never decode or dispatch host actions here. */
internal class TrackpadCue(val title: String, val tactile: Boolean = false) {
    companion object {
        fun sent(effect: PadEffect.Send, host: HostPlatform): TrackpadCue? {
            val mac = host == HostPlatform.MACOS
            return when (effect.trackpadTag) {
                1 -> TrackpadCue("Scroll")
                2 -> TrackpadCue("Zoom")
                3 -> TrackpadCue("Right-click", true)
                4 -> TrackpadCue("Middle-click", true)
                5 -> if (effect.haptic) TrackpadCue("Drag", true) else null
                6, 10 -> TrackpadCue(if (mac) "Switch Space" else "Switch desktop", true)
                7 -> TrackpadCue("Switch window", true)
                8 -> TrackpadCue(host.swipeUp, true)
                9 -> TrackpadCue(host.swipeDown, true)
                11 -> TrackpadCue("Show desktop", true)
                12 -> TrackpadCue("Notifications", true)
                14 -> TrackpadCue("Search", true)
                else -> null
            }
        }
    }
}

/**
 * Android reports a separate DOWN per finger, possibly with MOVE batches in
 * between. Keep one owner through the first lift. The shared recognizer still
 * owns span vs translation, action mapping, tap timing and momentum.
 */
internal class TrackpadTouch {
    private var ids = 0
    private val startX = FloatArray(32)
    private val startY = FloatArray(32)
    private var landed = 0L
    private var sampled = 0L
    private var moving = false
    private var locked = false
    private var remotePinch = false
    val count get() = ids.countOneBits()
    val active get() = ids != 0
    var confirmed = false

    fun clear() { ids = 0 }

    fun accepts(e: MotionEvent): Boolean {
        if (e.pointerCount !in 1..4 || e.actionIndex >= e.pointerCount ||
            Build.VERSION.SDK_INT >= 33 && e.flags and MotionEvent.FLAG_CANCELED != 0) return false
        var seen = 0
        for (i in 0 until e.pointerCount) {
            val id = e.getPointerId(i)
            if (id !in 0..31 || !e.getX(i).isFinite() || !e.getY(i).isFinite()) return false
            seen = seen or (1 shl id)
        }
        if (seen.countOneBits() != e.pointerCount) return false
        if (e.actionMasked == MotionEvent.ACTION_DOWN) return e.pointerCount == 1
        if (!active || e.eventTime < sampled) return false
        return when (e.actionMasked) {
            MotionEvent.ACTION_POINTER_DOWN ->
                !locked && (seen xor (1 shl e.getPointerId(e.actionIndex))) == ids
            MotionEvent.ACTION_MOVE -> seen == ids
            MotionEvent.ACTION_POINTER_UP -> seen == ids && count > 1
            MotionEvent.ACTION_UP -> seen == ids && count == 1
            else -> false
        }
    }

    fun begin(e: MotionEvent, density: Double): List<MobilePoint> {
        ids = 0
        confirmed = false
        landed = e.eventTime
        sampled = landed
        moving = false
        locked = false
        remotePinch = false
        return List(e.pointerCount) { i ->
            val id = e.getPointerId(i)
            ids = ids or (1 shl id)
            startX[id] = e.getX(i)
            startY[id] = e.getY(i)
            MobilePoint(e.getX(i) / density, e.getY(i) / density)
        }
    }

    fun sample(e: MotionEvent, density: Double, contacts: PadContacts): PadFrame? {
        val previous = sampled
        sampled = e.eventTime
        val lifting = e.actionMasked != MotionEvent.ACTION_MOVE
        // Some drivers deliver the only displacement on POINTER_UP. Resolve
        // a candidate there, but don't inject lift noise into a locked stream.
        if (lifting && moving) return null
        if (!moving && count <= 2) {
            val settling = sampled - landed <= 80
            // Tiny landing jitter must not arm a double-tap drag or start
            // scrolling as a third finger lands. Never delay a decisive move.
            // Opposing four-pixel drifts add up to eight pixels of
            // apparent pinch. Apply the noise floor to each contact.
            val slopDp = when {
                !settling -> 0
                count == 1 -> 4
                lifting -> 0
                else -> 8
            }
            val slop = maxOf(4.0, slopDp * density)
            if ((0 until count).all { i ->
                    val id = e.getPointerId(i)
                    hypot(e.getX(i) - startX[id], e.getY(i) - startY[id]) <= slop
                }) return null
        }
        // Android can extrapolate the current pair past the measured span
        // at a reversal. For a locked remote pinch prefer the last complete
        // historical pair if it is fresh. Never replay a batch as a burst.
        val history = if (remotePinch) e.historySize - 1 else -1
        val time = if (history >= 0) e.getHistoricalEventTime(history) else 0L
        val useHistory = history >= 0 && time > previous && sampled - time in 0L..16L
        val points = List(count) { i ->
            if (useHistory) MobilePoint(e.getHistoricalX(i, history) / density, e.getHistoricalY(i, history) / density)
            else MobilePoint(e.getX(i) / density, e.getY(i) / density)
        }
        val result = contacts.update(points, (if (useHistory) time else sampled) / 1000.0)
        if (!moving && count == 2) {
            remotePinch = result.effects.any { it is PadEffect.Send && it.trackpadTag == 2 }
        }
        if (result.effects.isNotEmpty() || result.needsFrame) {
            moving = true
            // Plain cursor motion can always upgrade. A drag or desktop
            // action already has an owner and must instead finish safely.
            if (count > 1 || result.effects.any { it is PadEffect.Send }) locked = true
        }
        return result
    }
}
