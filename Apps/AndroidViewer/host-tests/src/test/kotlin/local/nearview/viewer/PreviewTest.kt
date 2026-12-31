package local.nearview.viewer

import android.app.Activity
import android.content.ContextWrapper
import android.widget.FrameLayout
import androidx.activity.ComponentActivity
import androidx.compose.ui.platform.ComposeView
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.compose.ui.unit.dp
import org.junit.Rule
import android.graphics.Bitmap
import android.graphics.Canvas
import android.view.View
import android.view.KeyEvent
import android.view.InputDevice
import android.view.ViewGroup
import android.widget.Button
import android.widget.EditText
import android.widget.TextView
import java.io.File
import local.nearview.core.Peer
import local.nearview.core.PeerPath
import local.nearview.core.PeerRoute
import local.nearview.core.SessionEvent
import local.nearview.core.SessionInterface
import java.lang.reflect.Proxy
import android.content.res.Configuration
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

private fun View.nodes(): List<View> = listOf(this) + if (this is ViewGroup) {
    (0 until childCount).flatMap { getChildAt(it).nodes() }
} else emptyList()
private fun contrast(view: TextView, background: Int): Double {
    val fg = android.graphics.Color.luminance(view.currentTextColor).toDouble()
    val bg = android.graphics.Color.luminance(background).toDouble()
    return (maxOf(fg, bg) + 0.05) / (minOf(fg, bg) + 0.05)
}
private fun View.button(text: String) = nodes().filterIsInstance<Button>().single { it.text.toString() == text }

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], manifest = Config.NONE, qualifiers = "w900dp-h1024dp-mdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class PreviewTest {
    @get:Rule val compose = createEmptyComposeRule()

    private fun withViewer(test: (ComponentActivity) -> Unit) {
        Robolectric.buildActivity(ComponentActivity::class.java).setup().use { controller ->
            val activity = controller.get()
            try {
                test(activity)
            } finally {
                // Detach Compose while the Activity still owns a live frame
                // clock. Native graphics otherwise retains pending layouts.
                activity.setContentView(View(activity))
                compose.waitForIdle()
            }
        }
    }

    private fun click(label: String) = compose.onNodeWithText(label).performClick()
    private fun control(name: String) = compose.onNodeWithContentDescription(name, substring = true)

    private fun home(ui: Ui, peer: Peer? = null, policy: String = "auto", tap: (String) -> Unit = {}) =
        ViewerHome(ui, code, peer, policy = policy, scan = { tap("C") }, paste = { tap("P") }, manual = { tap("M") },
            connect = { tap("Connect") }, forget = { tap("Forget") }, relays = { tap("Relays") },
            save = { _, _, _ -> tap("Save") }).view()

    private fun attach(view: View, width: Int, height: Int) {
        var activity = view.context
        while (activity is ContextWrapper && activity !is Activity) activity = activity.baseContext
        val size = FrameLayout.LayoutParams(width, height)
        if (!view.isAttachedToWindow) (activity as Activity).setContentView(view, size)
        else view.layoutParams = size
        // SurfaceView and ComposeView share an attached Android window.
        // The desktop runner has no hardware compositor to schedule draws.
        repeat(3) {
            org.robolectric.Shadows.shadowOf(android.os.Looper.getMainLooper()).idle()
            compose.mainClock.advanceTimeByFrame()
            view.measure(View.MeasureSpec.makeMeasureSpec(width, View.MeasureSpec.EXACTLY),
                View.MeasureSpec.makeMeasureSpec(height, View.MeasureSpec.EXACTLY))
            view.layout(0, 0, width, height)
        }
        compose.waitForIdle()
    }
    private val code = "EFAD 7241 191B AA8C 3095 50DC 174F 9706"
    private fun capture(view: View, w: Int, h: Int, name: String) {
        val width = view.context.dp(w)
        val height = view.context.dp(h)
        if (view.nodes().any { it is ComposeView }) attach(view, width, height)
        // Standalone Android roots have no ViewRootImpl to schedule subsequent
        // layouts after a change in the available width or a toolbar rebuild.
        repeat(3) {
            view.nodes().forEach { it.forceLayout() }
            view.measure(View.MeasureSpec.makeMeasureSpec(width, View.MeasureSpec.EXACTLY),
                View.MeasureSpec.makeMeasureSpec(height, View.MeasureSpec.EXACTLY))
            view.layout(0, 0, width, height)
        }
        view.nodes().forEach { it.jumpDrawablesToCurrentState() }
        val image = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
        view.draw(Canvas(image))
        val dir = File(System.getProperty("nearview.captures")!!).apply { mkdirs() }
        File(dir, "$name.png").outputStream().use { image.compress(Bitmap.CompressFormat.PNG, 100, it) }
        image.recycle()
        fun visible(v: View): Boolean = v.visibility == View.VISIBLE && ((v.parent as? View)?.let(::visible) ?: true)
        view.nodes().filterIsInstance<Button>().filter(::visible).forEach { button ->
            assertTrue("Short target " + button.text + " (" + button.measuredHeight + ")", button.measuredHeight >= button.context.dp(48))
            assertTrue("Narrow target " + button.text, button.measuredWidth >= button.context.dp(48))
            val node = button.createAccessibilityNodeInfo()
            assertTrue("No spoken label: " + button.text, !node.contentDescription.isNullOrBlank() || !node.text.isNullOrBlank())
            if (button is android.widget.CompoundButton) {
                assertTrue("Low contrast " + button.text, contrast(button, Palette(button.context).base) > 4.5)
                assertTrue(node.isCheckable)
                assertEquals(button.isChecked, node.isChecked)
            }
            assertTrue(button.isFocusable)
        }
    }

    @Test fun pairingButtonsAreDistinctAndManualDataIsLocal() {
        withViewer { activity ->
            val pages = PairPages(Ui(activity))
            var taps = ""
            val welcome = home(Ui(activity)) { taps += it }
            capture(welcome, 390, 820, "pair")
            click("Scan QR to Pair")
            click("Paste pairing URI")
            click("Enter host details")
            assertEquals("CPM", taps)
            val manual = pages.entry(true, {}) { _, _, _ -> false }
            capture(manual, 390, 760, "manual")
            assertTrue(manual.nodes().filterIsInstance<EditText>().all { !it.isSaveEnabled })
            manual.button("Review pairing").performClick()
            assertTrue(manual.nodes().filterIsInstance<TextView>().any { it.text.startsWith("Check the private") })
            var target = ""
            val review = pages.review(local.nearview.core.InvitationPreview(
                listOf("workstation.local", "fd12::3"), 49514u, code, 1u), code.reversed(), true, {}) { target = it }
            val choices = review.nodes().filterIsInstance<android.widget.RadioButton>()
            assertTrue(choices.first().isChecked)
            choices.last().performClick()
            assertFalse(choices.first().isChecked)
            assertTrue(choices.last().isChecked)
            capture(review, 390, 780, "review")
            review.button("Codes match · Request pairing").performClick()
            assertEquals("fd12::3", target)
            val paired = home(Ui(activity), Peer("workstation.local", 49514u, code)) { taps += it }
            capture(paired, 390, 820, "paired")
            click("Connect")
            assertEquals("CPMConnect", taps)
        }
    }

    @Test fun roleButtonRequiresMacApprovalAndResumesFromPausedGrant() {
        withViewer { activity ->
            val calls = mutableListOf<String>()
            val session = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SessionInterface::class.java)) { _, method, _ ->
                calls += method.name.substringBefore('-')
                null
            } as SessionInterface
            val page = SessionScreen(Ui(activity), {}, {}, {}, {})
            page.attached(Controls(session), SessionEvent.Connected(960u, 540u, 1u, false, true))
            attach(page.root, 390, 820)
            control("Approve on Mac").assertIsNotEnabled()
            var epoch = 17uL
            page.reflect(SessionEvent.Access(epoch, emptyList(), false, true))
            repeat(5) {
                click("Interactive")
                compose.onNodeWithText("View Only").assertIsNotEnabled()
                assertFalse(page.screen.isClickable)
                page.reflect(SessionEvent.Access(++epoch, emptyList(), true, true))
                click("View Only")
                page.reflect(SessionEvent.Access(++epoch, emptyList(), false, true))
                assertTrue(page.screen.isClickable)
            }
            page.reflect(SessionEvent.Access(0u, emptyList(), false, false))
            control("Approve on Mac").assertIsNotEnabled()
            assertFalse(page.screen.isClickable)
            assertEquals(10, calls.count { it == "setInputEnabled" })
        }
    }

    @Test fun surfaceFitSurvivesControlAndPointerChanges() {
        withViewer { activity ->
            val session = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SessionInterface::class.java)) { _, _, _ ->
                null
            } as SessionInterface
            for ((width, height, tall) in listOf(Triple(390, 820, false), Triple(820, 390, false),
                                                 Triple(390, 820, true), Triple(820, 390, true))) {
                val page = SessionScreen(Ui(activity), {}, {}, {}, {})
                val source = if (tall) SessionEvent.Connected(1080u, 1920u, 1u, false, true)
                             else SessionEvent.Connected(1920u, 1080u, 1u, false, true)
                page.attached(Controls(session), source)
                val original = page.screen
                fun dimensions(mode: String): Pair<Int, Int> {
                    capture(page.root, width, height, "surface-$width-$tall-$mode")
                    assertSame(original, page.screen)
                    assertEquals(width, page.screen.width)
                    assertEquals(height, page.screen.height)
                    return page.screen.width to page.screen.height
                }
                val before = dimensions("locked")
                page.reflect(SessionEvent.Access(1uL, emptyList(), false, true))
                assertTrue(page.trackpad)
                click("Trackpad")
                assertEquals(before, dimensions("touch"))
                click("Touch")
                page.reconcile(SessionEvent.Cursor(400000u, 500000u, source.width, source.height, 5u))
                assertEquals(before, dimensions("trackpad"))
                page.expand(true)
                assertEquals(before, dimensions("dev"))
                page.reflect(SessionEvent.Access(2uL, emptyList(), true, true))
                assertEquals(before, dimensions("paused"))
                control("Show session details").performClick()
                compose.onNodeWithText("Control paused").assertExists()
                page.reflect(SessionEvent.Access(0uL, emptyList(), false, false))
                compose.onNodeWithText("Approve on Mac").assertExists()
            }
        }
    }

    @Config(shadows = [PlatformSurface::class])
    @Test fun imeShortcutsComposeAndCollapseKeepOneSecureFullSizeSurface() {
        withViewer { activity ->
            val app = activity
            val calls = mutableListOf<Pair<String, List<Any?>>>()
            val session = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SessionInterface::class.java)) { _, method, args ->
                calls += method.name.substringBefore('-') to args.orEmpty().toList()
                null
            } as SessionInterface
            val input = Controls(session)
            val page = SessionScreen(Ui(app), {}, {}, {}, { fail(it) })
            page.attached(input, SessionEvent.Connected(2476u, 1600u, 1u, false, true))
            page.reflect(SessionEvent.Access(7u, emptyList(), false, true))
            val holder = page.screen.holder
            val surface = holder.surface
            val safe = androidx.core.graphics.Insets.of(0, 24, 0, 16)
            fun frame(name: String, width: Int = 390, height: Int = 820) {
                capture(page.root, width, height, name)
                assertSame(holder, page.screen.holder)
                assertSame(surface, page.screen.holder.surface)
                assertEquals(width, page.screen.measuredWidth)
                assertEquals(height, page.screen.measuredHeight)
                // Robolectric has no SurfaceFlinger. Inspect the framework
                // SurfaceView's real SurfaceHolder.setFixedSize request.
                val requestedWidth = org.robolectric.util.ReflectionHelpers.getField<Int>(page.screen, "mRequestedWidth")
                val requestedHeight = org.robolectric.util.ReflectionHelpers.getField<Int>(page.screen, "mRequestedHeight")
                assertNotNull(surface)
                assertEquals(width, requestedWidth)
                assertEquals(height, requestedHeight)
                assertEquals(width, page.screen.width)
                assertEquals(height, page.screen.height)
            }
            fun editor() = checkNotNull(page.root.nodes().filterIsInstance<LiveInput>().single()
                .onCreateInputConnection(android.view.inputmethod.EditorInfo()))
            page.insets(safe, 0)
            frame("ready")
            page.toggleHud()
            frame("expanded-hud")
            page.toggleHud()
            page.expand(true)
            frame("expanded-developer")
            page.expand(false)
            page.reflect(SessionEvent.Access(8u, emptyList(), true, true))
            frame("access-paused")
            page.reflect(SessionEvent.Access(9u, emptyList(), false, true))
            frame("access-restored")
            val original = page.screen.translationY
            // Check hit-testing through the full-window Compose overlay.
            val time = android.os.SystemClock.uptimeMillis()
            for (action in 0..1) {
                val tap = android.view.MotionEvent.obtain(time, time + action * 10L, action, 195f, 410f, 0)
                try { assertTrue(page.root.dispatchTouchEvent(tap)) } finally { tap.recycle() }
            }
            org.robolectric.Shadows.shadowOf(android.os.Looper.getMainLooper())
                .idleFor(java.time.Duration.ofMillis(350))
            assertEquals(1, calls.count { it.first == "pointerClick" })
            control("Hide controls").performClick()
            frame("collapsed")
            control("Show controls").performClick()
            control("Keyboard").assertHeightIsAtLeast(48.dp).assertWidthIsAtLeast(48.dp).performClick()
            page.insets(safe, 300)
            frame("live")
            val dismiss = control("Dismiss keyboard").assertHeightIsAtLeast(48.dp).assertWidthIsAtLeast(48.dp)
            val dockBottom = dismiss.getUnclippedBoundsInRoot().bottom
            assertTrue("Dismiss key must clear the IME: $dockBottom", dockBottom in 490.dp..496.dp)
            control("Command, tap once").performClick()
            control("Command, latched").assertIsSelected()
            frame("command")
            val current = editor()
            assertTrue(current.commitText("c", 1))
            assertTrue(page.sticky.isEmpty())
            assertEquals(listOf("modifier", "tapKey", "modifier"), calls.takeLast(3).map { it.first })
            control("Command, tap once").performClick()
            click("Copy")
            assertTrue(page.sticky.isEmpty())
            control("Control, tap once").performClick()
            control("Control, latched").performClick()
            control("Control, locked").assertIsSelected()
            click("Ctrl+L")
            assertEquals(true, page.sticky[224])
            frame("locked")
            control("Control, locked").performClick()
            control("Function keys").performClick()
            click("F1")
            frame("function")
            val initial = calls.count { it.first == "tapKey" }
            compose.onNodeWithText("F1").performTouchInput { down(center) }
            compose.mainClock.advanceTimeBy(760)
            compose.onNodeWithText("F1").performTouchInput { up() }
            compose.waitForIdle()
            val released = calls.count { it.first == "tapKey" }
            assertTrue("Function key did not repeat", released > initial + 1)
            compose.mainClock.advanceTimeBy(300)
            assertEquals(released, calls.count { it.first == "tapKey" })
            control("Function keys").performClick()
            control("Compose or dictate").performClick()
            assertFalse(current.commitText("stale", 1))
            page.changeDraft("x".repeat(8193))
            compose.onNodeWithText("Send").assertIsNotEnabled()
            assertEquals(8193, page.draft.length)
            page.changeDraft("")
            val text = "Hello ✨\n你好"
            compose.onNode(hasSetTextAction()).performTextInput(text)
            compose.onNodeWithText("Line breaks press Return.", substring = true).assertIsDisplayed()
            frame("compose")
            click("Send")
            assertEquals("", page.draft)
            assertEquals("compose", calls.last().first)
            assertEquals(text, calls.last().second.last())
            // Switching back to live input must not let a multiline paste
            // submit a command or discard the previous unsent draft.
            page.changeDraft("Keep this. ")
            control("Live typing").performClick()
            compose.waitForIdle()
            val live = editor()
            val sent = calls.count { it.first == "compose" }
            assertTrue(live.commitText("Check\nthis.", 1))
            compose.waitForIdle()
            assertEquals("Keep this. Check\nthis.", page.draft)
            assertFalse(live.commitText("stale", 1))
            assertEquals(sent, calls.count { it.first == "compose" })
            compose.onNodeWithText("Line breaks press Return.", substring = true).assertIsDisplayed()
            control("Live typing").performClick()
            control("Command, tap once").performClick()
            control("Dismiss keyboard").performClick()
            assertTrue(page.sticky.isEmpty() && !page.keyboardOpen)
            assertEquals("releaseHeld", calls.last().first)
            page.insets(safe, 0)
            compose.mainClock.advanceTimeBy(600)
            frame("restored")
            assertEquals(original, page.screen.translationY, 0.01f)
            control("Rotate to landscape").performClick()
            assertEquals(android.content.pm.ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE,
                app.requestedOrientation)
            page.insets(androidx.core.graphics.Insets.of(28, 0, 0, 12), 0)
            frame("wide", 820, 390)
            assertEquals("Fit", page.zoom)
            control("Keyboard").performClick()
            page.insets(androidx.core.graphics.Insets.of(28, 0, 0, 12), 245)
            control("Command, tap once").performClick()
            frame("wide-ime", 820, 390)
            val previous = editor()
            page.release()
            page.openKeyboard()
            compose.waitForIdle()
            assertFalse(previous.commitText("old keyboard", 1))
            val old = editor()
            control("Command, tap once").performClick()
            page.reflect(SessionEvent.Access(0u, emptyList(), false, false))
            assertTrue(page.sticky.isEmpty() && !page.keyboardOpen && !input.interactive)
            assertFalse(old.commitText("revoked", 1))
            page.insets(androidx.core.graphics.Insets.NONE, 0)
            frame("wide-revoked", 820, 390)
            page.end()
            assertEquals(android.content.pm.ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED, app.requestedOrientation)
        }
    }

    @Test fun externalKeysStayInsideAnApprovedSession() {
        withViewer { activity ->
            val calls = mutableListOf<Pair<String, List<Any?>>>()
            val wire = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SessionInterface::class.java)) { _, method, args ->
                calls += method.name.substringBefore('-') to args.orEmpty().toList()
                null
            } as SessionInterface
            val page = SessionScreen(Ui(activity), {}, {}, {}, {})
            page.attached(Controls(wire), SessionEvent.Connected(960u, 540u, 1u, true, true))
            fun key(code: Int, down: Boolean, repeat: Int = 0, device: Int = 7) = page.hardware(
                KeyEvent(10, 11, if (down) KeyEvent.ACTION_DOWN else KeyEvent.ACTION_UP,
                    code, repeat, 0, device, 0, 0, InputDevice.SOURCE_KEYBOARD))
            assertFalse(key(KeyEvent.KEYCODE_ESCAPE, true))
            page.reflect(SessionEvent.Access(7u, emptyList(), false, true))
            assertFalse(key(KeyEvent.KEYCODE_TAB, true, device = -1))
            assertTrue(calls.isEmpty())
            for (code in listOf(KeyEvent.KEYCODE_META_LEFT, KeyEvent.KEYCODE_F12, KeyEvent.KEYCODE_ESCAPE)) {
                assertTrue(key(code, true))
                assertTrue(key(code, true, repeat = 1))
                assertTrue(key(code, false))
            }
            assertEquals(6, calls.size)
            assertTrue(calls.all { it.first == "hardwareKey" })
            assertEquals(listOf(227,227,69,69,41,41), calls.map { (it.second[1] as Short).toInt() })
            assertEquals(listOf(true,false,true,false,true,false), calls.map { it.second.last() })
            key(KeyEvent.KEYCODE_SHIFT_LEFT, true)
            page.release()
            assertEquals("releaseHeld", calls.last().first)
            page.reflect(SessionEvent.Access(0u, emptyList(), false, true))
            assertFalse(key(KeyEvent.KEYCODE_SHIFT_LEFT, false))
        }
    }

    @Test fun videoReportAndFiveFreshGrantsNeverRestoreHeldInputs() {
        withViewer { activity ->
            val calls = mutableListOf<String>()
            val wire = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SessionInterface::class.java)) { _, method, _ ->
                calls += method.name.substringBefore('-')
                null
            } as SessionInterface
            var prefs = SessionLayout(trackpad = true, dev = true)
            repeat(5) { i ->
                val page = SessionScreen(Ui(activity), {}, {}, {}, {})
                val input = Controls(wire)
                page.restoreLayout(prefs)
                page.pending(true)
                page.attached(input, SessionEvent.Connected(1728u, 1080u, 7u, true, true))
                assertFalse(input.interactive)
                attach(page.root, 390, 820)
                compose.onNodeWithText("Quality").assertDoesNotExist()
                page.quality(SessionEvent.Quality(1u, 2880u, 1800u, 2560u, 1600u, 20u, 3u), true)
                page.rates(true, 7500u, 12000u)
                page.reflect(SessionEvent.Access(i.toULong() + 1uL, emptyList(), false, true))
                assertTrue(input.interactive && input.held.isEmpty())
                control("Trackpad. Switch to Touch").assertExists()
                control("Hide developer keys").assertIsEnabled()
                page.reflect(SessionEvent.Access(i.toULong() + 1uL, listOf(227u), false, true))
                if (i == 0) {
                    capture(page.root, 390, 820, "quality")
                    control("More controls").performClick()
                    control("Video quality. Sharp Text").performClick()
                    compose.onNodeWithText("Sharp Text").assertIsSelected().performClick()
                    page.pipeline(SessionEvent.Pipeline(true, 1u, 7800u, 3u, 57u, 7000u, 59u), 2400u, 2u)
                    page.showReport()
                    val reading = page.root.nodes().filterIsInstance<TextView>().single { it.text.contains("Capture 2880") && it.text.contains("Ceiling") }
                    assertTrue(listOf("HEVC", "7500 kb/s", "Decode 2560×1600", "Text refined").all { reading.text.contains(it) })
                    assertTrue(listOf("Send queue 1 frame", "Stale 5", "57 fps", "Datagram 59 Hz").all { reading.text.contains(it) })
                    capture(page.root, 390, 820, "report")
                    page.dismiss()
                }
                prefs = page.layout()
                page.release()
                page.reflect(SessionEvent.Access(0u, emptyList(), false, true))
                assertTrue(input.held.isEmpty() && !input.interactive)
            }
            assertTrue(calls.count { it == "releaseHeld" } >= 5)
        }
    }

    @Test fun nativeControlsKeepDisconnectAccessibleAndReleaseOnCollapse() {
        withViewer { activity ->
            val calls = mutableListOf<String>()
            val session = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SessionInterface::class.java)) { _, method, _ ->
                calls += method.name
                null
            } as SessionInterface
            val input = Controls(session)
            var stopped = false
            val page = SessionScreen(Ui(activity), { stopped = true }, {}, {}, {})
            page.pending(false)
            page.macros(Macro.defaults())
            page.attached(input, SessionEvent.Connected(960u, 540u, 1u, true, true))
            val inventory = listOf(
                local.nearview.core.Monitor(1u, "Display 1 (Built-in)", 2880u, 1800u, 1440u, 900u, 2.0, true, true, true),
                local.nearview.core.Monitor(2u, "Display 2", 1920u, 1080u, 1920u, 1080u, 1.0, false, false, false)
            )
            page.displays(inventory)
            capture(page.root, 390, 820, "view-only")
            control("More controls").performClick()
            compose.onNodeWithText("Display 1").assertHeightIsAtLeast(48.dp).performClick()
            compose.onNodeWithText("Display 1 (Built-in)", substring = true).assertIsSelected().performClick()
            assertEquals(2f, page.screen.scaleX, 0.01f)
            click("Readable")
            assertEquals(960f, page.screen.width * page.screen.scaleX, 0.01f)
            page.switched(local.nearview.core.SwitchedMonitor(2u, 1920u, 1080u, 1.0))
            assertEquals(2f, page.screen.scaleX, 0.01f)
            control("More controls").performClick()
            control("Switch display. Display 2 active").performClick()
            compose.onNodeWithText("Display 2 ·", substring = true).assertIsSelected().performClick()
            assertFalse(calls.any { it.startsWith("pointer") })
            page.displays(inventory)
            assertFalse(page.screen.isClickable)
            page.reflect(SessionEvent.Access(11u, emptyList(), false, true))
            click("Trackpad")
            click("Touch")
            control("Trackpad. Switch to Touch").assertExists()
            page.reflect(SessionEvent.Access(11u, listOf(224u,225u), false, true))
            page.expand(true)
            page.path(true, 103u)
            capture(page.root, 390, 820, "controls")
            control("Show session details").performClick()
            for ((route, label) in listOf(PeerRoute.LAN to "LAN", PeerRoute.DIRECT to "Direct P2P",
                PeerRoute.RELAY to "Public Relay", PeerRoute.CUSTOM_RELAY to "Custom Relay")) {
                page.path(false, 0u, PeerPath(route, 107.0, 77.0, 30.0, 0.0))
                compose.onNodeWithText("$label · 107 ms").assertExists()
                control("$label, round trip 107 milliseconds, minimum 77, queue delay 30 milliseconds").assertExists()
                if (route == PeerRoute.RELAY) capture(page.root, 390, 820, "peer-session")
            }
            control("Hide session details").performClick()
            compose.onNodeWithText("Ctrl").assertIsSelected()
            control("Ctrl held. Activate to release").assertExists()
            control("Release held keys, Ctrl, Shift").performClick()
            compose.onNodeWithText("Ctrl").assertExists()
            assertTrue(page.held.isEmpty())
            assertTrue(calls.any { it.startsWith("releaseHeld") })
            calls.clear()
            page.reflect(SessionEvent.Access(11u, listOf(225u), false, true))
            control("Hide developer keys").performClick()
            assertTrue(calls.any { it.startsWith("releaseHeld") })
            page.reflect(SessionEvent.Access(11u, emptyList(), false, true))
            page.expand(true)
            capture(page.root, 820, 360, "landscape")
            control("Disconnect").performClick()
            assertTrue(stopped)
        }
    }

    @Test fun largeTypeDarkModeAndKeyboardRetainEndAndAccessibleAudioControls() {
        withViewer { activity ->
            val app = activity
            val config = Configuration(app.resources.configuration).apply {
                uiMode = Configuration.UI_MODE_TYPE_NORMAL or Configuration.UI_MODE_NIGHT_YES
                fontScale = 2f
            }
            val dark = android.view.ContextThemeWrapper(app, android.R.style.Theme_Material_NoActionBar)
                .apply { applyOverrideConfiguration(config) }
            val ui = Ui(dark)
            assertTrue(ui.colors.dark)
            val pages = PairPages(ui)
            capture(home(ui), 320, 640, "large-pair")
            val review = pages.review(local.nearview.core.InvitationPreview(
                listOf("workstation.local", "fd12::3"), 49514u, code, 1u), code.reversed(), true, {}) {}
            capture(review, 320, 660, "large-review")
            val session = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SessionInterface::class.java)) { _, _, _ ->
                null
            } as SessionInterface
            val page = SessionScreen(ui, {}, {}, {}, {})
            page.attached(Controls(session), SessionEvent.Connected(1920u, 1080u, null, true, true))
            page.macros(Macro.defaults())
            capture(page.root, 320, 590, "large-view")
            control("Disconnect").assertIsDisplayed().assertWidthIsAtLeast(48.dp)
            assertTrue(control("Disconnect").getUnclippedBoundsInRoot().right <= 320.dp)
            page.reflect(SessionEvent.Access(4u, listOf(225u), false, true))
            page.expand(true)
            capture(page.root, 320, 590, "large-controls")
            capture(page.root, 640, 275, "large-landscape")
            control("Keyboard").performClick()
            page.insets(androidx.core.graphics.Insets.NONE, 158)
            control("Command, tap once").performClick()
            capture(page.root, 640, 275, "large-ime")
            control("Dismiss keyboard").assertIsDisplayed().assertHeightIsAtLeast(48.dp)
            control("Compose or dictate").performClick()
            compose.onNode(hasSetTextAction()).performTextInput("line\ntwo")
            capture(page.root, 640, 275, "large-compose")
            control("Dismiss keyboard").assertIsDisplayed().assertHeightIsAtLeast(48.dp).performClick()
            page.insets(androidx.core.graphics.Insets.NONE, 0)
            assertTrue(page.draft.isEmpty())
            var muted = false
            val panels = Panels(page, { emptyList() }) { _, _ -> fail("Unexpected save") }
            panels.audio(true, false, 67) { value, _ -> muted = value }
            capture(page.root, 320, 620, "large-audio")
            page.root.button("Mute Mac audio").performClick()
            assertTrue(muted)
            panels.audioOff()
            assertTrue(page.root.nodes().filterIsInstance<TextView>().any { it.text.toString() == "No Mac audio" })
            panels.back()
            panels.list()
            page.root.button("Add macro").performClick()
            capture(page.root, 640, 320, "large-editor")
            assertTrue(page.root.button("Back").bottom < dark.dp(175))
            val field = page.root.nodes().filterIsInstance<EditText>().first()
            assertTrue(field.requestFocus())
            assertTrue(field.isFocused)
            capture(page.root, 640, 175, "large-keyboard")
            val rect = android.graphics.Rect()
            field.getDrawingRect(rect)
            page.root.offsetDescendantRectToMyCoords(field, rect)
            val chain = generateSequence(field as View) { it.parent as? View }.joinToString { view ->
                view.javaClass.simpleName + " " + listOf(view.top, view.bottom, view.scrollY, view.hasFocus())
            }
            assertTrue("Field clipped below keyboard $rect in $chain", rect.bottom <= dark.dp(175))
            assertTrue("Field under header $rect", rect.top >= page.root.button("Back").bottom)
            panels.back()
            panels.back()
            assertFalse(page.editing)
        }
    }

    @Test fun macroValidationPersistsOnlyExplicitSavesAndShowsStorageErrors() {
        withViewer { activity ->
            val page = SessionScreen(Ui(activity), {}, {}, {}, {})
            var saves = 0
            var values = Macro.defaults()
            val panels = Panels(page, { values }) { updated, done ->
                saves++
                if (saves == 1) done(false) else {
                    values = decodeMacros(encodeMacros(updated))
                    done(true)
                }
            }
            panels.list()
            page.root.button("Add macro").performClick()
            capture(page.root, 390, 740, "editor")
            page.root.button("Type a text snippet").performClick()
            capture(page.root, 390, 740, "shortcut-editor")
            val selector = page.root.nodes().filterIsInstance<android.widget.Spinner>().single()
            assertTrue(contrast(selector.selectedView as TextView, page.ui.colors.base) > 4.5)
            page.root.button("Type a text snippet").performClick()
            page.root.button("Save macro").performClick()
            assertEquals(0, saves)
            val fields = page.root.nodes().filterIsInstance<EditText>()
            fields[0].setText("Build")
            fields[1].setText("swift test")
            page.root.button("Save macro").performClick()
            assertEquals(1, saves)
            assertTrue(page.root.nodes().filterIsInstance<TextView>().any { it.text.startsWith("Couldn’t save") })
            page.root.button("Save macro").performClick()
            assertEquals("swift test", values.last().text)
            page.root.button("Build").performClick()
            page.root.button("Delete macro").performClick()
            assertEquals(4, values.size)
            page.root.button("Confirm deletion").performClick()
            assertEquals(3, values.size)
            assertEquals(encodeMacros(Macro.defaults()), encodeMacros(values))
            assertTrue(runCatching { decodeMacros("[{}]") }.isFailure)
        }
    }

    @Test fun directReviewDoesNotAutoJoinAndRequiresAValidOrigin() {
        withViewer { activity ->
            val pages = PairPages(Ui(activity))
            var selected = ""
            val review = pages.reviewDirect(code, code.reversed(), {}) { selected = it }
            capture(review, 390, 910, "peer-review")
            assertTrue(selected.isEmpty())
            review.button("Direct only").performClick()
            review.button("Mac matches · Request pairing").performClick()
            assertEquals("direct_only", selected)
            val origins = listOf("https://one.invalid", "https://two.invalid")
            val prefilled = pages.reviewDirect(code, code.reversed(), {}, origins) { selected = it }
            assertEquals(origins.joinToString("\n"), prefilled.nodes().filterIsInstance<EditText>().single().text.toString())
            assertTrue(prefilled.button("Test Relays").isEnabled)
            assertEquals("direct_only", selected)
            prefilled.button("Mac matches · Request pairing").performClick()
            assertEquals(origins.joinToString("\n"), selected)
            selected = "direct_only"
            val relay = pages.relay("auto", {}) { selected = it }
            relay.button("Custom Relays").performClick()
            val input = relay.nodes().filterIsInstance<EditText>().single()
            assertFalse(input.isSaveEnabled)
            input.setText("http://relay.invalid/path")
            assertFalse(relay.button("Test Relays").isEnabled)
            relay.button("Save relay policy").performClick()
            assertEquals("direct_only", selected)
            capture(relay, 320, 720, "peer-relay")
            input.setText("https://relay.invalid")
            relay.button("Save relay policy").performClick()
            assertEquals("https://relay.invalid", selected)
            val paired = home(Ui(activity), Peer("nv3.fixture", 49515u, code), selected) {
                if (it == "Relays") selected = ""
            }
            capture(paired, 390, 820, "peer-paired")
            assertFalse(paired.nodes().filterIsInstance<TextView>().any { it.text.contains("nv3.") })
            control("Settings and relays").performClick()
            compose.onNodeWithText("Relay policy · Custom Relays").performScrollTo().performClick()
            assertTrue(selected.isEmpty())
        }
    }
}
