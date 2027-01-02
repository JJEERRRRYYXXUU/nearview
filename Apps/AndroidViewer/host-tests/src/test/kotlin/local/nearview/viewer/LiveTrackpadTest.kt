package local.nearview.viewer

import java.nio.ByteBuffer
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit
import local.nearview.core.EndReason
import local.nearview.core.PadMapper
import local.nearview.core.PadOperation
import local.nearview.core.PeerConnection
import local.nearview.core.PeerKey
import local.nearview.core.PeerNode
import local.nearview.core.Session
import local.nearview.core.SessionEvent
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * The peer uses the production listener port, ephemeral identities and no
 * relay. It records the authenticated control stream and never injects input.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], manifest = Config.NONE)
class LiveTrackpadTest {
    @Test fun androidNegotiatesAndDispatchesToBothHostMappers() {
        PeerKey.generate().use { host ->
            PeerKey.generate().use { phone ->
                val policy = "direct_only"
                val (viewer, target) = host.enrollment(policy).running { node ->
                    val invite = node.issue()
                    val join = CompletableFuture.supplyAsync {
                        DirectJoin().join(phone, policy, invite, host.fingerprint(), "android_phone")
                    }
                    val pending = CompletableFuture.supplyAsync { node.request() }
                    val peer = pending.get(15, TimeUnit.SECONDS).use { request ->
                        val candidate = request.peer()
                        check(candidate.fingerprint == phone.fingerprint())
                        request.approve()
                        candidate
                    }
                    peer to join.get(10, TimeUnit.SECONDS)
                }
                host.host(policy, viewer.address).running { listener ->
                    for (platform in listOf(HostPlatform.MACOS, HostPlatform.WINDOWS)) {
                        phone.viewer(policy).running { client ->
                            client.connect(target, false, false, null).use { session ->
                                val incoming = CompletableFuture.supplyAsync { listener.accept() }
                                incoming.get(18, TimeUnit.SECONDS).use { connection ->
                                    try {
                                        check(connection.authenticatedPeer().fingerprint == phone.fingerprint())
                                        exercise(connection, session, platform)
                                    } finally {
                                        session.stop(EndReason.DISCONNECT)
                                        connection.disconnect()
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private fun <T> PeerNode.running(block: (PeerNode) -> T): T = use {
        try { block(it) } finally { it.shutdown() }
    }

    private fun exercise(link: PeerConnection, session: Session, platform: HostPlatform) {
        // NVW1 uses a 28-byte header. Read the Android offer from the live
        // stream instead of constructing a SessionEvent or setting a host.
        fun read(kind: Int, lane: Int = 1): ByteBuffer {
            val packet = CompletableFuture.supplyAsync {
                // Timing probes and periodic stats share this ordered lane.
                var data = link.readPacket(lane.toUByte())
                while (data[5].toInt() != kind && data[5].toInt() in listOf(6, 24, 27)) {
                    data = link.readPacket(lane.toUByte())
                }
                data
            }.get(5, TimeUnit.SECONDS)
            assertEquals(kind, packet[5].toInt())
            return ByteBuffer.wrap(packet)
        }
        val hello = read(1, 0)
        val sessionId = hello.getLong(8)
        fun send(kind: Int, id: Long, body: ByteArray, lane: Int = 1) {
            val bytes = ByteBuffer.allocate(28 + body.size).putInt(0x4e565731).put(1).put(kind.toByte())
                .putShort(0).putLong(sessionId).putLong(id).putInt(body.size).put(body)
            link.writePacket(lane.toUByte(), bytes.array(), 0u)
        }
        // H.264, BT.709, input, refine, feedback and session state.
        val flags = 0x5219
        assertEquals(flags, hello.getShort(28).toInt() and flags)
        val share = ByteBuffer.allocate(8).putLong(11).array()
        send(29, 1, share, 0)
        assertEquals(11L, read(29, 0).getLong(28))
        send(21, 1, ByteBuffer.allocate(14).putLong(1).putShort(960).putShort(540)
            .putShort(flags.toShort()).array(), 0)
        val join = read(28)
        link.writePacket(1u, join.array(), 0u)
        val offer = 0x4e56_5041_4401_0000L
        assertEquals(0x4e56_5049_5045_0100L, read(24).getLong(16) and -2L)
        val stats = ByteArray(19).apply { this[0] = 1; this[1] = 1 }
        send(39, 0x4e56_5049_5045_0103L, stats)
        assertEquals(offer, read(39).getLong(16))
        val controls = Controls(session)
        assertNull(controls.negotiatedTrackpad())
        assertFalse(controls.interactive)
        val reply = offer or if (platform == HostPlatform.MACOS) 1L else 2L
        send(39, reply, stats)
        assertEquals(reply, read(39).getLong(16))
        assertEquals(platform, controls.negotiatedTrackpad())
        assertFalse(controls.interactive)
        send(10, 1, ByteBuffer.allocate(16).putLong(17).putLong(1).array())
        for (i in 1..80) {
            val event = session.poll(50u)
            check(event !is SessionEvent.Ended)
            if (event is SessionEvent.Access && event.epoch != 0uL) {
                controls.reflect(event.epoch, event.held, event.paused, event.canToggle)
                break
            }
        }
        assertTrue(controls.interactive)
        val pointer = MobilePointer(1.0) { _, _, _, _, _ -> }
        pointer.layout(390, 820, Dimensions(960, 540), true, controls)
        pointer.mode(MobilePointer.Mode.TRACKPAD, controls)
        val fingers = Fingers { pointer.event(it, controls) }
        PadMapper(platform.field).use { mapper ->
            var last = 0L
            fun receive(): List<PadOperation> {
                val input = read(13)
                assertEquals(sessionId, input.getLong(8))
                assertTrue(input.getLong(16) > last)
                last = input.getLong(16)
                assertEquals(17L, input.getLong(28))
                assertEquals(1L, input.getLong(36))
                return mapper.translate(input.array().copyOfRange(44, input.capacity()))
            }
            fingers.land(2)
            fingers.finish()
            assertEquals(listOf(PadOperation.Button(2u, true), PadOperation.Button(2u, false)), receive())
            fingers.land(2)
            fingers.move(y = 24)
            fingers.lift(after = 80) // settle, no inertial tail
            fingers.finish()
            val scroll = receive().single()
            if (platform == HostPlatform.MACOS) assertEquals(PadOperation.Pixels(0.0, 24.0), scroll)
            else assertEquals(PadOperation.Wheel(0, 60), scroll)
            assertTrue(receive().isEmpty()) // ended
            fingers.land(2)
            fingers.move(spread = 36)
            fingers.finish()
            val pinch = receive()
            if (platform == HostPlatform.MACOS) {
                assertEquals(listOf(PadOperation.MacZoom(true)), pinch)
            } else {
                assertEquals(listOf(PadOperation.Key(224u, true), PadOperation.Wheel(0, 120),
                    PadOperation.Key(224u, false)), pinch)
            }
            assertTrue(receive().isEmpty())
            fingers.land(3)
            fingers.move(x = 48)
            fingers.finish()
            val swipe = receive()
            if (platform == HostPlatform.WINDOWS) {
                assertTrue(PadOperation.Key(226u, true) in swipe)
                assertTrue(PadOperation.Key(226u, false) in receive())
            } else assertTrue(PadOperation.Key(224u, true) in swipe)
            fingers.land(4)
            fingers.move(y = -55)
            fingers.finish()
            val overview = receive()
            val key = if (platform == HostPlatform.MACOS) 82 else 43
            assertTrue(PadOperation.Key(key.toUShort(), true) in overview)
            assertTrue(mapper.reset().isEmpty())
        }
        pointer.clear()
    }
}
