package local.nearview.viewer

import android.view.KeyEvent
import android.view.MotionEvent
import java.io.File
import java.lang.reflect.Proxy
import local.nearview.core.*
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], manifest = Config.NONE)
class MobileInputTest {
    @Test fun swiftAndRustMobileVectorsRunThroughJna() {
        val vectors = JSONObject(File(checkNotNull(System.getProperty("nearview.vectors"))).readText())
        val frames = vectors.getJSONArray("frames")
        fun body(kind: Int): ByteArray = (0 until frames.length()).map { frames.getJSONObject(it) }
            .single { it.getInt("kind") == kind }.getString("body").chunked(2).map { it.toInt(16).toByte() }.toByteArray()
        val displays = displayInventory(body(32))
        assertEquals(listOf("Display 1 (Built-in)", "Display 2"), displays.map { it.label })
        assertTrue(displays.first().isActive && displays.first().isPrimary && displays.first().isBuiltIn)
        assertEquals(2.0, displays.first().scaleFactor, 0.0)
        assertArrayEquals(body(33), selectDisplayPayload(displays.last().displayId))
        val switched = displaySwitched(body(34))
        assertEquals(displays.last().displayId, switched.displayId)
        assertEquals(1920, switched.width.toInt())
        assertThrows(ViewerException::class.java) { displayInventory(body(32).dropLast(1).toByteArray()) }
        val cases = vectors.getJSONArray("viewport")
        for (i in 0 until cases.length()) {
            val v = cases.getJSONObject(i)
            fun item(key: String, index: Int) = v.getJSONArray(key).getDouble(index)
            val base = MobileViewport(item("screen", 0), item("screen", 1), item("video", 0), item("video", 1),
                1.0, 0.0, 0.0)
            val frame = adjustViewport(base, v.getDouble("scale"), base.width / 2, base.height / 2,
                item("pan", 0), item("pan", 1))
            listOf(frame.left, frame.top, frame.width, frame.height).forEachIndexed { j, x ->
                assertEquals(item("rect", j), x, 1e-9)
            }
            val view = base.copy(scale = frame.scale, panX = frame.panX, panY = frame.panY)
            val point = checkNotNull(projectTouch(view, item("point", 0), item("point", 1)))
            assertEquals(item("unit", 0), point.x, 1e-9)
            assertEquals(item("unit", 1), point.y, 1e-9)
            val d = trackpadDelta(view, item("delta", 0), item("delta", 1), v.getDouble("elapsed"),
                v.getDouble("sensitivity"), v.getDouble("logicalWidth"))
            assertEquals(item("result", 0), d.x, 1e-9)
            assertEquals(item("result", 1), d.y, 1e-9)
        }
        MobileLedger().use { l ->
            val keys = listOf(KeyEvent.KEYCODE_META_LEFT, KeyEvent.KEYCODE_CTRL_RIGHT, KeyEvent.KEYCODE_ALT_LEFT,
                KeyEvent.KEYCODE_SHIFT_RIGHT, KeyEvent.KEYCODE_ESCAPE, KeyEvent.KEYCODE_TAB, KeyEvent.KEYCODE_DPAD_LEFT,
                KeyEvent.KEYCODE_F12).map { checkNotNull(usbKey(it)) } + listOf(-1)
            assertEquals(listOf(227, 228, 226, 229, 41, 43, 80, 69, -1), keys)
            keys.forEach { assertTrue(l.transition(it, true)); assertFalse(l.transition(it, true)) }
            assertEquals(keys.reversed(), l.releaseAll())
            assertTrue(l.releaseAll().isEmpty())
        }
    }

    @Test fun touchProjectionTrackpadDragScrollAndCancellation() {
        val calls = mutableListOf<Pair<String, List<Any?>>>()
        val wire = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SessionInterface::class.java)) { _, method, args ->
            calls += method.name.substringBefore('-') to args.orEmpty().toList()
            null
        } as SessionInterface
        val input = Controls(wire)
        var scale = 0.0
        val pointer = MobilePointer(2.0) { z, _, _, _, _ -> scale = z }
        val size = Dimensions(1600, 900)
        pointer.layout(800, 800, size, true, input)
        fun send(time: Long, action: Int, vararg points: Pair<Int, Int>) {
            val ids = Array(points.size) { MotionEvent.PointerProperties().apply { id = it } }
            val coords = Array(points.size) {
                MotionEvent.PointerCoords().apply { x = 2f * points[it].first; y = 2f * points[it].second }
            }
            val event = MotionEvent.obtain(0L, time, action, points.size, ids, coords,
                0, 0, 1f, 1f, 0, 0, android.view.InputDevice.SOURCE_TOUCHSCREEN, 0)
            try { pointer.event(event, input) } finally { event.recycle() }
        }
        fun tap(t: Long, x: Int, y: Int) {
            send(t, MotionEvent.ACTION_DOWN, x to y)
            send(t + 17, MotionEvent.ACTION_UP, x to y)
        }
        val add = MotionEvent.ACTION_POINTER_DOWN or (1 shl MotionEvent.ACTION_POINTER_INDEX_SHIFT)
        val remove = MotionEvent.ACTION_POINTER_UP or (1 shl MotionEvent.ACTION_POINTER_INDEX_SHIFT)
        tap(0, 200, 200)
        send(20, 0, 150 to 200)
        send(21, add, 150 to 200, 250 to 200)
        send(41, 2, 100 to 200, 300 to 200)
        send(61, remove, 100 to 200, 300 to 200)
        send(62, 1, 100 to 200)
        assertEquals(2.0, scale, 0.0)
        assertTrue(calls.isEmpty())
        input.reflect(7u, emptyList())
        pointer.mode(MobilePointer.Mode.TOUCH, input)
        tap(100, 300, 200)
        pointer.commitTap()
        assertEquals("click", calls.single().first)
        assertEquals(625000, calls.single().second[1])
        pointer.layout(800, 800, size, true, input)
        tap(150, 300, 10)
        assertEquals(1, calls.size)
        send(160, 0, 200 to 200)
        pointer.longPress(input)
        send(165, 1, 200 to 200)
        assertEquals(2, calls.size)
        assertEquals(true, calls.last().second.last())
        send(170, 0, 200 to 200)
        send(175, 3, 200 to 200)
        pointer.longPress(input)
        assertEquals(2, calls.size)
        assertEquals(1.0, scale, 0.0)
        calls.clear()
        pointer.mode(MobilePointer.Mode.TRACKPAD, input)
        tap(300, 200, 200)
        send(371, 0, 200 to 200)
        send(389, 2, 207 to 205)
        send(390, 3, 207 to 205)
        assertEquals(listOf("pointerClick", "pointerButton", "pointerDelta", "pointerButton"), calls.map { it.first })
        assertEquals(true, calls[1].second.last())
        assertEquals(false, calls[3].second.last())
        calls.clear()
        send(400, 0, 100 to 200)
        send(410, add, 100 to 200, 300 to 200)
        send(420, remove, 100 to 200, 300 to 200)
        send(430, 1, 100 to 200)
        pointer.commitTap()
        assertEquals(true, calls.single().second.last())
        send(500, 0, 100 to 200)
        send(510, add, 100 to 200, 300 to 200)
        send(520, 2, 112 to 195, 312 to 195)
        send(530, remove, 112 to 195, 312 to 195)
        send(540, 1, 112 to 195)
        assertEquals("pointerDelta", calls[1].first)
        assertEquals(listOf(12.0, -5.0, true), calls[1].second.drop(1))
        assertEquals(2, calls.size)
    }

    @Test fun threeFingerTapIsLocalAndMovementCancellationOrMissingGrantCannotInvokeIt() {
        val calls = mutableListOf<String>()
        val wire = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SessionInterface::class.java)) { _, method, _ ->
            calls += method.name
            null
        } as SessionInterface
        val input = Controls(wire)
        val pointer = MobilePointer(2.0) { _, _, _, _, _ -> }
        pointer.layout(800, 1600, Dimensions(1600, 900), true, input)
        var changes = 0
        pointer.toggleKeyboard = { changes++ }
        fun touch(time: Long, action: Int, n: Int, shift: Int = 0) {
            val ids = Array(n) { MotionEvent.PointerProperties().apply { id = it } }
            val coords = Array(n) { MotionEvent.PointerCoords().apply {
                x = 270f + 100 * it + (it - 1) * shift
                y = 760f
            } }
            val value = MotionEvent.obtain(0L, time, action, n, ids, coords, 0, 0, 1f, 1f, 0, 0,
                android.view.InputDevice.SOURCE_TOUCHSCREEN, 0)
            try { pointer.event(value, input) } finally { value.recycle() }
        }
        fun gesture(shift: Int = 0, delay: Long = 60, cancel: Boolean = false) {
            touch(0, MotionEvent.ACTION_DOWN, 1)
            touch(15, MotionEvent.ACTION_POINTER_DOWN or (1 shl MotionEvent.ACTION_POINTER_INDEX_SHIFT), 2)
            touch(32, MotionEvent.ACTION_POINTER_DOWN or (2 shl MotionEvent.ACTION_POINTER_INDEX_SHIFT), 3)
            touch(41, if (cancel) MotionEvent.ACTION_CANCEL else MotionEvent.ACTION_MOVE, 3, shift)
            touch(delay, MotionEvent.ACTION_POINTER_UP or (2 shl MotionEvent.ACTION_POINTER_INDEX_SHIFT), 3)
            touch(delay + 12, MotionEvent.ACTION_POINTER_UP or (1 shl MotionEvent.ACTION_POINTER_INDEX_SHIFT), 2)
            touch(delay + 22, MotionEvent.ACTION_UP, 1)
            pointer.commitTap()
        }
        gesture()
        assertEquals(0, changes)
        input.reflect(17u, emptyList())
        for (mode in listOf(MobilePointer.Mode.TRACKPAD, MobilePointer.Mode.TOUCH)) {
            pointer.mode(mode, input)
            val before = changes
            gesture(shift = 24)
            gesture(delay = 440)
            gesture(cancel = true)
            assertEquals(before, changes)
            gesture(shift = 5)
            assertEquals(before + 1, changes)
        }
        assertTrue("A local gesture reached the remote", calls.isEmpty())
    }

    @Test fun portraitDefaultsLandscapeResetInsetsAndEdgeRetargetingShareProjection() {
        var visible = DoubleArray(5)
        val pointer = MobilePointer(3.0) { scale, x, y, w, h -> visible = doubleArrayOf(scale, x, y, w, h) }
        val video = Dimensions(2476, 1600)
        pointer.layout(1170, 2532, video, true, null)
        assertEquals(ViewportMode.READABLE, pointer.preset)
        assertEquals(2.0, visible[0], 1e-9)
        assertEquals(2340.0, visible[3], 1e-8)
        pointer.select(ViewportMode.ACTUAL, null)
        assertEquals(2476.0, visible[3], 1e-7)
        assertEquals(1600.0, visible[4], 1e-7)
        pointer.mode(MobilePointer.Mode.TRACKPAD, null)
        pointer.reconcile(SessionEvent.Cursor(986000u, 800000u, 1238u, 800u, 1u))
        fun settle() = org.robolectric.Shadows.shadowOf(android.os.Looper.getMainLooper())
            .idleFor(java.time.Duration.ofMillis(620))
        settle()
        assertEquals((1170 - 2476) / 2.0, visible[1], 0.01)
        assertFalse(CursorProjection().apply {
            repeat(2) { reconcile(SessionEvent.Cursor(986000u, 800000u, 1238u, 800u, 1u), false) }
        }.correcting)
        val base = visible.copyOf()
        pointer.keyboard(1200)
        settle()
        assertTrue(visible[2] < base[2])
        val shifted = visible.copyOf()
        pointer.keyboard(1300)
        pointer.keyboard(1200)
        settle()
        assertArrayEquals(shifted, visible, 1e-6)
        pointer.keyboard(0)
        settle()
        assertArrayEquals(base, visible, 1e-6)
        pointer.keyboard(1300)
        settle()
        pointer.keyboard(0)
        org.robolectric.Shadows.shadowOf(android.os.Looper.getMainLooper()).idleFor(java.time.Duration.ofMillis(48))
        pointer.keyboard(950)
        org.robolectric.Shadows.shadowOf(android.os.Looper.getMainLooper()).idleFor(java.time.Duration.ofMillis(32))
        pointer.keyboard(0)
        settle()
        assertArrayEquals("Rapid re-open changed the rest offset", base, visible, 1e-6)
        pointer.keyboard(1300)
        settle()
        pointer.keyboard(0)
        pointer.clear()
        settle()
        assertArrayEquals("Revocation interrupted keyboard restoration", base, visible, 1e-6)
        pointer.layout(2532, 1170, video, false, null)
        assertEquals(ViewportMode.FIT, pointer.preset)
        assertEquals(1.0, visible[0], 0.0)
        assertEquals(1170.0, visible[4], 1e-7)
    }

    @Test fun displayTicksConvergeOnceAndDisabledAnimationsSnapImmediately() {
        val previous = android.animation.ValueAnimator.getDurationScale()
        val offsets = mutableListOf<Double>()
        val pointer = MobilePointer(1.0) { _, _, y, _, _ -> offsets += y }
        val looper = org.robolectric.Shadows.shadowOf(android.os.Looper.getMainLooper())
        try {
            android.animation.ValueAnimator.setDurationScale(1f)
            pointer.layout(390, 844, Dimensions(2476, 1600), true, null)
            val origin = offsets.single()
            pointer.keyboard(350)
            looper.idleFor(java.time.Duration.ofMillis(640))
            assertTrue("Expected an intermediate offset", offsets.size > 2)
            val frames = offsets.size
            val target = offsets.last()
            assertTrue(target < origin)
            assertTrue(offsets.zipWithNext().all { (a, b) -> b <= a })
            looper.idleFor(java.time.Duration.ofMillis(160))
            assertEquals("No idle render work after convergence", frames, offsets.size)
            android.animation.ValueAnimator.setDurationScale(0f)
            pointer.keyboard(0)
            assertEquals(origin, offsets.last(), 1e-9)
            pointer.keyboard(350)
            assertEquals(target, offsets.last(), 1e-9)
            looper.idleFor(java.time.Duration.ofMillis(160))
            assertEquals("One render per reduced-motion update", frames + 2, offsets.size)
        } finally {
            pointer.clear()
            android.animation.ValueAnimator.setDurationScale(previous)
        }
    }

    @Test fun doubleTapsAreLocalAndExpiredTapsCannotCrossGrants() {
        val calls = mutableListOf<String>()
        val wire = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SessionInterface::class.java)) { _, method, _ ->
            calls += method.name
            null
        } as SessionInterface
        val input = Controls(wire).apply { reflect(12uL, emptyList()) }
        var collapsed = false
        var scale = 0.0
        val pointer = MobilePointer(1.0) { z, _, _, _, _ -> scale = z }
        pointer.collapse = { collapsed = !collapsed }
        pointer.layout(390, 820, Dimensions(2476, 1600), true, input)
        pointer.mode(MobilePointer.Mode.TOUCH, input)
        fun send(t: Long, action: Int, count: Int) {
            val ids = Array(count) { id -> MotionEvent.PointerProperties().apply { this.id = id } }
            val coords = Array(count) { i -> MotionEvent.PointerCoords().apply { x = 130f + i * 90; y = 410f } }
            val event = MotionEvent.obtain(0L, t, action, count, ids, coords, 0, 0, 1f, 1f, 0, 0,
                android.view.InputDevice.SOURCE_TOUCHSCREEN, 0)
            try { pointer.event(event, input) } finally { event.recycle() }
        }
        fun tap(t: Long, count: Int) {
            send(t, MotionEvent.ACTION_DOWN, 1)
            if (count == 2) {
                send(t + 8, MotionEvent.ACTION_POINTER_DOWN or 256, 2)
                send(t + 18, MotionEvent.ACTION_POINTER_UP or 256, 2)
            }
            send(t + 25, MotionEvent.ACTION_UP, 1)
        }
        tap(0, 1)
        tap(80, 1)
        assertEquals(1.0, scale, 0.0)
        tap(180, 2)
        tap(280, 2)
        assertTrue(collapsed)
        tap(400, 2)
        send(680, MotionEvent.ACTION_DOWN, 1)
        send(688, MotionEvent.ACTION_POINTER_DOWN or 256, 2)
        // The timeout elapsed while the second gesture was still down.
        org.robolectric.Shadows.shadowOf(android.os.Looper.getMainLooper()).idleFor(java.time.Duration.ofMillis(350))
        send(775, MotionEvent.ACTION_POINTER_UP or 256, 2)
        send(780, MotionEvent.ACTION_UP, 1)
        assertFalse(collapsed)
        tap(850, 1)
        input.reflect(16uL, emptyList())
        pointer.commitTap()
        assertTrue(calls.isEmpty())
    }
}
