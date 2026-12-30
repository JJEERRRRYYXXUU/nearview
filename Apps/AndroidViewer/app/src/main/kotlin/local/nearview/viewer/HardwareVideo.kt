package local.nearview.viewer

import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.media.MediaFormat
import android.os.Build
import android.view.Surface
import java.nio.ByteBuffer
import local.nearview.core.SessionEvent

internal object DecoderPolicy {
    // API 28 has no hardware flag. Narrow the fallback to named vendor video
    // families and reject ambiguous or explicitly software components.
    fun legacyHardware(name: String): Boolean {
        val normalized = name.lowercase()
        return listOf("omx.qcom.", "omx.exynos.", "omx.mtk.", "omx.hisi.", "omx.nvidia.",
            "omx.rk.", "omx.amlogic.", "omx.intel.").any(normalized::startsWith) &&
            listOf("software", ".sw.", ".swdec", ".secure", "ffmpeg", "google").none(normalized::contains)
    }

    fun latencySwitch(key: String): Boolean = key in setOf(
        "vendor.qti-ext-dec-low-latency.enable",
        "vendor.rtc-ext-dec-low-latency.enable",
        "vendor.mtk-ext-dec-lowlatency.enable",
        "vendor.low-latency.enable",
    )
}

/** The compressed input crosses JNI once. Decoded pixels go only to the
 * protected Surface. No image reader, bitmap, or CPU YUV conversion. */
internal class HardwareVideo(private val surface: Surface) : AutoCloseable {
    private var decoder: MediaCodec? = null
    private var generation: ULong? = null
    private var width = 0
    private var height = 0
    private var ready: ULong? = null

    fun takeReady(): ULong? = ready.also { ready = null }
    private var lastPts = 0L
    private var lastPresented = -1L
    private var waitingForKey = true
    private val pending = ArrayDeque<Pair<Long, Long>>()
    private val outputs = ArrayDeque<Long>()
    fun recentFps(now: Long = System.nanoTime()): UShort {
        while (outputs.isNotEmpty() && now - outputs.first() >= 1_000_000_000L) outputs.removeFirst()
        return outputs.size.toUShort()
    }
    var decodeUs = 0u
        private set
    var stale = 0u
        private set

    companion object {
        private fun candidates(mime: String): List<MediaCodecInfo> =
            MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos.filter { info ->
                !info.isEncoder && info.supportedTypes.any { it.equals(mime, ignoreCase = true) } &&
                    if (Build.VERSION.SDK_INT >= 29) {
                        info.isHardwareAccelerated && !info.isSoftwareOnly && !info.isAlias
                    } else DecoderPolicy.legacyHardware(info.name)
            }.sortedByDescending { info ->
                Build.VERSION.SDK_INT >= 30 && info.getCapabilitiesForType(mime)
                    .isFeatureSupported(MediaCodecInfo.CodecCapabilities.FEATURE_LowLatency)
            }

        fun supportsSharp(hevc: Boolean): Boolean {
            val mime = if (hevc) MediaFormat.MIMETYPE_VIDEO_HEVC else MediaFormat.MIMETYPE_VIDEO_AVC
            return candidates(mime).any {
                runCatching {
                    val caps = it.getCapabilitiesForType(mime).videoCapabilities
                    caps != null && caps.areSizeAndRateSupported(2560, 1600, 60.0) &&
                        caps.areSizeAndRateSupported(1600, 2560, 60.0)
                }.getOrDefault(false)
            }
        }

        fun supports(hevc: Boolean): Boolean = candidates(
            if (hevc) MediaFormat.MIMETYPE_VIDEO_HEVC else MediaFormat.MIMETYPE_VIDEO_AVC,
        ).isNotEmpty()
    }

    fun configure(event: SessionEvent.Configure) {
        close()
        check(surface.isValid)
        val mime = if (event.hevc) MediaFormat.MIMETYPE_VIDEO_HEVC else MediaFormat.MIMETYPE_VIDEO_AVC
        val width = event.width.toInt()
        val height = event.height.toInt()
        val rate = event.fps.toInt()
        for (info in candidates(mime)) {
            var candidate: MediaCodec? = null
            try {
                val caps = info.getCapabilitiesForType(mime)
                if (caps.videoCapabilities?.areSizeAndRateSupported(width, height, rate.toDouble()) != true) continue
                val codec = MediaCodec.createByCodecName(info.name)
                candidate = codec
                val format = MediaFormat.createVideoFormat(mime, width, height).apply {
                    setByteBuffer("csd-0", ByteBuffer.wrap(event.csd0))
                    if (!event.hevc) setByteBuffer("csd-1", ByteBuffer.wrap(event.csd1))
                    setInteger(MediaFormat.KEY_FRAME_RATE, rate)
                    setInteger(MediaFormat.KEY_PRIORITY, 0)
                    setInteger(MediaFormat.KEY_COLOR_STANDARD, MediaFormat.COLOR_STANDARD_BT709)
                    setInteger(MediaFormat.KEY_COLOR_TRANSFER, MediaFormat.COLOR_TRANSFER_SDR_VIDEO)
                    setInteger(MediaFormat.KEY_COLOR_RANGE,
                        if (event.fullRange) MediaFormat.COLOR_RANGE_FULL else MediaFormat.COLOR_RANGE_LIMITED)
                    if (Build.VERSION.SDK_INT >= 30 &&
                        caps.isFeatureSupported(MediaCodecInfo.CodecCapabilities.FEATURE_LowLatency)) {
                        setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
                    }
                    if (Build.VERSION.SDK_INT >= 31) {
                        setInteger(MediaFormat.KEY_ALLOW_FRAME_DROP, 1)
                        codec.supportedVendorParameters.filter(DecoderPolicy::latencySwitch).forEach { name ->
                            if (codec.getParameterDescriptor(name)?.type == MediaFormat.TYPE_INTEGER) {
                                setInteger(name, 1)
                            }
                        }
                    }
                }
                codec.configure(format, surface, null, 0)
                codec.start()
                decoder = codec
                generation = event.generation
                this.width = width
                this.height = height
                return
            } catch (_: Exception) {
                runCatching { candidate?.release() }
            }
        }
        error("No compatible hardware video decoder")
    }

    /** Never submit a reference after losing its predecessor. Rust suppresses
     * dependent pictures and schedules a bounded refresh after a negative ACK. */
    fun submit(frame: SessionEvent.Video): Boolean {
        val codec = checkNotNull(decoder)
        check(surface.isValid)
        if (waitingForKey && !frame.sync) return false
        drain()
        val input = if (pending.size < 2) codec.dequeueInputBuffer(2_000) else -1
        if (input < 0) {
            stale++
            waitingForKey = true
            return false
        }
        val bytes = checkNotNull(codec.getInputBuffer(input))
        bytes.clear()
        require(bytes.remaining() >= frame.annexB.size)
        bytes.put(frame.annexB)
        lastPts = maxOf(lastPts + 1, System.nanoTime() / 1000)
        val flags = if (frame.sync) MediaCodec.BUFFER_FLAG_KEY_FRAME else 0
        codec.queueInputBuffer(input, 0, frame.annexB.size, lastPts, flags)
        waitingForKey = false
        pending.addLast(lastPts to System.nanoTime())
        drain()
        return true
    }

    /** Coalesce *decoded* output. A callback burst cannot queue stale pictures
     * for presentation. Each non-selected buffer is returned without rendering. */
    fun drain() {
        val codec = decoder ?: return
        val info = MediaCodec.BufferInfo()
        var latest = -1
        var pts = lastPresented
        for (attempt in 0 until 32) {
            val index = codec.dequeueOutputBuffer(info, 0)
            when {
                index == MediaCodec.INFO_TRY_AGAIN_LATER -> break
                index == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                    val output = codec.outputFormat
                    // A hardware codec can pad its coded allocation to a
                    // macroblock boundary. The negotiated crop remains fixed.
                    fun fits(key: String, pixels: Int) = output.getInteger(key) in pixels..((pixels + 63) / 64 * 64)
                    require(fits(MediaFormat.KEY_WIDTH, width) && fits(MediaFormat.KEY_HEIGHT, height))
                }
                index >= 0 -> {
                    if (info.flags and (MediaCodec.BUFFER_FLAG_CODEC_CONFIG or MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0 ||
                        info.presentationTimeUs <= pts) {
                        if (info.presentationTimeUs <= pts && info.flags == 0) stale++
                        codec.releaseOutputBuffer(index, false)
                    } else {
                        if (latest >= 0) {
                            codec.releaseOutputBuffer(latest, false)
                            stale++
                        }
                        pending.firstOrNull { it.first == info.presentationTimeUs }?.let { (_, start) ->
                            val elapsed = ((System.nanoTime() - start) / 1000).coerceIn(1, 5_000_000).toUInt()
                            decodeUs = if (decodeUs == 0u) elapsed else (decodeUs * 3u + elapsed) / 4u
                        }
                        latest = index
                        pts = info.presentationTimeUs
                    }
                }
            }
        }
        if (latest >= 0) {
            check(surface.isValid)
            codec.releaseOutputBuffer(latest, true)
            if (outputs.size >= 240) outputs.removeFirst()
            outputs.addLast(System.nanoTime())
            if (lastPresented < 0) ready = generation
            lastPresented = pts
            while (pending.isNotEmpty() && pending.first().first <= pts) pending.removeFirst()
        }
        // Do not spuriously time out an idle desktop with no pending frames.
        val oldest = pending.firstOrNull()?.second
        if (oldest != null && System.nanoTime() - oldest > 2_000_000_000L) {
            error("Video decoder stopped producing output")
        }
    }

    override fun close() {
        decoder?.let { codec ->
            runCatching { codec.stop() }
            runCatching { codec.release() }
        }
        decoder = null
        generation = null
        ready = null
        decodeUs = 0u
        lastPts = 0
        lastPresented = -1
        waitingForKey = true
        pending.clear()
    }
}
