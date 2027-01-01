package local.nearview.viewer

import android.content.pm.ActivityInfo
import android.content.res.Configuration
import android.os.Looper
import android.view.WindowManager
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import java.lang.reflect.Proxy
import local.nearview.core.Device
import local.nearview.core.Peer
import local.nearview.core.PeerKey
import local.nearview.core.SessionEvent
import local.nearview.core.SessionInterface
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

// Keep Android's SurfaceHolder instead of Robolectric's stub, which
// always returns null for the surface and frame.
@org.robolectric.annotation.Implements(android.view.SurfaceView::class)
class PlatformSurface : org.robolectric.shadows.ShadowView()

/** The real Activity, manifest and session layout, with a dormant worker
 * standing in for hardware decode and transport on this desktop JVM. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w390dp-h844dp-mdpi", shadows = [PlatformSurface::class])
class OrientationTest {
    @get:Rule val compose = createEmptyComposeRule()

    @Test fun rotateKeepsWorkerSurfaceAndGrantUntilBackground() = TestKeyStore.duringTest {
        val target = Peer("desk.local", 49514u, "EFAD 7241 191B AA8C 3095 50DC 174F 9706")
        Robolectric.buildActivity(MainActivity::class.java).use { controller ->
            val app = controller.create().get()
            val vault = Vault(app)
            vault.device().close()
            vault.remember(target)
            controller.start().resume().visible()
            compose.waitUntil(5000) {
                shadowOf(Looper.getMainLooper()).idle()
                compose.onAllNodesWithText("Saved Computers").fetchSemanticsNodes(atLeastOneRootRequired = false).isNotEmpty()
            }
            fun field(name: String) = MainActivity::class.java.getDeclaredField(name).apply { isAccessible = true }
            val start = MainActivity::class.java.declaredMethods.single { it.name.startsWith("start-") &&
                it.parameterTypes.firstOrNull() == Peer::class.java && it.parameterCount == 3 }
            start.isAccessible = true
            // Leave the actual network startup pending for longer than the
            // test. The concrete, idle worker below owns the same surface.
            start.invoke(app, target, null, 120_000L)
            val page = field("stage").get(app) as SessionScreen
            val surface = page.screen.holder.surface
            val worker = ViewerWorker(app, field("device").get(app) as Device, target,
                field("key").get(app) as PeerKey, "auto", surface, null, true, false, 1u) { _, _ -> }
            field("worker").set(app, worker)
            val calls = mutableListOf<String>()
            val wire = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SessionInterface::class.java)) { _, method, _ ->
                calls += method.name.substringBefore('-')
                null
            } as SessionInterface
            val controls = Controls(wire)
            page.attached(controls, SessionEvent.Connected(2476u, 1600u, 1u, true, true))
            page.reflect(SessionEvent.Access(42u, emptyList(), false, true))
            val creation = field("generation").getLong(app)
            val config = Configuration(app.resources.configuration)
            page.rotate()
            assertEquals(ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE, app.requestedOrientation)
            controller.configurationChange(Configuration(config).apply {
                orientation = Configuration.ORIENTATION_LANDSCAPE
                screenWidthDp = config.screenHeightDp
                screenHeightDp = config.screenWidthDp
            })
            assertSame(app, controller.get())
            assertSame(page, field("stage").get(app))
            assertSame(surface, page.screen.holder.surface)
            assertSame(worker, field("worker").get(app))
            assertEquals(creation, field("generation").getLong(app))
            assertEquals(42uL, controls.grant)
            assertTrue(controls.interactive)
            assertEquals(WindowManager.LayoutParams.SOFT_INPUT_ADJUST_NOTHING,
                app.window.attributes.softInputMode and WindowManager.LayoutParams.SOFT_INPUT_MASK_ADJUST)
            // A fold, smaller split and DeX-style display move can
            // combine several config flags. None replaces the worker or
            // changes grant identity. A key held during a focus change
            // is released even though the visible decoder keeps running.
            val frame = field("frame").get(app) as android.widget.FrameLayout
            for ((w, h, dpi) in listOf(Triple(850, 940, 160), Triple(375, 780, 160), Triple(1024, 702, 240))) {
                controller.configurationChange(Configuration(app.resources.configuration).apply {
                    screenWidthDp = w
                    screenHeightDp = h
                    smallestScreenWidthDp = minOf(w, h)
                    densityDpi = dpi
                    orientation = if (w > h) Configuration.ORIENTATION_LANDSCAPE else Configuration.ORIENTATION_PORTRAIT
                    screenLayout = (screenLayout and Configuration.SCREENLAYOUT_SIZE_MASK.inv()) or
                        (if (w >= 600) Configuration.SCREENLAYOUT_SIZE_LARGE else Configuration.SCREENLAYOUT_SIZE_NORMAL)
                    keyboard = if (w >= 600) Configuration.KEYBOARD_QWERTY else Configuration.KEYBOARD_NOKEYS
                    keyboardHidden = if (w >= 600) Configuration.KEYBOARDHIDDEN_NO else Configuration.KEYBOARDHIDDEN_YES
                    navigation = if (w >= 600) Configuration.NAVIGATION_TRACKBALL else Configuration.NAVIGATION_NONAV
                })
                assertSame(app, controller.get())
                assertSame(page, field("stage").get(app))
                assertSame(surface, page.screen.holder.surface)
                assertSame(worker, field("worker").get(app))
                assertEquals(creation, field("generation").getLong(app))
                assertEquals(42uL, controls.grant)
            }
            assertTrue(controls.hardware(224, true) && controls.button(2, true))
            app.onWindowFocusChanged(false)
            assertEquals("releaseHeld", calls.last())
            assertFalse(page.keyboardOpen)
            assertTrue(controls.interactive)
            app.onWindowFocusChanged(true)
            shadowOf(app).setInMultiWindowMode(true)
            controller.pause()
            assertNotNull(frame.foreground)
            assertTrue(worker.muted)
            assertSame(worker, field("worker").get(app))
            assertSame(surface, page.screen.holder.surface)
            controller.resume()
            assertNull(frame.foreground)
            assertFalse(worker.muted)
            assertEquals(42uL, controls.grant)
            shadowOf(app).setInMultiWindowMode(false)
            page.openKeyboard()
            page.latch(227, 100)
            page.latch(227, 150)
            assertEquals(true, page.sticky[227])
            controller.pause()
            assertNull(field("stage").get(app))
            assertNull(field("worker").get(app))
            assertFalse(controls.interactive || page.keyboardOpen)
            assertTrue(page.sticky.isEmpty())
            assertEquals("releaseHeld", calls.last())
            compose.waitForIdle()
        }
    }
}
