package local.nearview.viewer

import android.graphics.SurfaceTexture
import android.media.AudioTrack
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.view.Surface
import java.nio.ByteOrder
import local.nearview.core.SessionEvent
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.Implementation
import org.robolectric.annotation.Implements
import org.robolectric.shadows.MediaCodecInfoBuilder
import org.robolectric.shadows.ShadowAudioTrack
import org.robolectric.shadows.ShadowMediaCodec
import org.robolectric.shadows.ShadowMediaCodecList

/** Instrument only the Android boundary. No real decoded pixels or audio
 * are produced. Hold output until an entire burst can be drained together. */
@Implements(MediaCodec::class)
class BufferedCodec : ShadowMediaCodec() {
    @Implementation
    override fun native_dequeueOutputBuffer(info: MediaCodec.BufferInfo, timeoutUs: Long): Int =
        if (blocked) MediaCodec.INFO_TRY_AGAIN_LATER else super.native_dequeueOutputBuffer(info, timeoutUs)

    @Implementation
    override fun releaseOutputBuffer(index: Int, render: Boolean) {
        releases.add(render)
        super.releaseOutputBuffer(index, render)
    }

    @Implementation(minSdk = 31)
    protected fun getSupportedVendorParameters(): List<String> = emptyList()

    companion object {
        var blocked = false
        val releases = mutableListOf<Boolean>()
    }
}

/** Robolectric implements byte-array writes. Observe the short-array overload
 * used for PCM16 and intentionally accept only a partial stereo block. */
@Implements(AudioTrack::class)
class PcmSink : ShadowAudioTrack() {
    @Implementation
    protected fun write(audio: ShortArray, offset: Int, size: Int, mode: Int): Int {
        assertEquals(AudioTrack.WRITE_NON_BLOCKING, mode)
        if (dead) {
            dead = false
            return AudioTrack.ERROR_DEAD_OBJECT
        }
        val count = minOf(480, size)
        writes.add(audio.copyOfRange(offset, offset + count))
        return count
    }

    companion object {
        var dead = false
        val writes = mutableListOf<ShortArray>()
    }
}

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [28, 35], manifest = Config.NONE, shadows = [BufferedCodec::class, PcmSink::class])
class AndroidMediaTest {
    @Before fun reset() {
        BufferedCodec.releases.clear()
        BufferedCodec.blocked = false
        PcmSink.writes.clear()
        PcmSink.dead = false
        ShadowMediaCodecList.reset()
        ShadowMediaCodec.clearCodecs()
        ShadowAudioTrack.setMinBufferSize(3840)
    }

    private fun register(hevc: Boolean, hardware: Boolean) {
        val mime = if (hevc) MediaFormat.MIMETYPE_VIDEO_HEVC else MediaFormat.MIMETYPE_VIDEO_AVC
        val levels = MediaCodecInfo.CodecProfileLevel().apply {
            profile = if (hevc) MediaCodecInfo.CodecProfileLevel.HEVCProfileMain
            else MediaCodecInfo.CodecProfileLevel.AVCProfileBaseline
            level = if (hevc) MediaCodecInfo.CodecProfileLevel.HEVCMainTierLevel4
            else MediaCodecInfo.CodecProfileLevel.AVCLevel4
        }
        val format = MediaFormat.createVideoFormat(mime, 960, 540).apply {
            setFeatureEnabled(MediaCodecInfo.CodecCapabilities.FEATURE_LowLatency, true)
        }
        val caps = MediaCodecInfoBuilder.CodecCapabilitiesBuilder.newBuilder()
            .setMediaFormat(format)
            .setIsEncoder(false)
            .setProfileLevels(arrayOf(levels))
            .setColorFormats(intArrayOf(MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface))
            .build()
        val vendor = if (hardware) "OMX.qcom" else "OMX.google"
        val name = "$vendor.video.decoder.${if (hevc) "hevc" else "avc"}"
        ShadowMediaCodecList.addCodec(MediaCodecInfoBuilder.newBuilder()
            .setName(name).setIsEncoder(false)
            .apply {
                if (android.os.Build.VERSION.SDK_INT >= 29) {
                    setIsHardwareAccelerated(hardware)
                    setIsSoftwareOnly(!hardware)
                }
            }
            .setCapabilities(caps).build())
        ShadowMediaCodec.addDecoder(name, ShadowMediaCodec.CodecConfig(4096, 4096) { input, output ->
            assertTrue(hardware)
            output.put(input)
        })
    }

    @Test fun softwareIsNeverOfferedEvenWhenItAdvertisesLowLatency() {
        register(false, false)
        register(true, false)
        assertFalse(HardwareVideo.supports(false))
        assertFalse(HardwareVideo.supports(true))
    }

    @Test fun videoBurstReleasesOldBuffersAndRejectsDependentFramesAfterLoss() {
        register(false, true)
        register(true, true)
        val texture = SurfaceTexture(1)
        val surface = Surface(texture)
        val sample = byteArrayOf(0, 0, 0, 1, 0x65)
        try {
            HardwareVideo(surface).use { video ->
                for (hevc in listOf(false, true)) {
                    assertTrue(HardwareVideo.supports(hevc))
                    video.configure(SessionEvent.Configure(31uL, hevc, 960u, 540u, 30u, false,
                        sample, if (hevc) byteArrayOf() else sample))
                    BufferedCodec.releases.clear()
                    BufferedCodec.blocked = true
                    fun frame(id: Int, sync: Boolean = false) =
                        video.submit(SessionEvent.Video(id.toULong(), sync, sample))
                    assertFalse(frame(1))
                    assertTrue(frame(2, true))
                    assertTrue(frame(3))
                    assertFalse(frame(4))
                    assertFalse(frame(5))
                    assertTrue(BufferedCodec.releases.isEmpty())
                    assertTrue(video.takeReady() == null)
                    BufferedCodec.blocked = false
                    video.drain()
                    assertEquals(listOf(false, true), BufferedCodec.releases)
                    assertTrue(video.decodeUs > 0u && video.stale >= 2u)
                    assertEquals(31uL, video.takeReady())
                    assertFalse(frame(6))
                    assertTrue(frame(7, true))
                    assertTrue(video.takeReady() == null)
                    assertEquals(listOf(false, true, true), BufferedCodec.releases)
                }
            }
        } finally {
            surface.release()
            texture.release()
        }
    }

    @Test fun pcmPrimesHandlesPartialWritesAndRecreatesAfterADeadRoute() {
        ShadowMediaCodec.addDecoder(MediaFormat.MIMETYPE_AUDIO_OPUS,
            ShadowMediaCodec.CodecConfig(1275, 1920) { input, output ->
                val seed = input.get().toInt()
                output.order(ByteOrder.nativeOrder())
                repeat(960) { i -> output.putShort((seed * 1000 + i).toShort()) }
            })
        OpusOutput(RuntimeEnvironment.getApplication(), wan = true).use { sound ->
            fun packet(n: Int) {
                assertTrue(sound.receive(SessionEvent.Audio(n.toULong(), false, byteArrayOf(n.toByte()))))
            }
            packet(1)
            assertEquals(10, sound.depthMs)
            assertTrue(PcmSink.writes.isEmpty())
            packet(2)
            repeat(4) { sound.drain() }
            assertEquals(2u, sound.decodedBlocks)
            assertEquals(listOf(1000, 1480, 2000, 2480), PcmSink.writes.map { it.first().toInt() })
            sound.preferences(true, 30, false)
            packet(3)
            assertEquals(0, sound.depthMs)
            assertEquals(2u, sound.decodedBlocks)
            sound.preferences(false, 30, false)
            PcmSink.dead = true
            packet(4)
            packet(5)
            assertEquals(0, sound.depthMs)
            packet(6)
            packet(7)
            repeat(4) { sound.drain() }
            assertEquals(listOf(6000, 6480, 7000, 7480), PcmSink.writes.drop(4).map { it.first().toInt() })
        }
    }
}
