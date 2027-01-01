package local.nearview.viewer

import android.view.InputDevice
import android.view.MotionEvent
import java.lang.reflect.Proxy
import local.nearview.core.PadMapper
import local.nearview.core.PadOperation
import local.nearview.core.PadTap
import local.nearview.core.SessionInterface
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** Production MotionEvents -> recognizer -> control lane -> real native OS mapper. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], manifest = Config.NONE)
class TrackpadTest {
    private class Pad(host: HostPlatform) : AutoCloseable {
        private val mapper = PadMapper(host.field)
        val ops = mutableListOf<PadOperation>()
        val sent = mutableListOf<String>()
        private val wire = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SessionInterface::class.java)) { _, m, args ->
            val name = m.name.substringBefore('-')
            sent += name
            when (name) {
                "trackpadInput" -> ops += mapper.translate(args.last() as ByteArray)
                "releaseHeld" -> ops += mapper.reset()
            }
            null
        } as SessionInterface
        val input = Controls(wire).apply { trackpadHost = host; reflect(7u, emptyList()) }
        var scale = 0.0
        var haptics = 0
        var keyboards = 0
        val pointer = MobilePointer(2.0) { z, _, _, _, _ -> scale = z }.apply {
            layout(800, 800, Dimensions(1600, 900), true, input)
            mode(MobilePointer.Mode.TRACKPAD, input)
            feedback = { haptics++ }
            toggleKeyboard = { keyboards++ }
        }
        private var clock = 1000L
        private var count = 0
        private var start = 0L
        private fun event(action: Int, dx: Int = 0, dy: Int = 0, spread: Int = 0, step: Long = 10) {
            val ids = Array(count) { MotionEvent.PointerProperties().apply { id = it } }
            val points = Array(count) {
                MotionEvent.PointerCoords().apply {
                    x = 2f * (200 + dx + (it - (count - 1) * .5f) * (56 + spread))
                    y = 2f * (200 + dy)
                }
            }
            clock += step
            val touch = MotionEvent.obtain(start, clock, action, count, ids, points, 0, 0, 1f, 1f, 0, 0,
                InputDevice.SOURCE_TOUCHSCREEN, 0)
            try { pointer.event(touch, input) } finally { touch.recycle() }
        }
        fun begin(n: Int, gap: Long = 400) {
            clock += gap
            start = clock
            count = 1
            event(MotionEvent.ACTION_DOWN)
            while (count < n) {
                count++
                event(MotionEvent.ACTION_POINTER_DOWN or ((count - 1) shl MotionEvent.ACTION_POINTER_INDEX_SHIFT))
            }
        }
        fun move(dx: Int = 0, dy: Int = 0, spread: Int = 0) = event(MotionEvent.ACTION_MOVE, dx, dy, spread, 17)
        fun abort() = event(MotionEvent.ACTION_CANCEL)
        fun lift() {
            while (count > 1) {
                event(MotionEvent.ACTION_POINTER_UP or ((count - 1) shl MotionEvent.ACTION_POINTER_INDEX_SHIFT))
                count--
            }
            event(MotionEvent.ACTION_UP)
        }
        fun tap(n: Int) { begin(n); lift() }
        fun downKeys() = ops.filterIsInstance<PadOperation.Key>().filter { it.down }.map { it.usage.toInt() }
        override fun close() {
            pointer.clear()
            assertTrue("Unreleased gesture", mapper.reset().isEmpty())
            mapper.close()
        }
    }

    @Test fun clicksDragsAndEpochFences() {
        Pad(HostPlatform.MACOS).use { p ->
            p.tap(1)
            p.begin(1, 80)
            p.lift()
            assertEquals(listOf("pointerClick", "pointerClick"), p.sent)
            p.tap(1)
            p.begin(1, 90)
            p.move(13, -8)
            p.abort()
            assertEquals(listOf(PadOperation.Button(1u, true), PadOperation.Button(1u, false)), p.ops)
            assertEquals(listOf("trackpadInput", "pointerDelta", "trackpadInput"), p.sent.takeLast(3))
            assertEquals(1, p.haptics)
            p.tap(1)
            p.begin(1, 30)
            p.move(18)
            p.pointer.clear()
            assertEquals(PadOperation.Button(1u, false), p.ops.last())
            p.begin(1)
            p.move(20)
            p.input.reflect(8u, emptyList())
            val checkpoint = p.sent.size
            p.pointer.cancel(p.input)
            p.lift()
            assertEquals(checkpoint, p.sent.size)
            p.input.revoke()
            p.tap(2)
            assertEquals(checkpoint, p.sent.size)
        }
    }

    @Test fun twoFingersDistinguishPanPinchScrollAndRightClick() {
        Pad(HostPlatform.MACOS).use { p ->
            p.tap(2)
            assertEquals(listOf(PadOperation.Button(2u, true), PadOperation.Button(2u, false)), p.ops)
            p.ops.clear()
            p.begin(2)
            p.move(1, 1, 3)
            assertTrue(p.ops.isEmpty())
            p.move(9, 14, 2)
            p.move(16, 20, 40)
            p.abort()
            assertTrue(p.ops.isNotEmpty() && p.ops.all { it is PadOperation.Pixels })
            assertTrue((p.ops.first() as PadOperation.Pixels).let { it.x != 0.0 && it.y != 0.0 })
            p.ops.clear()
            p.begin(2)
            p.move(spread = 18)
            p.lift()
            assertTrue(46 in p.downKeys())
            assertEquals(1.0, p.scale, 0.0)
            p.pointer.preferences = TrackpadPreferences(localPinch = true)
            p.ops.clear()
            p.begin(2)
            p.move(spread = 28)
            p.lift()
            assertTrue(p.scale > 1.0 && p.ops.isEmpty())
            p.begin(2)
            p.move(19, 24)
            p.abort()
            assertTrue(p.ops.single() is PadOperation.Pixels)
        }
    }

    @Test fun threeAndFourFingerActionsChooseHostAndCancelSwitchers() {
        Pad(HostPlatform.MACOS).use { p ->
            p.tap(3)
            assertEquals(listOf(PadOperation.Button(3u, true), PadOperation.Button(3u, false)), p.ops)
            p.tap(4)
            assertTrue(p.ops.last() is PadOperation.MacNotificationCenter)
            p.begin(3); p.move(42); p.lift()
            p.begin(4); p.move(-42); p.lift()
            p.begin(3); p.move(dy = -42); p.lift()
            p.begin(4); p.move(dy = 42); p.lift()
            p.begin(4); p.move(spread = 35); p.lift()
            assertEquals(listOf(224, 79, 224, 80, 224, 82, 224, 81, 68), p.downKeys())
            p.pointer.preferences = TrackpadPreferences(tap = PadTap.KEYBOARD)
            p.tap(3)
            assertEquals(1, p.keyboards)
        }
        Pad(HostPlatform.WINDOWS).use { p ->
            p.begin(3); p.move(42); p.move(-55)
            assertEquals(listOf(226, 43, 225, 43), p.downKeys())
            p.abort()
            assertEquals(41, p.downKeys().last())
            assertEquals(PadOperation.Key(226u, false), p.ops.last())
            p.begin(3); p.move(42); p.pointer.clear()
            assertEquals(PadOperation.Key(226u, false), p.ops.last())
            p.ops.clear()
            p.begin(4); p.move(50); p.lift()
            p.tap(4)
            p.pointer.preferences = TrackpadPreferences(tap = PadTap.SEARCH)
            p.tap(3)
            assertEquals(listOf(227, 224, 79, 227, 17, 227, 22), p.downKeys())
        }
    }
}
