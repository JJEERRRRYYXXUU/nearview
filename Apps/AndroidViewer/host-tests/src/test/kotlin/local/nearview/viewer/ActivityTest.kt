package local.nearview.viewer

import android.app.Activity
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import org.junit.Rule
import android.content.Intent
import android.os.Looper
import android.view.WindowManager
import android.widget.TextView
import android.view.View
import android.view.ViewGroup
import java.io.File
import local.nearview.core.ViewerException
import local.nearview.core.peerPreviewAt
import local.nearview.core.peerTarget
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [28, 29, 35], manifest = Config.NONE, qualifiers = "w390dp-h844dp-mdpi")
class ActivityTest {
    @get:Rule val compose = createEmptyComposeRule()

    private fun settings() {
        compose.onNodeWithContentDescription("Settings and relays").performClick()
        compose.waitForIdle()
    }

    private fun Activity.viewerCode(): String {
        tap("Enter Manually")
        val code = text().single { it.contentDescription?.startsWith("This viewer,") == true }.text.toString()
        text().filterIsInstance<android.widget.Button>().first { it.contentDescription == "Back" }.performClick()
        awaitPage("Pair Computer")
        return code
    }

    @Test fun nativeInvitationAndSavedTargetsAgreeWithSwiftAndRust() {
        val corpus = JSONObject(File(checkNotNull(System.getProperty("nearview.vectors"))).readText())
            .getJSONObject("peerV3")
        val now = corpus.getLong("now").toULong()
        val expires = corpus.getLong("expires").toULong()
        val cases = corpus.getJSONArray("valid")
        // Darwin's shared suite hands the actual dark SwiftUI rendering to
        // the production luminance decoder. Its payload is an expired test vector.
        System.getProperty("nearview.hostQR")?.let { file ->
            java.io.DataInputStream(File(file).inputStream()).use { input ->
                val width = input.readInt()
                val height = input.readInt()
                check(width in 440..2048 && height in 440..2048)
                val luma = ByteArray(width * height)
                input.readFully(luma)
                assertEquals(-1, input.read())
                val decoded = checkNotNull(readInvitation(luma, width, height))
                assertEquals(cases.getJSONObject(0).getString("valid") + "?host_platform=windows", decoded)
                val parsed = peerPreviewAt(decoded, now)
                assertEquals(corpus.getString("fingerprint"), parsed.fingerprint)
                assertEquals("windows", parsed.hostPlatform)
            }
        }
        for (i in 0 until cases.length()) {
            val item = cases.getJSONObject(i)
            val uri = item.getString("valid")
            val preview = peerPreviewAt(uri, now)
            assertEquals(corpus.getString("fingerprint"), preview.fingerprint)
            assertEquals("macos", preview.hostPlatform)
            for (platform in HostPlatform.entries) {
                val wire = uri + "?host_platform=" + platform.field
                val qr = com.google.zxing.qrcode.QRCodeWriter().encode(wire, com.google.zxing.BarcodeFormat.QR_CODE, 480, 480)
                val pixels = ByteArray(qr.width * qr.height) { n ->
                    if (qr[n % qr.width, n / qr.width]) 0 else 0xff.toByte()
                }
                val decoded = checkNotNull(readInvitation(pixels, qr.width, qr.height))
                assertEquals(wire, decoded)
                val intake = peerPreviewAt(decoded, now)
                assertEquals(preview.fingerprint, intake.fingerprint)
                assertEquals(platform.field, intake.hostPlatform)
                assertEquals(preview.expires, intake.expires)
            }
            assertEquals(expires, preview.expires)
            assertEquals(item.getString("lan").isNotEmpty(), preview.lan)
            assertEquals(item.getString("relay").isNotEmpty(), preview.relay)
            assertEquals(preview.fingerprint, peerTarget(item.getString("saved")).fingerprint)
            assertThrows(ViewerException::class.java) { peerPreviewAt(uri, expires) }
            assertThrows(ViewerException::class.java) { peerTarget(uri) }
        }
        val multi = JSONObject(File(checkNotNull(System.getProperty("nearview.vectors"))).readText())
            .getJSONObject("peerV4")
        val preview = peerPreviewAt(multi.getString("valid"), now)
        val origins = multi.getJSONArray("origins")
        assertEquals((0 until origins.length()).map { origins.getString(it) }, preview.customRelays)
        val saved = peerTarget(multi.getString("saved"))
        assertTrue(saved.direct)
        assertEquals(corpus.getString("fingerprint"), saved.fingerprint)
        assertThrows(ViewerException::class.java) { peerPreviewAt(multi.getString("valid"), expires) }
        val invalid = corpus.getJSONArray("invalid")
        for (i in 0 until invalid.length()) {
            assertThrows(ViewerException::class.java) { peerPreviewAt(invalid.getString(i), now) }
        }
    }

    private fun Activity.text(root: View = findViewById(android.R.id.content)): List<TextView> {
        fun visit(view: View): List<TextView> = when (view) {
            is TextView -> listOf(view)
            is ViewGroup -> (0 until view.childCount).flatMap { visit(view.getChildAt(it)) }
            else -> emptyList()
        }
        return visit(root)
    }

    private fun Activity.verifyIds(host: String, viewer: String) {
        tap("Verify ID")
        compose.onNodeWithText("Done").assertExists()
        compose.waitForIdle()
        val dialog = checkNotNull(org.robolectric.shadows.ShadowDialog.getLatestDialog())
        val labels = text(checkNotNull(dialog.window).decorView)
        fun shown(role: String) = labels.single { it.contentDescription?.startsWith("$role,") == true }
            .text.toString().replace('\n', ' ')
        try {
            assertTrue("Wrong computer identity", shown("Windows PC") == host)
            assertTrue("Wrong viewer identity", shown("This viewer") == viewer.replace('\n', ' '))
        } finally {
            tap("Done")
            compose.waitForIdle()
        }
    }

    private fun Activity.awaitPage(label: String) {
        repeat(200) {
            shadowOf(Looper.getMainLooper()).idle()
            if (text().any { it.text.toString() == label }) return
            if (label == "Pair Computer" || label == "Saved Computers") {
                if (compose.onAllNodesWithText(label).fetchSemanticsNodes(atLeastOneRootRequired = false).isNotEmpty()) return
            }
            Thread.sleep(10)
        }
        fail("No $label page")
    }

    @Test fun lateKeyguardAndFoldDisplayWakeKeepTheCoverUntilUnlocked() = TestKeyStore.duringTest {
        Robolectric.buildActivity(MainActivity::class.java).setup().use { controller ->
            val app = controller.get()
            val keyguard = shadowOf(app.getSystemService(android.app.KeyguardManager::class.java)!!)
            val loop = shadowOf(Looper.getMainLooper())
            app.awaitPage("Pair Computer")
            keyguard.setKeyguardLocked(true)
            try {
                app.sendBroadcast(Intent(Intent.ACTION_SCREEN_OFF))
                loop.idle()
                app.sendBroadcast(Intent(Intent.ACTION_SCREEN_ON))
                loop.idleFor(390, java.util.concurrent.TimeUnit.MILLISECONDS)
                assertTrue(app.text().isEmpty())
                compose.onAllNodesWithText("Pair Computer").assertCountEquals(0)
            } finally {
                keyguard.setKeyguardLocked(false)
            }
            // No USER_PRESENT broadcast, no Activity restart.
            loop.idleFor(960, java.util.concurrent.TimeUnit.MILLISECONDS)
            app.awaitPage("Pair Computer")
            assertSame(app, controller.get())
            controller.pause()
            app.sendBroadcast(Intent(Intent.ACTION_SCREEN_ON))
            loop.idleFor(3000, java.util.concurrent.TimeUnit.MILLISECONDS)
            assertTrue(app.text().isEmpty())
        }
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
        val button = text().filterIsInstance<android.widget.Button>().singleOrNull { it.text.toString() == label }
        if (button == null) {
            compose.onNodeWithText(label).performScrollTo().performClick()
            return
        }
        val clicked = button.performClick()
        if (button is android.widget.RadioButton) assertTrue(button.isChecked) else assertTrue(clicked)
    }

    @Test
    fun manualReviewAndProtectedRestoreNeverAuthorizeConnections() = TestKeyStore.duringTest {
        Robolectric.buildActivity(MainActivity::class.java).setup().use { controller ->
            val app = controller.get()
            app.awaitPage("Pair Computer")
            val viewer = app.viewerCode()
            shadowOf(app.packageManager).setSystemFeature(android.content.pm.PackageManager.FEATURE_CAMERA_ANY, false)
            app.tap("Scan QR")
            compose.onNodeWithText("Camera unavailable.", substring = true).assertIsDisplayed()
            app.tap("Paste Code")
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
            app.awaitPage("Pair Computer")
            assertFalse(java.io.File(app.noBackupFilesDir, "peer.v1").exists())
            app.tap("Enter Manually")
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
            app.tap("Codes match · Save Computer")
            app.awaitPage("Saved Computers")
            compose.onNodeWithContentDescription("Preferred route, Wi-Fi").assertExists()
            val saved = Vault(app)
            val selected = checkNotNull(saved.peer())
            assertEquals("desk.local", selected.address)
            app.tap("Scan QR")
            compose.onNodeWithText("Camera unavailable.", substring = true).assertIsDisplayed()
            assertEquals(selected, saved.peer())
            app.tap("Paste Code")
            val offerField = app.text().filterIsInstance<android.widget.EditText>().single()
            offerField.setText("nearview://pair/invalid")
            app.tap("Review pairing")
            assertEquals(selected, saved.peer())
            offerField.setText("  nearview://pair/" + encoded + "?host_platform=linux  ")
            app.tap("Review pairing")
            app.awaitPage("Compare fingerprints")
            assertTrue(app.text().any { it.contentDescription?.startsWith("Linux PC,") == true })
            app.tap("Codes match · Request pairing")
            app.awaitPage("Replace saved computer?")
            app.tap("Cancel")
            app.awaitPage("Saved Computers")
            assertEquals(selected, saved.peer())
            assertThrows(IllegalStateException::class.java) { saved.remember(selected) }
            assertEquals(selected, saved.peer())
            saved.updatePresentation(selected, SavedComputer("Studio", local.nearview.core.PeerRoute.LAN, HostPlatform.WINDOWS))
            assertEquals(HostPlatform.WINDOWS, saved.presentation().platform)
            val encrypted = peerFile.readBytes()
            assertFalse(encrypted.decodeToString().contains("desk.local"))
            assertFalse(encrypted.decodeToString().contains("Studio"))
            assertFalse(encrypted.decodeToString().contains("EFAD"))
            controller.pause().stop()
            assertTrue(app.text().isEmpty())
            controller.restart().start().resume().visible()
            app.awaitPage("Saved Computers")
            compose.onNodeWithText("Connect").assertExists()
            compose.onNodeWithText("Studio").assertExists()
            compose.onNodeWithText("Windows PC").assertExists()
            compose.onNodeWithContentDescription("Last connection, Wi-Fi").assertExists()
            app.verifyIds(checkNotNull(Vault(app).peer()).fingerprint, viewer)
            settings()
            app.tap("Forget Computer")
            app.tap("Cancel")
            assertTrue(peerFile.exists())
            settings()
            app.tap("Forget Computer")
            app.tap("Forget Computer")
            app.awaitPage("Pair Computer")
            assertFalse(peerFile.exists())
            val after = app.viewerCode()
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
            app.awaitPage("Pair Computer")
            val replacement = app.viewerCode()
            assertNotEquals(viewer.toString(), replacement.toString())
        }
    }

    private fun Activity.reviewDirect(code: String) {
        tap("Paste Code")
        text().filterIsInstance<android.widget.EditText>().single().setText(code)
        tap("Review pairing")
        awaitPage("Compare fingerprints")
        tap("Direct only")
        tap("Codes match · Request pairing")
        awaitPage("Approve on Host")
    }

    @Test fun nativeEnrollmentRequiresApprovalAndRestoresOnlyTheSealedDestination() =
        exerciseEnrollment("android_phone")

    @Test
    @Config(qualifiers = "sw800dp-w1280dp-h800dp-mdpi")
    fun tabletEnrollmentPresentsADeviceHintOverTheSameAuthenticatedChannel() =
        exerciseEnrollment("android_tablet")

    private fun exerciseEnrollment(kind: String) = TestKeyStore.duringTest {
        val host = local.nearview.core.PeerKey.generate()
        host.use {
            Robolectric.buildActivity(MainActivity::class.java).setup().use { controller ->
                val app = controller.get()
                app.awaitPage("Pair Computer")
                val vault = Vault(app)
                val viewer = vault.endpointKey().use { key -> key.fingerprint() }
                val peerFile = java.io.File(app.noBackupFilesDir, "peer.v1")
                app.tap("Paste Code")
                app.text().filterIsInstance<android.widget.EditText>().single().setText("nearview://pair/3/broken")
                app.tap("Review pairing")
                assertTrue(app.text().any { it.text.startsWith("This code is invalid") })
                app.text().filterIsInstance<android.widget.Button>().first { it.contentDescription == "Back" }.performClick()
                app.awaitPage("Pair Computer")
                repeat(2) { attempt ->
                    host.enrollment("direct_only").use { server ->
                        try {
                            val code = server.issue() + "?host_platform=windows"
                            val request = java.util.concurrent.CompletableFuture.supplyAsync { server.request() }
                            app.reviewDirect(code)
                            request.get(8, java.util.concurrent.TimeUnit.SECONDS).use { pending ->
                                assertTrue(pending.current())
                                assertTrue(viewer == pending.peer().fingerprint)
                                assertEquals(kind, pending.viewerKind())
                                assertFalse(peerFile.exists())
                                if (attempt == 0) {
                                    app.tap("Cancel")
                                    pending.deny()
                                    app.awaitPage("Pair Computer")
                                    assertFalse(peerFile.exists())
                                } else {
                                    pending.approve()
                                    app.awaitPage("Saved Computers")
                                    assertEquals(HostPlatform.WINDOWS, vault.presentation().platform)
                                    compose.onNodeWithText("Windows PC").assertExists()
                                    compose.onNodeWithText("Connect").assertExists()
                                    val peer = checkNotNull(vault.peer())
                                    assertTrue(peer.direct && peer.fingerprint == host.fingerprint())
                                    app.verifyIds(host.fingerprint(), viewer)
                                    val raw = peerFile.readBytes().decodeToString()
                                    assertFalse(raw.contains(peer.address) || raw.contains(peer.fingerprint))
                                    assertFalse(raw.contains(code) || raw.contains("direct_only"))
                                    assertFalse(app.text().any { it.text.contains(peer.address) })
                                }
                            }
                        } finally {
                            server.shutdown()
                        }
                    }
                }
                settings()
                app.tap("Relay Settings · Direct only")
                app.tap("Custom Relays")
                val input = app.text().filterIsInstance<android.widget.EditText>().single()
                input.setText("https://relay.invalid/path?secret")
                app.tap("Save")
                assertEquals("direct_only", vault.policy())
                input.setText("https://relay.invalid")
                app.tap("Save")
                app.awaitPage("Saved Computers")
                assertEquals("https://relay.invalid", vault.policy())
                controller.pause().stop().restart().start().resume().visible()
                app.awaitPage("Saved Computers")
                app.verifyIds(host.fingerprint(), viewer)
                settings()
                compose.onNodeWithText("Relay Settings · Custom Relays").assertExists()
                assertTrue(viewer == vault.endpointKey().use { key -> key.fingerprint() })
                assertFalse(app.text().any { it.text.contains("relay.invalid") })
                app.tap("Forget Computer")
                app.tap("Forget Computer")
                app.awaitPage("Pair Computer")
                assertFalse(peerFile.exists())
                assertEquals("auto", vault.policy())
                assertTrue(viewer == vault.endpointKey().use { key -> key.fingerprint() })
            }
        }
    }

    @Test fun defaultNetworkChangesTriggerReprobeOnlyWhileWatching() {
        Robolectric.buildActivity(Activity::class.java).setup().use { controller ->
            val app = controller.get()
            val manager = app.getSystemService(android.net.ConnectivityManager::class.java)!!
            val shadow = shadowOf(manager)
            val permission = android.Manifest.permission.ACCESS_NETWORK_STATE
            shadowOf(app.application).denyPermissions(permission)
            val previous = shadow.networkCallbacks.toSet()
            var changes = 0
            PathWatch(app) { changes++ }.use { assertEquals(previous, shadow.networkCallbacks.toSet()) }
            shadowOf(app.application).grantPermissions(permission)
            val watch = PathWatch(app) { changes++ }
            val callback = (shadow.networkCallbacks.toSet() - previous).single()
            val network = org.robolectric.shadows.ShadowNetwork.newInstance(9)
            callback.onAvailable(network)
            callback.onLinkPropertiesChanged(network, android.net.LinkProperties())
            callback.onLost(network)
            assertEquals(3, changes)
            watch.close()
            watch.close()
            callback.onAvailable(network)
            assertEquals(3, changes)
            assertEquals(previous, shadow.networkCallbacks.toSet())
        }
    }
}
