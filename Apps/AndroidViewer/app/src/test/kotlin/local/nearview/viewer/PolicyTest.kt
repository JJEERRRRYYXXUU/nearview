package local.nearview.viewer

import local.nearview.core.EndReason
import local.nearview.core.Peer
import local.nearview.core.SessionEvent
import local.nearview.core.SessionInterface
import org.junit.Assert.*
import org.junit.Test

class PolicyTest {
    private val peer = Peer("desk.local", 49514u, "fixture")

    @Test fun manualOrStaleConnectionsNeverResume() {
        val state = ReturnIntent()
        state.connected(peer, null)
        state.pause()
        assertNull(state.resume(peer))
        state.connected(peer, 6u)
        state.pause()
        assertNull(state.resume(peer.copy(port = 11u)))
        assertNull(state.resume(peer))
        state.connected(peer, 7u)
        state.pause()
        state.clear()
        assertNull(state.resume(peer))
    }

    @Test fun foregroundReturnIsOneShotAndBoundToOnePairedShare() {
        val state = ReturnIntent()
        state.connected(peer, 12u)
        assertNull(state.resume(peer))
        state.pause()
        assertNull(state.retry(peer, true))
        assertEquals(12uL, state.resume(peer))
        assertNull(state.resume(peer))
        assertEquals(12uL to 0L, state.retry(peer, true))
        assertNull(state.retry(peer, false))
        state.pause()
        assertNull(state.resume(peer))
    }

    @Test fun retryBackoffIsBoundedAndClearsIntent() {
        val state = ReturnIntent()
        state.connected(peer, 3u)
        val delays = generateSequence { state.retry(peer, true)?.second }.take(12).toList()
        assertEquals(listOf(0L,250L,500L,1000L,2000L,3000L,4000L,5000L,5000L,5000L), delays)
        state.pause()
        assertNull(state.resume(peer))
    }

    @Test fun fitKeepsTheFrameInsideBothOrientationsAndRejectsLetterboxing() {
        val hd = Dimensions(1920, 1080)
        val phone = hd.fit(Dimensions(360, 720))
        assertEquals(Dimensions(360, 203), phone)
        assertEquals(Dimensions(640, 360), hd.fit(Dimensions(780, 360)))
        assertEquals(500000u to 500000u, phone.point(180f, 101.5f))
        assertNull(phone.point(360.1f, 1f))
        assertNull(phone.point(Float.NaN, 0f))
        assertNull(phone.point(-1f, 1f))
    }

    @Test fun audioTrimsOldPcmAndClearsOnMute() {
        val window = PlaybackWindow()
        val oldest = ShortArray(960) { 1 }
        window.push(oldest)
        (2..9).forEach { i -> window.push(ShortArray(960) { i.toShort() }) }
        assertEquals(60, window.depthMs)
        assertEquals(0, oldest[0].toInt())
        window.wan = true
        assertEquals(40, window.depthMs)
        assertEquals(6, window.next()!!.first().toInt())
        window.clear()
        assertNull(window.next())
        assertThrows(IllegalArgumentException::class.java) { window.push(ShortArray(959)) }
    }

    @Test fun snippetsAreSingleLineBoundedUtf8AndNeverImplicitReturn() {
        assertTrue(Macro("Note", text = "ü".repeat(256)).snippet)
        listOf("", "\n", "\u0080", "ü".repeat(257), "\u2028").forEach { invalid ->
            assertThrows(IllegalArgumentException::class.java) { Macro("Bad", text = invalid) }
        }
        assertThrows(IllegalArgumentException::class.java) { Macro(" ", text = "secret") }
        assertThrows(IllegalArgumentException::class.java) { Macro("Bad", key = 57) }
        assertThrows(IllegalArgumentException::class.java) { Macro("Bad", key = 6, mods = listOf(224, 224)) }
        assertThrows(IllegalArgumentException::class.java) { Macro("Bad", key = 6, text = "x") }
        assertFalse(Macro("Note", text = "secret").toString().contains("secret"))
    }

    @Test fun actionsUseOnlyAuthenticatedEpochAndCutoffsDisableAllControls() {
        val wire = Wire()
        val controls = Controls(wire)
        assertFalse(controls.interactive)
        assertFalse(controls.tap(41))
        assertFalse(controls.toggle(224))
        assertFalse(controls.click(0u to 0u, false))
        assertFalse(controls.run(Macro.defaults().first()))
        assertTrue(wire.calls.isEmpty())
        controls.reflect(77u, emptyList())
        assertTrue(controls.toggle(224))
        assertTrue(controls.held.isEmpty()) // Actual selection waits for the ledger.
        controls.reflect(77u, listOf(224u))
        assertFalse(controls.run(Macro("Secret", text = "abc")))
        assertFalse(controls.run(Macro("Meta", key = 4, mods = listOf(227))))
        assertTrue(controls.run(Macro.defaults().first()))
        assertTrue(controls.tap(43))
        assertTrue(controls.click(10u to 200u, false))
        controls.release()
        controls.reflect(77u, emptyList())
        assertTrue(controls.run(Macro("Snippet", text = "a + b")))
        controls.revoke()
        assertFalse(controls.tap(40))
        assertEquals(listOf("modifier", "chord", "key", "pointer", "release", "snippet"), wire.calls)
        assertTrue(wire.epochs.all { it == 77uL })
    }

    @Test fun aTransportFailureRevokesDisplayedInputImmediately() {
        val wire = Wire()
        val controls = Controls(wire)
        controls.reflect(10u, listOf(227u))
        wire.broken = true
        assertFalse(controls.toggle(227))
        assertFalse(controls.interactive)
        assertTrue(controls.held.isEmpty())
    }

    @Test fun hardwareAndDragRespectTheGrantAndStickyOwnership() {
        val wire = Wire()
        val controls = Controls(wire)
        assertFalse(controls.drag(true))
        assertFalse(controls.hardware(227, true))
        assertTrue(controls.select(2u))
        assertFalse(controls.selectQuality(0))
        assertTrue(controls.selectQuality(3))
        assertFalse(controls.interactive)
        controls.reflect(22u, listOf(224u))
        controls.hardware(224, true)
        controls.hardware(224, false)
        controls.hardware(227, true)
        controls.hardware(227, true)
        controls.hardware(41, true)
        controls.drag(true)
        controls.release()
        controls.hardware(227, false)
        controls.revoke()
        assertFalse(controls.move(9.0, 8.0, false))
        assertEquals(listOf("display 2", "quality 3", "key 227 true", "key 41 true", "button true", "release"), wire.calls)
        assertTrue(wire.epochs.all { it == 22uL })
    }

    private class Wire : SessionInterface {
        val calls = mutableListOf<String>()
        val epochs = mutableListOf<ULong>()
        var broken = false
        private fun put(epoch: ULong, kind: String) {
            check(!broken)
            calls.add(kind)
            epochs.add(epoch)
        }
        override fun hardwareKey(epoch: ULong, usage: UShort, down: Boolean) = put(epoch, "key $usage $down")
        override fun pointerButton(epoch: ULong, secondary: Boolean, down: Boolean) = put(epoch, "button $down")
        override fun pointerDelta(epoch: ULong, dx: Double, dy: Double, scroll: Boolean) = put(epoch, "delta")
        override fun pointerPosition(epoch: ULong, x: UInt, y: UInt) = put(epoch, "position")
        override fun pointerClick(epoch: ULong, secondary: Boolean) = put(epoch, "click $secondary")
        override fun offerQuality(preset: UByte) = Unit
        override fun pictureReady(generation: ULong) = Unit
        override fun selectQuality(preset: UByte) { calls.add("quality $preset") }
        override fun selectDisplay(displayId: UInt) { calls.add("display $displayId") }
        override fun chord(epoch: ULong, modifiers: List<UShort>, usage: UShort) = put(epoch, "chord")
        override fun click(epoch: ULong, x: UInt, y: UInt, secondary: Boolean) = put(epoch, "pointer")
        override fun releaseHeld(epoch: ULong) = put(epoch, "release")
        override fun snippet(epoch: ULong, text: String) = put(epoch, "snippet")
        override fun tapKey(epoch: ULong, usage: UShort) = put(epoch, "key")
        override fun modifier(epoch: ULong, usage: UShort, down: Boolean) = put(epoch, "modifier")
        override fun poll(timeoutMs: UInt): SessionEvent? = null
        override fun audioResult(accepted: Boolean, depthMs: UByte, decoded: UInt) = Unit
        override fun videoResult(id: ULong, accepted: Boolean, thermal: UByte) = Unit
        override fun disableAudio() = Unit
        override fun stop(reason: EndReason) = Unit
    }
}
