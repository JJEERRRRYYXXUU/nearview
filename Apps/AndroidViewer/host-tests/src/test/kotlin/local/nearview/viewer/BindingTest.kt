package local.nearview.viewer

import local.nearview.core.Device
import local.nearview.core.ViewerException
import local.nearview.core.reviewedPeer
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test

class BindingTest {
    @Test fun desktopJnaLoadsTheActualBridgeAndRestoresAnIdentity() {
        Device.generate().use { device ->
            val record = device.recordForKeystore()
            try {
                Device.restore(record).use { copy ->
                    assertEquals(device.fingerprint(), copy.fingerprint())
                }
            } finally {
                record.fill(0)
            }
            val self = reviewedPeer("Desk.LOCAL", 49514u, device.fingerprint())
            assertEquals("desk.local", self.address)
            assertThrows(ViewerException::class.java) {
                device.connect(self, false, false, null)
            }
            assertThrows(ViewerException::class.java) {
                reviewedPeer("127.0.0.1", 49514u, device.fingerprint())
            }
        }
    }
}
