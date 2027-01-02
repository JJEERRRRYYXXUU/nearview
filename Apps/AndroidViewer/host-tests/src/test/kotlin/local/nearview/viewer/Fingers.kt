package local.nearview.viewer

import android.view.InputDevice
import android.view.MotionEvent

/** A physical contact stream. A lift still carries the departing pointer and its last position. */
internal class Fingers(private val send: (MotionEvent) -> Unit) {
    private data class Finger(val id: Int, var x: Float, var y: Float)
    private val active = mutableListOf<Finger>()
    private val ids = listOf(9, 3, 21, 0, 18)
    private var time = android.os.SystemClock.uptimeMillis() + 1000
    private var start = time

    private fun emit(action: Int, after: Long, index: Int = 0, flags: Int = 0) {
        time += after
        if (action == MotionEvent.ACTION_DOWN) start = time
        val properties = active.map { contact ->
            MotionEvent.PointerProperties().apply { id = contact.id; toolType = MotionEvent.TOOL_TYPE_FINGER }
        }.toTypedArray()
        val coords = active.map { contact ->
            MotionEvent.PointerCoords().apply { x = contact.x; y = contact.y; pressure = 1f }
        }.toTypedArray()
        val event = MotionEvent.obtain(start, time, action or (index shl MotionEvent.ACTION_POINTER_INDEX_SHIFT),
            active.size, properties, coords, 0, 0, 1f, 1f, 0, 0, InputDevice.SOURCE_TOUCHSCREEN, flags)
        try { send(event) } finally { event.recycle() }
    }

    fun down(x: Int, y: Int, after: Long = 400) {
        val id = ids.first { id -> active.none { it.id == id } }
        active += Finger(id, x.toFloat(), y.toFloat())
        emit(if (active.size == 1) MotionEvent.ACTION_DOWN else MotionEvent.ACTION_POINTER_DOWN,
            after, active.lastIndex)
    }

    fun move(x: Int = 0, y: Int = 0, spread: Int = 0, after: Long = 16, send: Boolean = true) {
        active.forEachIndexed { i, contact ->
            contact.x += x + (i - active.lastIndex * .5f) * spread
            contact.y += y
        }
        if (send) emit(MotionEvent.ACTION_MOVE, after)
    }

    fun land(count: Int, firstGap: Long = 35, nextGap: Long = 30, drift: Int = 4) {
        down(88, 240)
        for (i in 1 until count) {
            move(x = drift, after = 10)
            down(88 + i * 55, 240, (if (i == 1) firstGap else nextGap) - 10)
        }
    }

    fun reorder() = active.reverse()

    fun lift(index: Int = 0, flags: Int = 0, after: Long = 25) {
        emit(if (active.size == 1) MotionEvent.ACTION_UP else MotionEvent.ACTION_POINTER_UP, after, index, flags)
        active.removeAt(index)
    }

    fun finish() {
        while (active.isNotEmpty()) lift()
    }

    fun cancel() {
        emit(MotionEvent.ACTION_CANCEL, 8)
        active.clear()
    }
}
