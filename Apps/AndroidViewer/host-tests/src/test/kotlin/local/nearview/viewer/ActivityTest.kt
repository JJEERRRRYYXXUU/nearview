package local.nearview.viewer

import android.app.Activity
import android.content.Intent
import android.os.Looper
import android.view.WindowManager
import android.widget.TextView
import android.view.View
import android.view.ViewGroup
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [28, 35], manifest = Config.NONE)
class ActivityTest {
    private fun Activity.text(): List<TextView> {
        fun visit(view: View): List<TextView> = when (view) {
            is TextView -> listOf(view)
            is ViewGroup -> (0 until view.childCount).flatMap { visit(view.getChildAt(it)) }
            else -> emptyList()
        }
        return visit(checkNotNull(findViewById<View>(android.R.id.content)))
    }

    private fun Activity.awaitPage(label: String) {
        repeat(200) {
            shadowOf(Looper.getMainLooper()).idle()
            if (text().any { it.text.toString() == label }) return
            Thread.sleep(10)
        }
        fail("No $label page")
    }

    @Test fun missingKeystoreNeverFallsBackToUnprotectedStorageOrAutoConnect() {
        // The JVM has no Android Keystore. Exercise the actual startup failure,
        // including an untrusted launch URI, reset confirmation and lock cover.
        val launch = Intent(Intent.ACTION_VIEW, android.net.Uri.parse("nearview://pair/not-an-invitation"))
        Robolectric.buildActivity(MainActivity::class.java, launch).setup().use { controller ->
            val app = controller.get()
            val secure = WindowManager.LayoutParams.FLAG_SECURE
            assertEquals(secure, app.window.attributes.flags and secure)
            app.awaitPage("Secure storage unavailable")
            assertFalse(app.text().any { it.text.contains("Connect") })
            app.text().single { it.text.toString() == "Reset options" }.performClick()
            app.awaitPage("Reset this viewer?")
            app.text().single { it.text.toString() == "Cancel" }.performClick()
            app.awaitPage("Secure storage unavailable")
            app.text().single { it.text.toString() == "Retry" }.performClick()
            app.awaitPage("Secure storage unavailable")
            assertTrue(app.noBackupFilesDir.listFiles().orEmpty().isEmpty())
            app.sendBroadcast(Intent(Intent.ACTION_SCREEN_OFF))
            shadowOf(Looper.getMainLooper()).idle()
            assertTrue(app.text().isEmpty())
            controller.pause().stop().restart().start().resume().visible()
            app.awaitPage("Secure storage unavailable")
            controller.pause()
            assertTrue(app.text().isEmpty())
        }
    }

    private fun Activity.tap(label: String) {
        assertTrue(text().filterIsInstance<android.widget.Button>().single { it.text.toString() == label }.performClick())
    }

    @Test
    fun manualReviewAndProtectedRestoreNeverAuthorizeConnections() = TestKeyStore.duringTest {
        Robolectric.buildActivity(MainActivity::class.java).setup().use { controller ->
            val app = controller.get()
            app.awaitPage("Pair a Mac")
            val viewer = app.text().single { it.contentDescription?.startsWith("This viewer,") == true }.text
            app.tap("Enter pairing code")
            app.text().filterIsInstance<android.widget.EditText>().single().setText("nearview://pair/invalid")
            app.tap("Review pairing")
            assertTrue(app.text().any { it.text.startsWith("This code is invalid") })
            // Fresh synthetic invitation with two private choices. Review
            // must not contact either address before an explicit approval.
            val endpoints = listOf("desk.local", "fd12::3")
            val stream = java.io.ByteArrayOutputStream()
            java.io.DataOutputStream(stream).use { out ->
                out.writeByte(1)
                out.writeLong(System.currentTimeMillis() / 1_000 + 100)
                out.writeShort(49514)
                out.write(ByteArray(16) { it.toByte() })
                out.write(ByteArray(24) { (it + 4).toByte() })
                out.writeByte(endpoints.size)
                for (address in endpoints) { out.writeByte(address.length); out.writeBytes(address) }
            }
            val encoded = java.util.Base64.getUrlEncoder().withoutPadding().encodeToString(stream.toByteArray())
            app.text().filterIsInstance<android.widget.EditText>().single().setText("nearview://pair/" + encoded)
            app.tap("Review pairing")
            app.awaitPage("Compare fingerprints")
            assertTrue(app.text().any { it.text.toString() == "UDP port 49514" })
            assertTrue(app.text().any { it.text.toString() == "Codes match · Request pairing" })
            app.tap("Cancel")
            app.awaitPage("Pair a Mac")
            assertFalse(java.io.File(app.noBackupFilesDir, "peer.v1").exists())
            app.tap("Enter host details")
            val fields = app.text().filterIsInstance<android.widget.EditText>()
            assertEquals("49514", fields[1].text.toString())
            fields[0].setText("127.0.0.1")
            fields[2].setText("EFAD 7241 191B AA8C 3095 50DC 174F 9706")
            app.tap("Review pairing")
            assertTrue(app.text().any { it.text.startsWith("Check the private") })
            fields[0].setText("Desk.LOCAL")
            app.tap("Review pairing")
            app.awaitPage("Compare fingerprints")
            val peerFile = java.io.File(app.noBackupFilesDir, "peer.v1")
            assertFalse(peerFile.exists())
            app.tap("Codes match · Save Mac")
            app.awaitPage("Paired Mac")
            assertTrue(app.text().any { it.text.toString() == "desk.local" })
            val encrypted = peerFile.readBytes()
            assertFalse(encrypted.decodeToString().contains("desk.local"))
            assertFalse(encrypted.decodeToString().contains("EFAD"))
            controller.pause().stop()
            assertTrue(app.text().isEmpty())
            controller.restart().start().resume().visible()
            app.awaitPage("Paired Mac")
            assertTrue(app.text().any { it.text.toString() == "Connect in View Only" })
            app.tap("Forget Mac")
            app.tap("Cancel")
            assertTrue(peerFile.exists())
            app.tap("Forget Mac")
            app.tap("Forget Mac")
            app.awaitPage("Pair a Mac")
            assertFalse(peerFile.exists())
            val after = app.text().single { it.contentDescription?.startsWith("This viewer,") == true }.text
            assertEquals(viewer.toString(), after.toString())
            controller.pause().stop()
            // Tampering must not regenerate a key, restore trust or open the network.
            val identity = java.io.File(app.noBackupFilesDir, "identity.v1")
            val broken = identity.readBytes()
            broken[broken.lastIndex] = (broken.last().toInt() xor 1).toByte()
            identity.writeBytes(broken)
            controller.restart().start().resume().visible()
            app.awaitPage("Secure storage unavailable")
            assertArrayEquals(broken, identity.readBytes())
            app.tap("Reset options")
            app.tap("Reset viewer")
            app.awaitPage("Pair a Mac")
            val replacement = app.text().single { it.contentDescription?.startsWith("This viewer,") == true }.text
            assertNotEquals(viewer.toString(), replacement.toString())
        }
    }
}
