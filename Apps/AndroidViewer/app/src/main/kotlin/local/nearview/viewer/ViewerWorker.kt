package local.nearview.viewer

import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.view.Surface
import java.util.concurrent.atomic.AtomicReference
import kotlin.concurrent.thread
import local.nearview.core.Device
import local.nearview.core.EndReason
import local.nearview.core.Peer
import local.nearview.core.PeerKey
import local.nearview.core.PeerNode
import local.nearview.core.Session
import local.nearview.core.SessionEvent
import local.nearview.core.ViewerException

/** Network traffic lives in the Rust task. Exactly one worker owns the codecs
 * and polls UniFFI. Video and audio events never enter the Activity event queue. */
internal class ViewerWorker(
    context: Context,
    private val device: Device,
    private val peer: Peer,
    private val key: PeerKey,
    private val policy: String,
    private val surface: Surface,
    private val returning: ULong?,
    private val allowHevc: Boolean,
    private val wantSound: Boolean,
    private val preferredQuality: UByte,
    private val notify: (ViewerWorker, SessionEvent) -> Unit,
) {
    private val app = context.applicationContext
    private val ui = Handler(Looper.getMainLooper())
    private val power = app.getSystemService(PowerManager::class.java)
    private val end = AtomicReference<EndReason?>(null)
    @Volatile private var active: Session? = null
    @Volatile var muted = false
    @Volatile var volume = 80
    private var sound: OpusOutput? = null
    private var wan = false
    @Volatile var canSharpen = false
        private set

    @Volatile var decodeUs = 0u
        private set
    @Volatile var stale = 0u
        private set

    val trackpadHost: HostPlatform? get() = active?.trackpadHost()?.let { HostPlatform.from(it) }

    fun controls(): Controls? = active?.let { Controls(it) }
    fun start() { thread(name = "nearview-media", isDaemon = true) { work() } }

    fun stop(reason: EndReason) {
        if (end.compareAndSet(null, reason)) {
            // Close admission immediately, even during a decoder callback.
            runCatching { active?.stop(reason) }
            ui.removeCallbacksAndMessages(null)
        }
    }

    private fun report(event: SessionEvent) {
        if (end.get() == null) ui.post {
            if (end.get() == null) notify(this, event)
        }
    }

    private fun thermal(): UByte {
        if (Build.VERSION.SDK_INT < 29) return 0u
        return when (power?.currentThermalStatus ?: 0) {
            PowerManager.THERMAL_STATUS_NONE -> 0u
            PowerManager.THERMAL_STATUS_LIGHT -> 1u
            PowerManager.THERMAL_STATUS_MODERATE -> 2u
            else -> 3u
        }
    }

    private fun work() {
        if (end.get() != null) return
        val video = HardwareVideo(surface)
        var node: PeerNode? = null
        var watch: PathWatch? = null
        var failure = SessionEvent.Ended(false, "Video unavailable. Try H.264 or a lower resolution on the host.")
        try {
            if (!HardwareVideo.supports(false)) {
                failure = SessionEvent.Ended(false, "A hardware H.264 decoder is required on this device.")
                return
            }
            val hevc = allowHevc && HardwareVideo.supports(true)
            // The host can fall back to H.264 even if HEVC was offered.
            canSharpen = HardwareVideo.supportsSharp(false) && (!hevc || HardwareVideo.supportsSharp(true))
            if (end.get() != null || !surface.isValid) return
            val session = if (peer.direct) {
                val endpoint = key.viewer(policy)
                node = endpoint
                if (end.get() != null) return
                watch = PathWatch(app) { endpoint.notifyNetworkChange() }
                endpoint.connect(peer, hevc, wantSound, returning)
            } else device.connect(peer, hevc, wantSound, returning)
            active = session
            end.get()?.let { session.stop(it); return }
            while (end.get() == null) {
                val event = session.poll(if (sound == null) 4u else 2u)
                if (end.get() != null) break
                when (event) {
                    is SessionEvent.Connected -> {
                        session.offerQuality(if (!canSharpen && preferredQuality.toInt() == 1) 2u else preferredQuality)
                        wan = event.wan
                        report(event)
                        if (event.audio) handleAudio(session) { sound = OpusOutput(app, wan) }
                    }
                    is SessionEvent.Configure -> {
                        video.configure(event)
                        report(event)
                    }
                    is SessionEvent.Pipeline -> {
                        decodeUs = video.decodeUs
                        stale = video.stale
                        session.decoding(decodeUs, stale, video.recentFps())
                        report(event)
                    }
                    is SessionEvent.Cursor -> report(event)
                    is SessionEvent.Video -> session.videoResult(event.id, video.submit(event), thermal())
                    is SessionEvent.Audio -> {
                        var accepted = false
                        if (sound != null) handleAudio(session) {
                            sound?.preferences(muted, volume, wan)
                            accepted = sound?.receive(event) == true
                        }
                        session.audioResult(accepted, (sound?.depthMs ?: 0).toUByte(), sound?.decodedBlocks ?: 0u)
                    }
                    SessionEvent.AudioOff -> {
                        silence()
                        report(event)
                    }
                    is SessionEvent.Ended -> { failure = event; break }
                    is SessionEvent.Path -> {
                        wan = event.wan
                        report(event)
                    }
                    is SessionEvent.Resize -> {
                        video.close()
                        report(event)
                    }
                    is SessionEvent.Access, is SessionEvent.Displays, is SessionEvent.Switched,
                    is SessionEvent.Quality -> report(event)
                    null -> Unit
                }
                video.drain()
                video.takeReady()?.let { session.pictureReady(it) }
                if (sound != null) handleAudio(session) {
                    sound?.preferences(muted, volume, wan)
                    sound?.drain()
                }
            }
        } catch (_: ViewerException.Trust) {
            failure = SessionEvent.Ended(false, "Identity check failed. Compare the paired fingerprints.")
        } catch (_: ViewerException.Address) {
            failure = SessionEvent.Ended(false, if (peer.direct) "Check the relay policy." else "Use the saved computer’s private address.")
        } catch (_: ViewerException.Offline) {
            failure = SessionEvent.Ended(true, "Host unreachable. Check sharing and the network.")
        } catch (_: ViewerException) {
            failure = SessionEvent.Ended(false, "Session ended. Check sharing and connect again.")
        } catch (_: Exception) {
            // Do not surface native exceptions, decoder buffers or endpoint strings.
        } finally {
            val session = active
            active = null
            runCatching { session?.stop(end.get() ?: EndReason.DISCONNECT) }
            watch?.close()
            silence()
            video.close()
            runCatching { session?.close() }
            // The Rust viewer retains its endpoint while sending final
            // reverse key transitions. Closing this wrapper drops one owner.
            runCatching { node?.close() }
            report(failure)
        }
    }

    private inline fun handleAudio(session: Session, action: () -> Unit) {
        try {
            action()
        } catch (_: Exception) {
            silence()
            session.disableAudio()
            report(SessionEvent.AudioOff)
        }
    }

    private fun silence() {
        runCatching { sound?.close() }
        sound = null
    }
}
