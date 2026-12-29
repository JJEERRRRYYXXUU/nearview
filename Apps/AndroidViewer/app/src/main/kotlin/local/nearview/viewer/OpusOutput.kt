package local.nearview.viewer

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRouting
import android.media.AudioTrack
import android.media.MediaCodec
import android.media.MediaFormat
import android.os.Handler
import android.os.Looper
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.atomic.AtomicBoolean
import local.nearview.core.SessionEvent

internal object OpusConfig {
    const val RATE = 48_000
    const val CHANNELS = 2
    const val FRAMES = 480
    const val SAMPLES = FRAMES * CHANNELS
    const val BLOCK_BYTES = SAMPLES * 2
    fun header(): ByteBuffer = ByteBuffer.allocate(19).order(ByteOrder.LITTLE_ENDIAN).apply {
        put("OpusHead".toByteArray(Charsets.US_ASCII))
        put(1.toByte())
        put(CHANNELS.toByte())
        putShort(0)
        putInt(RATE)
        putShort(0)
        put(0.toByte())
        rewind()
    }
    fun nanoseconds(value: Long): ByteBuffer = ByteBuffer.allocate(8).order(ByteOrder.nativeOrder()).apply {
        putLong(value)
        rewind()
    }
}

/** Route selection can change between two already attached sinks, without
 * any device being added or removed. Ignore the initial routing callback. */
internal class OutputRoute {
    private var sink: Int? = null
    @Synchronized fun switched(id: Int?): Boolean {
        if (id == null) return false
        val previous = sink
        sink = id
        return previous != null && id != previous
    }
}

/** All codec and track methods run on the session's worker thread. The UI and
 * audio manager only change requested state, never a live audio buffer. */
internal class OpusOutput(context: Context, wan: Boolean) : AutoCloseable {
    private val audio = checkNotNull(context.getSystemService(AudioManager::class.java))
    private val pcm = PlaybackWindow().also { it.wan = wan }
    private val changed = AtomicBoolean(false)
    private var codec: MediaCodec? = null
    @Volatile private var track: AudioTrack? = null
    private var route = OutputRoute()
    private var listener: AudioRouting.OnRoutingChangedListener? = null
    var decodedBlocks: UInt = 0u
        private set
    private var active = false
    private var muted = false
    private var volume = 80
    private var writtenFrames = 0L
    private var current: ShortArray? = null
    private var offset = 0
    private var waitingSince = 0L
    private val callbacks = object : AudioDeviceCallback() {
        override fun onAudioDevicesAdded(addedDevices: Array<out AudioDeviceInfo>) {
            if (addedDevices.any { it.isSink }) changed.set(true)
        }
        override fun onAudioDevicesRemoved(removedDevices: Array<out AudioDeviceInfo>) {
            if (removedDevices.any { it.isSink }) changed.set(true)
        }
    }

    init {
        audio.registerAudioDeviceCallback(callbacks, Handler(Looper.getMainLooper()))
    }

    private fun decoder(): MediaCodec {
        codec?.let { return it }
        val format = MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_OPUS, OpusConfig.RATE, 2).apply {
            setByteBuffer("csd-0", OpusConfig.header())
            setByteBuffer("csd-1", OpusConfig.nanoseconds(0))
            setByteBuffer("csd-2", OpusConfig.nanoseconds(80_000_000L))
            setInteger(MediaFormat.KEY_PCM_ENCODING, AudioFormat.ENCODING_PCM_16BIT)
            setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 1275)
            setInteger(MediaFormat.KEY_PRIORITY, 0)
        }
        val decoder = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_AUDIO_OPUS)
        codec = decoder
        decoder.configure(format, null, null, 0)
        decoder.start()
        return decoder
    }

    private fun output(): AudioTrack {
        track?.let { return it }
        val min = AudioTrack.getMinBufferSize(
            OpusConfig.RATE, AudioFormat.CHANNEL_OUT_STEREO, AudioFormat.ENCODING_PCM_16BIT)
        require(min > 0)
        val format = AudioFormat.Builder()
            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
            .setSampleRate(OpusConfig.RATE)
            .setChannelMask(AudioFormat.CHANNEL_OUT_STEREO)
            .build()
        val created = AudioTrack.Builder()
            .setAudioAttributes(AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_MEDIA)
                .setContentType(AudioAttributes.CONTENT_TYPE_MOVIE)
                .build())
            .setAudioFormat(format)
            .setTransferMode(AudioTrack.MODE_STREAM)
            .setPerformanceMode(AudioTrack.PERFORMANCE_MODE_LOW_LATENCY)
            .setBufferSizeInBytes(maxOf(min, OpusConfig.BLOCK_BYTES * 2))
            .build()
        track = created
        check(created.state == AudioTrack.STATE_INITIALIZED)
        check(created.setVolume(volume / 100f) == AudioTrack.SUCCESS)
        val selected = OutputRoute()
        route = selected
        val routing = AudioRouting.OnRoutingChangedListener { source ->
            if (source === track && selected.switched(runCatching { source.routedDevice?.id }.getOrNull())) {
                changed.set(true)
            }
        }
        listener = routing
        created.addOnRoutingChangedListener(routing, Handler(Looper.getMainLooper()))
        return created
    }

    private fun trackDepth(): Int {
        val played = track?.playbackHeadPosition?.toUInt()?.toLong() ?: return 0
        return ((writtenFrames - played).coerceAtLeast(0) / 48L).coerceAtMost(60).toInt()
    }

    val depthMs get() = minOf(60, pcm.depthMs + trackDepth() + if (current != null) 10 else 0)

    fun preferences(mute: Boolean, percent: Int, wan: Boolean) {
        pcm.wan = wan
        if (mute != muted || changed.getAndSet(false)) {
            muted = mute
            resetRoute()
        }
        if (volume != percent) {
            volume = percent.coerceIn(0, 100)
            track?.let { check(it.setVolume(volume / 100f) == AudioTrack.SUCCESS) }
        }
    }

    fun receive(packet: SessionEvent.Audio): Boolean {
        if (muted) return true
        if (packet.reset) {
            codec?.flush()
            flushOutput()
        }
        val decoder = decoder()
        drain()
        val index = decoder.dequeueInputBuffer(1_000)
        if (index < 0) {
            decoder.flush()
            flushOutput()
            return false
        }
        checkNotNull(decoder.getInputBuffer(index)).apply {
            clear()
            put(packet.opus)
        }
        decoder.queueInputBuffer(index, 0, packet.opus.size, System.nanoTime() / 1_000, 0)
        if (waitingSince == 0L) waitingSince = System.nanoTime()
        drain()
        return true
    }

    fun drain() {
        if (muted) return
        val decoder = codec ?: return
        val info = MediaCodec.BufferInfo()
        for (attempt in 0 until 8) {
            val index = decoder.dequeueOutputBuffer(info, 0)
            when {
                index == MediaCodec.INFO_TRY_AGAIN_LATER -> break
                index == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                    val format = decoder.outputFormat
                    require(format.getInteger(MediaFormat.KEY_SAMPLE_RATE) == OpusConfig.RATE)
                    require(format.getInteger(MediaFormat.KEY_CHANNEL_COUNT) == OpusConfig.CHANNELS)
                    if (format.containsKey(MediaFormat.KEY_PCM_ENCODING)) {
                        require(format.getInteger(MediaFormat.KEY_PCM_ENCODING) == AudioFormat.ENCODING_PCM_16BIT)
                    }
                }
                index >= 0 -> try {
                    if (info.size == 0) continue
                    require(info.size == OpusConfig.BLOCK_BYTES)
                    val bytes = checkNotNull(decoder.getOutputBuffer(index)).order(ByteOrder.nativeOrder())
                    bytes.position(info.offset)
                    bytes.limit(info.offset + info.size)
                    val samples = ShortArray(OpusConfig.SAMPLES)
                    bytes.asShortBuffer().get(samples)
                    // Never keep a stale burst behind the device's playback queue.
                    if (depthMs + 10 > pcm.limitMs) flushOutput()
                    pcm.push(samples)
                    if (decodedBlocks < UInt.MAX_VALUE) decodedBlocks++
                    waitingSince = 0L
                } finally {
                    decoder.releaseOutputBuffer(index, false)
                }
            }
        }
        if (waitingSince != 0L && System.nanoTime() - waitingSince > 1_000_000_000L) {
            error("Audio decoder unavailable")
        }
        if (!active && pcm.depthMs < 20 && current == null) return
        val player = output()
        // Cap writes even if the route exposes a very large hardware buffer.
        for (attempt in 0..1) {
            if (trackDepth() >= 20) break
            val block = current ?: pcm.next()?.also { current = it } ?: break
            val written = player.write(block, offset, block.size - offset, AudioTrack.WRITE_NON_BLOCKING)
            if (written == AudioTrack.ERROR_DEAD_OBJECT) {
                resetRoute()
                return
            }
            check(written >= 0 && written % 2 == 0)
            writtenFrames += written / 2
            offset += written
            if (offset < block.size) break
            block.fill(0)
            current = null
            offset = 0
        }
        if (!active && writtenFrames > 0) {
            player.play()
            route.switched(player.routedDevice?.id)
            active = true
        }
    }

    private fun flushOutput() {
        pcm.clear()
        current?.fill(0)
        current = null
        offset = 0
        active = false
        writtenFrames = 0
        waitingSince = 0
        track?.let {
            runCatching { it.pause() }
            runCatching { it.flush() }
        }
    }

    private fun resetRoute() {
        flushOutput()
        val previous = track
        track = null
        listener?.let { runCatching { previous?.removeOnRoutingChangedListener(it) } }
        listener = null
        runCatching { previous?.release() }
        codec?.let {
            runCatching { it.stop() }
            runCatching { it.release() }
        }
        codec = null
    }

    override fun close() {
        runCatching { audio.unregisterAudioDeviceCallback(callbacks) }
        resetRoute()
    }
}
