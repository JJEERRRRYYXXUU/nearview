package local.nearview.viewer

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.graphics.ImageFormat
import android.graphics.Matrix
import android.graphics.SurfaceTexture
import android.hardware.camera2.CameraCaptureSession
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraDevice
import android.hardware.camera2.CameraManager
import android.hardware.camera2.CaptureRequest
import android.hardware.camera2.params.OutputConfiguration
import android.hardware.camera2.params.SessionConfiguration
import android.hardware.display.DisplayManager
import android.media.ImageReader
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import android.os.SystemClock
import android.util.Size
import android.view.Surface
import android.view.TextureView
import com.google.zxing.BinaryBitmap
import com.google.zxing.DecodeHintType
import com.google.zxing.PlanarYUVLuminanceSource
import com.google.zxing.ReaderException
import com.google.zxing.common.HybridBinarizer
import com.google.zxing.qrcode.QRCodeReader
import java.util.concurrent.Executor
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.abs

/** TextureView already applies the camera's sensor rotation and mirroring.
 * Undo its stretch, then fill the actual view after display rotation. A
 * landscape-native tablet need not have a quarter-turned sensor. */
internal fun cameraTransform(buffer: Size, sensor: Int, rotation: Int, width: Float, height: Float): Matrix {
    val swap = sensor % 180 != 0
    val naturalWidth = if (swap) buffer.height else buffer.width
    val naturalHeight = if (swap) buffer.width else buffer.height
    val sideways = rotation == Surface.ROTATION_90 || rotation == Surface.ROTATION_270
    val scale = if (sideways) maxOf(width / naturalHeight, height / naturalWidth)
        else maxOf(width / naturalWidth, height / naturalHeight)
    return Matrix().apply {
        setScale(scale * naturalWidth / width, scale * naturalHeight / height, width / 2, height / 2)
        postRotate(-90f * rotation, width / 2, height / 2)
    }
}

/** An on-device Camera2 reader. Only an explicit review can spend an offer.
 * No gallery access, external intents, frame persistence or decoded text logs. */
internal class PairCamera(
    private val preview: TextureView,
    private val result: (String?) -> Unit,
) : AutoCloseable, TextureView.SurfaceTextureListener {
    private val context = preview.context.applicationContext
    private val thread = HandlerThread("nearview-qr").apply { start() }
    private val camera = Handler(thread.looper)
    private val ui = Handler(Looper.getMainLooper())
    private val execute = Executor { command -> camera.post(command) }
    private val closed = AtomicBoolean(false)
    private val done = AtomicBoolean(false)
    private var device: CameraDevice? = null
    private var session: CameraCaptureSession? = null
    private var surface: Surface? = null
    private var reader: ImageReader? = null
    private var lastScan = 0L
    private var size: Size? = null
    private var sensor = 0
    private val displays = context.getSystemService(DisplayManager::class.java)
    private val listener = object : DisplayManager.DisplayListener {
        override fun onDisplayAdded(id: Int) = Unit
        override fun onDisplayRemoved(id: Int) = Unit
        override fun onDisplayChanged(id: Int) {
            // A half-turn leaves both Activity dimensions unchanged.
            if (id == preview.display?.displayId) transform()
        }
    }
    private var autoFocus: Int? = null

    fun start() {
        displays?.registerDisplayListener(listener, ui)
        preview.surfaceTextureListener = this
        preview.surfaceTexture?.let { open(it) }
    }

    private fun finish(value: String?) {
        if (done.compareAndSet(false, true)) ui.post {
            if (!closed.get()) result(value)
        }
    }

    private fun open(texture: SurfaceTexture) {
        if (closed.get()) return
        try {
            val cameras = checkNotNull(context.getSystemService(CameraManager::class.java))
            val id = cameras.cameraIdList.firstOrNull {
                cameras.getCameraCharacteristics(it)[CameraCharacteristics.LENS_FACING] ==
                    CameraCharacteristics.LENS_FACING_BACK
            } ?: cameras.cameraIdList.first()
            val characteristics = cameras.getCameraCharacteristics(id)
            sensor = characteristics[CameraCharacteristics.SENSOR_ORIENTATION] ?: 0
            val modes = characteristics[CameraCharacteristics.CONTROL_AF_AVAILABLE_MODES] ?: intArrayOf()
            autoFocus = listOf(CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_PICTURE,
                CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_VIDEO).firstOrNull { it in modes }
            val sizes = checkNotNull(characteristics[CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP])
            val supported = sizes.getOutputSizes(SurfaceTexture::class.java).toSet()
            val resolution = checkNotNull(sizes.getOutputSizes(ImageFormat.YUV_420_888)
                .filter { it in supported && it.width <= 1920 && it.height <= 1080 }
                .minByOrNull { abs(it.width - 1280) + abs(it.height - 720) })
            size = resolution
            texture.setDefaultBufferSize(resolution.width, resolution.height)
            transform()
            val view = Surface(texture).also { surface = it }
            val frames = ImageReader.newInstance(resolution.width, resolution.height, ImageFormat.YUV_420_888, 3)
            reader = frames
            frames.setOnImageAvailableListener({ input -> scan(input) }, camera)
            if (context.checkSelfPermission(Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED) {
                finish(null)
                return
            }
            cameras.openCamera(id, object : CameraDevice.StateCallback() {
                override fun onOpened(opened: CameraDevice) {
                    if (closed.get()) { opened.close(); return }
                    device = opened
                    try { configure(opened, view, frames.surface) } catch (_: Exception) { finish(null) }
                }
                override fun onDisconnected(opened: CameraDevice) { opened.close(); finish(null) }
                override fun onError(opened: CameraDevice, error: Int) { opened.close(); finish(null) }
            }, camera)
        } catch (_: Exception) {
            finish(null)
        }
    }

    private fun configure(opened: CameraDevice, view: Surface, frames: Surface) {
        val state = object : CameraCaptureSession.StateCallback() {
            override fun onConfigured(active: CameraCaptureSession) {
                if (closed.get()) { active.close(); return }
                session = active
                try {
                    val request = opened.createCaptureRequest(CameraDevice.TEMPLATE_PREVIEW).apply {
                        addTarget(view)
                        addTarget(frames)
                        autoFocus?.let { set(CaptureRequest.CONTROL_AF_MODE, it) }
                    }
                    active.setRepeatingRequest(request.build(), null, camera)
                } catch (_: Exception) { finish(null) }
            }
            override fun onConfigureFailed(active: CameraCaptureSession) { active.close(); finish(null) }
        }
        opened.createCaptureSession(SessionConfiguration(SessionConfiguration.SESSION_REGULAR,
            listOf(OutputConfiguration(view), OutputConfiguration(frames)), execute, state))
    }

    private fun scan(input: ImageReader) {
        if (closed.get() || done.get()) return
        try {
            input.acquireLatestImage()?.use { image ->
                val now = SystemClock.elapsedRealtime()
                if (now - lastScan < 120) return
                lastScan = now
                val y = image.planes[0]
                val bytes = ByteArray(image.width * image.height)
                try {
                    val buffer = y.buffer
                    val start = buffer.position()
                    for (row in 0 until image.height) {
                        val base = start + row * y.rowStride
                        if (y.pixelStride == 1) {
                            buffer.position(base)
                            buffer.get(bytes, row * image.width, image.width)
                        } else {
                            for (x in 0 until image.width) {
                                bytes[row * image.width + x] = buffer[base + x * y.pixelStride]
                            }
                        }
                    }
                    readInvitation(bytes, image.width, image.height)?.let { finish(it) }
                } finally { bytes.fill(0) }
            }
        } catch (_: Exception) { finish(null) }
    }

    fun transform() {
        val buffer = size ?: return
        if (closed.get() || preview.width <= 0 || preview.height <= 0) return
        preview.setTransform(cameraTransform(buffer, sensor, preview.display?.rotation ?: Surface.ROTATION_0,
            preview.width.toFloat(), preview.height.toFloat()))
    }

    override fun onSurfaceTextureAvailable(surface: SurfaceTexture, width: Int, height: Int) = open(surface)
    override fun onSurfaceTextureSizeChanged(surface: SurfaceTexture, width: Int, height: Int) = transform()
    override fun onSurfaceTextureUpdated(surface: SurfaceTexture) = Unit
    override fun onSurfaceTextureDestroyed(surface: SurfaceTexture): Boolean { close(); return true }

    override fun close() {
        if (!closed.compareAndSet(false, true)) return
        displays?.unregisterDisplayListener(listener)
        preview.surfaceTextureListener = null
        camera.post {
            session?.close()
            device?.close()
            reader?.close()
            surface?.release()
            thread.quitSafely()
        }
    }
}

internal fun readInvitation(luma: ByteArray, width: Int, height: Int): String? {
    val source = PlanarYUVLuminanceSource(luma, width, height, 0, 0, width, height, false)
    return try {
        QRCodeReader().decode(BinaryBitmap(HybridBinarizer(source)), mapOf(DecodeHintType.TRY_HARDER to true)).text
            ?.takeIf { it.length <= 2800 && it.startsWith("nearview://pair/") }
    } catch (_: ReaderException) { null }
}
