package local.nearview.viewer

import android.view.InputDevice
import android.view.MotionEvent
import java.lang.reflect.Proxy
import java.nio.ByteBuffer
import kotlin.math.abs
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
    private class Pad(host: HostPlatform, density: Double = 2.0) : AutoCloseable {
        private val mapper = PadMapper(host.field)
        val ops = mutableListOf<PadOperation>()
        val packets = mutableListOf<ByteArray>()
        var rejectNext = false
        val sent = mutableListOf<String>()
        private val wire = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SessionInterface::class.java)) { _, m, args ->
            val name = m.name.substringBefore('-')
            if (name == "trackpadHost") return@newProxyInstance host.field
            sent += name
            when (name) {
                "trackpadInput" -> {
                    if (rejectNext) {
                        rejectNext = false
                        throw IllegalArgumentException("Rejected test frame")
                    }
                    val bytes = args.last() as ByteArray
                    packets += bytes
                    ops += mapper.translate(bytes)
                }
                "releaseHeld" -> ops += mapper.reset()
            }
            null
        } as SessionInterface
        val input = Controls(wire).apply { negotiatedTrackpad(); reflect(7u, emptyList()) }
        var scale = 0.0
        val cues = mutableListOf<TrackpadCue>()
        val haptics get() = cues.count { it.tactile }
        var keyboards = 0
        val pointer = MobilePointer(density) { z, _, _, _, _ -> scale = z }.apply {
            layout(800, 800, Dimensions(1600, 900), true, input)
            mode(MobilePointer.Mode.TRACKPAD, input)
            feedback = { cues += it }
            toggleKeyboard = { keyboards++ }
        }
        val touch = Fingers { pointer.event(it, input) }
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
            assertFalse("Gesture still active", mapper.active())
            assertTrue("Unreleased gesture", mapper.reset().isEmpty())
            mapper.close()
        }
    }

    private data class Pinch(val phase: Int, val delta: Int, val velocity: Int)

    private fun pinch(bytes: ByteArray): Pinch {
        assertEquals(12, bytes.size)
        assertArrayEquals(byteArrayOf(7, 1, 2), bytes.copyOf(3))
        val b = ByteBuffer.wrap(bytes)
        return Pinch(b.get(3).toInt(), b.getInt(4), b.getInt(8))
    }

    @Test fun pinchUsesTheAppleIncrementalLogScaleEvenAfterAStaggeredLanding() {
        Pad(HostPlatform.MACOS).use { p ->
            val f = p.touch
            f.down(90, 200)
            f.move(x = 10)
            f.down(700, 200, after = 310)
            // Same 1.08 and 110/108 vectors as the Swift and Rust checks.
            f.move(spread = 48, after = 20)
            f.move(x = 25, spread = 6, after = 5)
            f.move(y = 35, spread = 6, after = 15)
            f.reorder()
            f.move(x = 40, after = 8)
            f.lift()
            f.move(x = 70, after = 20)
            f.finish()
            assertEquals(listOf(Pinch(1, 76_961, 3848), Pinch(2, 18_349, 917), Pinch(3, 0, 0)),
                p.packets.map(::pinch))
            assertTrue(p.ops.isEmpty())
        }
    }

    @Test fun pinchAt120HzHasBoundedPacketsAndOneTerminalPhaseWithoutScroll() {
        for (host in listOf(HostPlatform.MACOS, HostPlatform.WINDOWS)) {
            for (cancel in listOf(false, true)) Pad(host, 4.0).use { p ->
                val f = p.touch
                f.down(150, 380)
                f.down(370, 380, after = 310)
                f.move(spread = 200, after = 20)
                assertEquals(Pinch(1, 115_000, 5750), pinch(p.packets.single()))
                var time = 0L
                var previous = 0L
                repeat(200) { i ->
                    val interval = if (i % 3 == 2) 9L else 8L
                    time += interval
                    val before = p.packets.size
                    f.move(y = if (i % 2 == 0) 28 else -28,
                        spread = if (i / 20 % 2 == 0) 6 else -6, after = interval)
                    if (p.packets.size != before) {
                        assertEquals(before + 1, p.packets.size)
                        assertTrue("pinch burst at $time", time - previous >= 17)
                        val update = pinch(p.packets.last())
                        assertEquals(2, update.phase)
                        assertTrue(abs(update.delta) in 4000..115_000)
                        assertTrue(abs(update.velocity) <= 32_000)
                        previous = time
                    }
                }
                assertTrue(p.packets.size in 40..101)
                val count = p.packets.size
                if (cancel) f.cancel() else f.finish()
                p.pointer.cancelPad()
                assertEquals(count + 1, p.packets.size)
                assertEquals(Pinch(if (cancel) 4 else 3, 0, 0), pinch(p.packets.last()))
                assertEquals(1, p.cues.count { it.title == "Zoom" })
                assertTrue(p.ops.isNotEmpty())
                assertTrue(p.ops.all { it is PadOperation.MacZoom ||
                    it is PadOperation.Wheel && it.x == 0 && abs(it.y) == 120 ||
                    it is PadOperation.Key && it.usage.toInt() == 224 })
            }
        }
    }

    @Test fun pinchUsesOneFreshPairFromAnAndroidMoveBatch() {
        Pad(HostPlatform.MACOS, 4.0).use { p ->
            var age = 0L
            val f = Fingers { event ->
                if (age > 0 && event.actionMasked == MotionEvent.ACTION_MOVE) {
                    // A 132 dp historical span can be extrapolated to 148 dp
                    // by Android while resampling a 120 Hz contact stream.
                    val points = Array(2) { i ->
                        MotionEvent.PointerCoords().also {
                            event.getPointerCoords(i, it)
                            it.x += if (i == 0) -32f else 32f
                        }
                    }
                    event.addBatch(event.eventTime + age, points, 0)
                    assertEquals(1, event.historySize)
                }
                p.pointer.event(event, p.input)
            }
            f.down(100, 380)
            f.down(500, 380, after = 300)
            f.move(spread = 128, after = 20)
            age = 4
            repeat(40) {
                f.move(after = 17)
                f.move(spread = -208, after = 17)
                f.move(spread = 208, after = 17)
            }
            assertEquals(listOf(115_000), p.packets.map { pinch(it).delta })
            // A much older history entry cannot replace the current pair.
            age = 24
            f.move(after = 20)
            age = 0
            f.finish()
            assertEquals(listOf(1, 2, 3), p.packets.map { pinch(it).phase })
            assertEquals(Math.round(Math.log(148.0 / 132) * 1e6).toInt(), pinch(p.packets[1]).delta)
        }
    }

    @Test fun batchedRepeatedSpansCannotConfirmAReversalWithoutMovement() {
        Pad(HostPlatform.MACOS, 4.0).use { p ->
            val f = p.touch
            f.down(100, 380)
            f.down(500, 380, after = 300)
            f.move(spread = 128, after = 20)
            repeat(24) {
                f.move(spread = -208, after = 17)
                f.move(after = 17)
                f.move(after = 34)
                f.move(spread = 208, after = 17)
            }
            assertEquals(listOf(115_000), p.packets.map { pinch(it).delta })
            f.move(spread = -32, after = 17)
            f.move(spread = -32, after = 20)
            f.move(spread = -40, after = 20)
            f.finish()
            assertEquals(listOf(115_000, -115_000, 0), p.packets.map { pinch(it).delta })
            assertEquals(listOf(1, 2, 3), p.packets.map { pinch(it).phase })
        }
    }

    @Test fun reversingSpikeAndRejectedUpdateNeverEscapeIntoAnotherGesture() {
        for (reject in listOf(true, false)) Pad(HostPlatform.MACOS).use { p ->
            val f = p.touch
            f.down(150, 240)
            f.down(310, 240, after = 50)
            f.move(spread = 104, after = 10)
            repeat(200) { i -> f.move(spread = if (i % 2 == 0) -104 else 104, after = 8) }
            assertEquals(1, p.packets.size)
            if (reject) {
                p.rejectNext = true
                f.move(spread = 24, after = 25)
            } else {
                f.lift(flags = MotionEvent.FLAG_CANCELED)
            }
            f.finish()
            assertEquals(listOf(1, 4), p.packets.map { pinch(it).phase })
            assertEquals(Pinch(4, 0, 0), pinch(p.packets.last()))
            assertEquals(listOf(PadOperation.MacZoom(true)), p.ops)
            f.land(2)
            f.finish()
            assertEquals(PadOperation.Button(2u, false), p.ops.last())
        }
    }

    @Test fun staggeredContactsUpgradeThroughEarlyMotionAndStopAtFirstLift() {
        for (density in listOf(1.0, 2.75, 4.0)) Pad(HostPlatform.MACOS, density).use { p ->
            val f = p.touch
            f.land(2)
            f.move(y = 58)
            f.lift(1)
            f.move(x = 35, after = 10)
            f.lift(after = 15)
            p.pointer.cancelPad()
            assertTrue(p.ops.any { it is PadOperation.Pixels && it.y != 0.0 })
            assertTrue(p.ops.all { it is PadOperation.Pixels })
            p.ops.clear()
            f.land(2)
            f.move(spread = 76)
            f.finish()
            assertEquals("remote pinch on density $density", listOf(PadOperation.MacZoom(true)), p.ops)
            assertEquals(1.0, p.scale, 0.0)
            p.ops.clear()
            f.land(2)
            f.finish()
            assertEquals(listOf(PadOperation.Button(2u, true), PadOperation.Button(2u, false)), p.ops)
            p.ops.clear()
            f.land(3)
            f.reorder()
            f.move(x = 135)
            f.finish()
            f.land(4, firstGap = 80, nextGap = 80)
            f.move(y = -135)
            f.finish()
            assertEquals(listOf(224, 79, 224, 82), p.downKeys())
            assertFalse(p.sent.any { it == "pointerClick" || it == "pointerDelta" })
        }
    }

    @Test fun lateSecondFingerCanUpgradeMotionButNeverStealsALockedDrag() {
        Pad(HostPlatform.MACOS).use { p ->
            val f = p.touch
            f.down(100, 200)
            f.move(x = 26)
            f.down(212, 200, after = 300)
            f.move(y = 44)
            f.finish()
            p.pointer.cancelPad()
            assertTrue(p.ops.any { it is PadOperation.Pixels })
            assertEquals(1, p.sent.count { it == "pointerDelta" })
            p.ops.clear()
            f.down(100, 200)
            f.finish()
            f.down(100, 200, after = 80)
            f.move(x = 24)
            f.down(210, 200, after = 35)
            f.move(y = 100)
            f.finish()
            assertEquals(listOf(PadOperation.Button(1u, true), PadOperation.Button(1u, false)), p.ops)
            assertEquals(1, p.sent.count { it == "pointerClick" })
        }
    }

    @Test fun landingWobbleNeverDispatchesSmallerGesturesAndCancelledLiftsNeverClick() {
        Pad(HostPlatform.WINDOWS, 1.0).use { p ->
            val f = p.touch
            f.down(85, 210)
            f.down(145, 210, after = 35)
            f.move(y = 6)
            f.down(206, 210, after = 14)
            f.move(y = 5)
            f.down(260, 210, after = 25)
            f.move(x = 48)
            f.finish()
            assertEquals(listOf(227, 224, 79), p.downKeys())
            assertTrue(p.ops.all { it is PadOperation.Key })
            val checkpoint = p.sent.size
            f.land(2)
            f.lift(1, flags = MotionEvent.FLAG_CANCELED)
            f.finish()
            f.land(3)
            f.cancel()
            f.land(5)
            f.finish()
            assertEquals(checkpoint, p.sent.size)
            f.land(2)
            f.finish()
            assertEquals(PadOperation.Button(2u, false), p.ops.last())
        }
    }

    @Test fun motionReportedOnlyOnLiftCountsOnceInsteadOfTap() {
        Pad(HostPlatform.MACOS).use { p ->
            val f = p.touch
            f.land(2, drift = 0)
            f.move(spread = 72, send = false)
            f.finish()
            assertEquals(listOf(PadOperation.MacZoom(true)), p.ops)
            f.land(3, drift = 0)
            f.move(y = -94, send = false)
            f.finish()
            assertEquals(listOf(224, 82), p.downKeys().takeLast(2))
            assertFalse(p.ops.any { it is PadOperation.Button })
        }
    }

    @Test fun dispatchConfirmsOnceAndAppliesCurrentSettingsAtTheNextDown() {
        Pad(HostPlatform.MACOS).use { p ->
            val f = p.touch
            f.land(2)
            f.move(y = 32)
            f.move(y = 32)
            f.finish()
            p.pointer.cancelPad()
            assertTrue((p.ops.first() as PadOperation.Pixels).y > 0)
            assertEquals(listOf("Scroll"), p.cues.map { it.title })
            assertEquals(0, p.haptics)
            p.ops.clear()
            p.pointer.preferences = TrackpadPreferences(natural = false, swipe = SwipeChoice.WINDOWS)
            f.land(2)
            f.move(y = 32)
            f.finish()
            p.pointer.cancelPad()
            assertTrue((p.ops.first() as PadOperation.Pixels).y < 0)
            f.land(2)
            f.finish()
            f.land(3)
            f.move(x = 72)
            f.move(x = -155)
            f.finish()
            f.land(4)
            f.move(y = 75)
            f.finish()
            assertEquals(listOf("Right-click", "Switch window", "App Exposé"), p.cues.takeLast(3).map { it.title })
            assertEquals(3, p.haptics)
            f.land(3)
            f.cancel()
            assertEquals("Gesture interrupted", p.cues.last().title)
            assertEquals(3, p.haptics)
            val before = p.sent.size
            f.land(3)
            p.input.revoke()
            f.move(x = 75)
            f.finish()
            assertEquals(before, p.sent.size)
            assertEquals(3, p.haptics)
        }
    }

    @Test fun oppositeJitterIsStillARightClickAndAQuickPinchStillZooms() {
        Pad(HostPlatform.MACOS, 1.0).use { p ->
            val f = p.touch
            f.land(2, firstGap = 15)
            f.move(spread = 8) // Each contact moved only four pixels.
            f.finish()
            assertEquals(listOf(PadOperation.Button(2u, true), PadOperation.Button(2u, false)), p.ops)
            p.ops.clear()
            f.land(2, firstGap = 80)
            f.move(spread = 14)
            f.finish()
            assertEquals(listOf(PadOperation.MacZoom(true)), p.ops)
            assertTrue(p.ops.none { it is PadOperation.Button || it is PadOperation.Pixels })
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
            assertEquals(listOf(PadOperation.MacZoom(true)), p.ops)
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
