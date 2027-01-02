package local.nearview.viewer

import com.google.zxing.BarcodeFormat
import com.google.zxing.qrcode.QRCodeWriter
import java.nio.ByteOrder
import org.junit.Assert.*
import org.junit.Test

class MediaPolicyTest {
    @Test fun nearbyPlatformsAreHintsForALocalAddressOnly() {
        val address = java.net.InetAddress.getByAddress(byteArrayOf(10, 2, 3, 4))
        val fields = mapOf("v" to "1".toByteArray(), "ip" to "10.2.3.4".toByteArray())
        fun read(data: Map<String, ByteArray> = fields, port: Int = 49514) =
            NearbyComputer.read(port, listOf(address), data)
        assertEquals("Mac", read()?.platform?.title)
        for ((raw, title) in mapOf("macos" to "Mac", "linux" to "Linux PC", "windows" to "Windows PC", "unknown" to "Computer")) {
            assertEquals(title, read(fields + ("host_platform" to raw.toByteArray()))?.platform?.title)
        }
        assertNull(read(fields + ("ip" to "10.2.3.5".toByteArray())))
        assertNull(read(fields + ("host_platform" to "bogus".toByteArray())))
        assertNull(read(fields + ("pin" to "bogus".toByteArray())))
        val pc = fields + ("host_platform" to "windows".toByteArray())
        for (port in listOf(48515, 49515)) {
            assertEquals(HostPlatform.WINDOWS, read(pc, port)?.platform)
            assertNull(read(port = port))
            assertNull(read(fields + ("host_platform" to "macos".toByteArray()), port))
        }
        assertNull(read(pc, 48516))
        assertNull(read(pc, 49516))
        assertNull(read(port = 80))
        assertNull(NearbyComputer.read(49514, emptyList(), fields))
    }

    @Test fun legacyHardwarePolicyRejectsSoftwareAndUnknownCodecs() {
        assertTrue(DecoderPolicy.legacyHardware("OMX.qcom.video.decoder.avc"))
        assertTrue(DecoderPolicy.legacyHardware("OMX.Exynos.HEVC.Decoder"))
        for (codec in listOf("OMX.google.h264.decoder", "c2.android.hevc.decoder", "unknown",
            "omx.qcom.video.decoder.avc.secure", "omx.qcom.video.sw.decoder", "OMX.ffmpeg.decoder")) {
            assertFalse(codec, DecoderPolicy.legacyHardware(codec))
        }
        assertTrue(DecoderPolicy.latencySwitch("vendor.qti-ext-dec-low-latency.enable"))
        assertFalse(DecoderPolicy.latencySwitch("vendor.qti-ext-dec-low-latency.disable"))
        assertFalse(DecoderPolicy.latencySwitch("vendor.anything"))
    }

    @Test fun rawOpusHasTheExactStereoIdentificationAndTimebase() {
        val head = OpusConfig.header()
        assertEquals(19, head.remaining())
        assertEquals(ByteOrder.LITTLE_ENDIAN, head.order())
        val magic = ByteArray(8)
        head.get(magic)
        assertEquals("OpusHead", magic.decodeToString())
        assertEquals(1, head.get().toInt())
        assertEquals(2, head.get().toInt())
        assertEquals(0, head.short.toInt())
        assertEquals(48_000, head.int)
        assertEquals(0, head.short.toInt())
        assertEquals(0, head.get().toInt())
        assertEquals(80_000_000L, OpusConfig.nanoseconds(80_000_000).order(ByteOrder.nativeOrder()).long)
        assertEquals(1920, OpusConfig.BLOCK_BYTES)
    }

    @Test fun cameraRecognizesOnlyBoundedNearviewQrBeforeTheCoreValidatesItsContents() {
        fun read(payload: String): String? {
            val qr = QRCodeWriter().encode(payload, BarcodeFormat.QR_CODE, 360, 360)
            val data = ByteArray(qr.width * qr.height) { i ->
                if (qr.get(i % qr.width, i / qr.width)) 0 else 0xff.toByte()
            }
            return readInvitation(data, qr.width, qr.height)
        }
        val candidate = "nearview://pair/example"
        assertEquals(candidate, read(candidate))
        assertNull(read("https://example.invalid/pair"))
        assertNull(read("nearview://other/example"))
        assertNull(read("nearview://pair/" + "x".repeat(2790)))
    }
    @Test fun switchingExistingSinksIsDetectedOnceWithoutRestartingOnFirstRoute() {
        val route = OutputRoute()
        assertFalse(route.switched(null))
        assertFalse(route.switched(1))
        assertFalse(route.switched(1))
        assertFalse(route.switched(null))
        assertTrue(route.switched(2))
        assertFalse(route.switched(2))
        assertTrue(route.switched(1))
    }
}