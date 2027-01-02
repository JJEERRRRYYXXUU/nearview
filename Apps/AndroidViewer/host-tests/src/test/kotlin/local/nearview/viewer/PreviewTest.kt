package local.nearview.viewer

import android.app.Activity
import android.content.ContextWrapper
import android.widget.FrameLayout
import androidx.activity.ComponentActivity
import androidx.compose.ui.platform.ComposeView
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.compositeOver
import androidx.core.graphics.Insets
import androidx.core.view.WindowInsetsCompat
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.compose.ui.unit.dp
import org.junit.Rule
import android.graphics.Bitmap
import android.graphics.Canvas
import android.view.View
import android.view.KeyEvent
import android.view.MotionEvent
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

    // Capability reads are local queries. Keep command assertions exact,
    // including for a session which never negotiates Trackpad v1.
    private fun sessionBridge(
        platform: () -> String? = { null },
        command: (String, List<Any?>) -> Unit,
    ) = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SessionInterface::class.java)) { _, method, args ->
        if (method.name == "trackpadHost") platform()
        else {
            command(method.name.substringBefore('-'), args.orEmpty().toList())
            null
        }
    } as SessionInterface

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
    private val directMac = Peer("nv3.fixture", 49515u, code)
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

    @Test fun foregroundContrastSurvivesBothPalettesAndBrightVideo() {
        withViewer { activity ->
            fun check(foreground: Color, background: Color) {
                val a = android.graphics.Color.luminance(foreground.toArgb())
                val b = android.graphics.Color.luminance(background.toArgb())
                val ratio = (maxOf(a, b) + .05) / (minOf(a, b) + .05)
                assertTrue("$foreground over $background has ratio $ratio", ratio >= 4.5)
            }
            for (appearance in listOf(Configuration.UI_MODE_NIGHT_NO, Configuration.UI_MODE_NIGHT_YES)) {
                val options = Configuration(activity.resources.configuration).apply {
                    uiMode = Configuration.UI_MODE_TYPE_NORMAL or appearance
                }
                val colors = Palette(activity.createConfigurationContext(options))
                for (ink in listOf(colors.ink, colors.quiet, colors.action, colors.danger)) {
                    check(Color(ink), Color(colors.base))
                    check(Color(ink), Color(colors.panel))
                }
                check(Color.White, Color(colors.primary))
                check(Color(colors.live), Color(colors.liveSurface))
            }
            check(SessionColors.onControl, SessionColors.control)
            for (video in listOf(Color.Black, Color.White)) {
                val glass = SessionColors.glass.compositeOver(video)
                for (ink in listOf(Color.White, SessionColors.control, SessionColors.healthy, SessionColors.stop,
                    SessionColors.secondary, SessionColors.action)) check(ink, glass)
            }
        }
    }

    @Test fun pairingButtonsAreDistinctAndManualDataIsLocal() {
        withViewer { activity ->
            val pages = PairPages(Ui(activity))
            var taps = ""
            val welcome = home(Ui(activity)) { taps += it }
            capture(welcome, 390, 820, "pair")
            assertTrue(welcome.button("Nearby Computers").isShown)
            click("Scan QR")
            click("Paste Code")
            click("Enter Manually")
            assertEquals("CPM", taps)
            var sent = false
            val suggestion = listOf(192, 168, 42, 3).joinToString(".")
            val suggested = pages.entry(true, {}, suggestion = suggestion) { _, _, _ -> sent = true; false }
            assertTrue(suggested.nodes().filterIsInstance<EditText>().any { it.text.toString() == suggestion })
            assertFalse(sent)
            val manual = pages.entry(true, {}) { _, _, _ -> false }
            capture(manual, 390, 760, "manual")
            assertTrue(manual.nodes().filterIsInstance<EditText>().all { !it.isSaveEnabled })
            manual.button("Review pairing").performClick()
            assertTrue(manual.nodes().filterIsInstance<TextView>().any { it.text.startsWith("Check the private") })
            var target = ""
            val review = pages.review(local.nearview.core.InvitationPreview("macos",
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
            assertTrue(paired.button("Nearby Computers").isShown)
            compose.onNodeWithText(code, substring = true).assertDoesNotExist()
            for (label in listOf("Connect", "Scan QR", "Paste Code", "Verify ID", "Settings")) {
                compose.onNodeWithText(label).assertIsDisplayed().assertWidthIsAtLeast(48.dp).assertHeightIsAtLeast(48.dp)
            }
            click("Verify ID")
            compose.onNodeWithText("Compare both codes", substring = true).assertIsDisplayed()
            click("Done")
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
            control("Approve on Host").assertIsNotEnabled()
            var epoch = 17uL
            page.reflect(SessionEvent.Access(epoch, emptyList(), false, true))
            repeat(5) {
                control("Control. Switch to View").performClick()
                compose.onNodeWithContentDescription("View").assertIsNotEnabled()
                assertFalse(page.screen.isClickable)
                page.reflect(SessionEvent.Access(++epoch, emptyList(), true, true))
                control("View. Switch to Control").performClick()
                page.reflect(SessionEvent.Access(++epoch, emptyList(), false, true))
                assertTrue(page.screen.isClickable)
            }
            page.reflect(SessionEvent.Access(0u, emptyList(), false, false))
            control("Approve on Host").assertIsNotEnabled()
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
                compose.onNodeWithText("Approve on Host").assertExists()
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
            assertTrue("Dismiss key must clear the IME: $dockBottom", dockBottom in 440.dp..448.dp)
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
            click("^L")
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
            control("Type / Dictate").performClick()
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


    @Test fun transientNavigationHomeRegionNeverCoversReopenTarget() {
        val nav = WindowInsetsCompat.Type.navigationBars()
        val cutout = WindowInsetsCompat.Type.displayCutout()
        for (side in listOf(Insets.of(0, 0, 0, 126), Insets.of(126, 0, 0, 0), Insets.of(0, 0, 126, 0))) {
            for (shown in listOf(true, false)) {
                val top = Insets.of(0, 96, 0, 0)
                val frame = WindowInsetsCompat.Builder()
                    .setInsets(nav, if (shown) side else Insets.NONE)
                    .setVisible(nav, shown)
                    .setInsetsIgnoringVisibility(nav, side)
                    .setInsets(cutout, top).setVisible(cutout, true).build()
                assertEquals(Insets.max(top, side), frame.sessionControls())
            }
        }
    }

    @Config(shadows = [PlatformSurface::class])
    @Test fun tenRapidImeReopensKeepExactlyOneFocusedConnectionAndReleaseEveryLock() {
        withViewer { activity ->
            local.nearview.core.MobileLedger().use { ledger ->
                val sent = mutableListOf<String>()
                val released = mutableListOf<Int>()
                val wire = sessionBridge { action, values ->
                    when (action) {
                        "compose" -> sent += values[1] as String
                        "modifier" -> assertTrue(ledger.transition((values[1] as Short).toInt(), values[2] as Boolean))
                        "releaseHeld" -> released += ledger.releaseAll()
                        else -> fail("Unexpected command during local keyboard toggle: $action")
                    }
                }
                val page = SessionScreen(Ui(activity), {}, {}, {}, { fail(it) })
                page.attached(Controls(wire), SessionEvent.Connected(2476u, 1600u, 1u, false, true))
                page.reflect(SessionEvent.Access(99u, emptyList(), false, true))
                val surface = page.screen.holder.surface
                val safe = androidx.core.graphics.Insets.of(0, 24, 0, 16)
                val manager = checkNotNull(activity.getSystemService(android.view.inputmethod.InputMethodManager::class.java))
                val ime = org.robolectric.Shadows.shadowOf(manager)
                page.insets(safe, 0)
                attach(page.root, 390, 820)
                val restingY = page.screen.translationY
                fun pinned() {
                    assertSame(surface, page.screen.holder.surface)
                    assertEquals(390, page.screen.width)
                    assertEquals(820, page.screen.height)
                    assertEquals(390, org.robolectric.util.ReflectionHelpers.getField<Int>(page.screen, "mRequestedWidth"))
                    assertEquals(820, org.robolectric.util.ReflectionHelpers.getField<Int>(page.screen, "mRequestedHeight"))
                }
                fun threeFingerTap() {
                    val time = android.os.SystemClock.uptimeMillis()
                    fun touch(at: Long, n: Int, action: Int) {
                        val ids = Array(n) { MotionEvent.PointerProperties().apply { id = it } }
                        val coords = Array(n) { MotionEvent.PointerCoords().apply { x = 85f + 70f * it; y = 176f } }
                        val event = MotionEvent.obtain(time, time + at, action, n, ids, coords, 0, 0, 1f, 1f, 0, 0,
                            InputDevice.SOURCE_TOUCHSCREEN, 0)
                        try { assertTrue(page.root.dispatchTouchEvent(event)) } finally { event.recycle() }
                    }
                    touch(0, 1, MotionEvent.ACTION_DOWN)
                    touch(8, 2, MotionEvent.ACTION_POINTER_DOWN or (1 shl MotionEvent.ACTION_POINTER_INDEX_SHIFT))
                    touch(14, 3, MotionEvent.ACTION_POINTER_DOWN or (2 shl MotionEvent.ACTION_POINTER_INDEX_SHIFT))
                    touch(35, 3, MotionEvent.ACTION_POINTER_UP or (2 shl MotionEvent.ACTION_POINTER_INDEX_SHIFT))
                    touch(39, 2, MotionEvent.ACTION_POINTER_UP or (1 shl MotionEvent.ACTION_POINTER_INDEX_SHIFT))
                    touch(48, 1, MotionEvent.ACTION_UP)
                }
                var stale: android.view.inputmethod.InputConnection? = null
                // No wait for the keyboard return pan or an arbitrary timeout.
                repeat(10) { cycle ->
                    if (cycle % 2 == 0) control("Keyboard").performClick() else threeFingerTap()
                    compose.waitForIdle()
                    val field = page.root.nodes().filterIsInstance<LiveInput>().single()
                    assertTrue("Focus stalled on cycle $cycle", field.isAttachedToWindow && field.isFocused)
                    assertTrue("No IME show on cycle $cycle", ime.isSoftInputVisible)
                    assertFalse(stale?.commitText("stale", 1) == true)
                    val connection = checkNotNull(field.onCreateInputConnection(android.view.inputmethod.EditorInfo()))
                    page.insets(safe, 300)
                    compose.waitForIdle()
                    pinned()
                    assertTrue(connection.commitText("key$cycle", 1))
                    control("Command, tap once").performClick()
                    control("Command, latched").performClick()
                    control("Command, locked").assertIsSelected()
                    if (cycle % 3 == 0) threeFingerTap()
                    else if (cycle % 3 == 1) control("Keyboard").performClick()
                    else control("Dismiss keyboard").performClick()
                    page.insets(safe, 0)
                    compose.waitForIdle()
                    assertFalse("IME still visible at close $cycle", ime.isSoftInputVisible)
                    assertFalse(connection.commitText("after dismiss", 1))
                    assertTrue(page.sticky.isEmpty() && page.held.isEmpty() && !page.keyboardOpen)
                    assertTrue("Stuck modifier at close $cycle", ledger.releaseAll().isEmpty())
                    assertEquals(cycle + 1, released.size)
                    assertTrue(page.root.nodes().none { it is LiveInput })
                    pinned()
                    stale = connection
                }
                assertEquals((0..9).map { "key$it" }, sent)
                assertEquals(List(10) { 227 }, released)
                compose.mainClock.advanceTimeBy(620)
                assertEquals(restingY, page.screen.translationY, .01f)
                page.end()
            }
        }
    }

    @Config(shadows = [PlatformSurface::class], qualifiers = "sw390dp-w390dp-h844dp-mdpi")
    @Test fun proximityFadesOnlyTheDockRoutesTouchesThroughAndSupportsEdgeOverride() {
        withViewer { activity ->
            val calls = mutableListOf<String>()
            val session = sessionBridge { name, _ -> calls += name }
            val page = SessionScreen(Ui(activity), {}, {}, {}, { fail(it) })
            page.attached(Controls(session), SessionEvent.Connected(390u, 820u, 1u, false, true))
            page.reflect(SessionEvent.Access(1u, emptyList(), false, true))
            val safe = androidx.core.graphics.Insets.of(8, 24, 12, 16)
            page.insets(safe, 0)
            attach(page.root, 390, 820)
            val surface = page.screen.holder.surface
            val looper = org.robolectric.Shadows.shadowOf(android.os.Looper.getMainLooper())
            for (name in listOf("Control. Switch", "Trackpad. Switch", "Keyboard", "Zoom mode.", "Rotate to", "More controls")) {
                control(name).assertIsDisplayed().assertHeightIsAtLeast(48.dp).assertWidthIsAtLeast(48.dp)
            }
            click("Readable")
            assertEquals("Fit", page.zoom)
            val target = control("Keyboard").getUnclippedBoundsInRoot()
            val x = safe.left + (target.left.value + target.right.value) / 2f
            val y = safe.top + (target.top.value + target.bottom.value) / 2f
            var seq = 0u
            fun cursor(yPx: Float) {
                page.reconcile(SessionEvent.Cursor((1e6 * x / 390).toUInt(),
                    (1e6 * yPx / 820).toUInt(), 390u, 820u, ++seq))
            }
            fun pinned() {
                assertSame(surface, page.screen.holder.surface)
                assertEquals(390, org.robolectric.util.ReflectionHelpers.getField<Int>(page.screen, "mRequestedWidth"))
                assertEquals(820, org.robolectric.util.ReflectionHelpers.getField<Int>(page.screen, "mRequestedHeight"))
                assertEquals(1f, page.screen.scaleX, .001f)
                assertEquals(1f, page.screen.scaleY, .001f)
            }
            fun tap(xPx: Float, yPx: Float) {
                val time = android.os.SystemClock.uptimeMillis()
                for (action in 0..1) {
                    val event = MotionEvent.obtain(time, time + action * 10L, action, xPx, yPx, 0)
                    try { assertTrue(page.root.dispatchTouchEvent(event)) } finally { event.recycle() }
                }
            }
            // The Android SDK exposes a read-only animation scale. Change
            // only the isolated Robolectric process, never device settings.
            fun setDurationScale(value: Float) {
                org.robolectric.util.ReflectionHelpers.callStaticMethod<Void?>(
                    android.animation.ValueAnimator::class.java, "setDurationScale",
                    org.robolectric.util.ReflectionHelpers.ClassParameter.from(Float::class.java, value))
            }
            val scale = android.animation.ValueAnimator.getDurationScale()
            try {
                setDurationScale(1f)
                capture(page.root, 390, 820, "dock-before")
                val role = control("Control. Switch").getUnclippedBoundsInRoot()
                val pixelX = safe.left + role.left.value.toInt() + 10
                val pixelY = safe.top + ((role.top.value + role.bottom.value) / 2).toInt()
                var savedMidpoint = false
                fun amber(): Int {
                    val image = Bitmap.createBitmap(390, 820, Bitmap.Config.ARGB_8888)
                    page.root.draw(Canvas(image))
                    val red = android.graphics.Color.red(image.getPixel(pixelX, pixelY))
                    if (!savedMidpoint && red in 100..210) {
                        val dir = File(checkNotNull(System.getProperty("nearview.captures")))
                        File(dir, "dock-mid.png").outputStream().use { image.compress(Bitmap.CompressFormat.PNG, 100, it) }
                        savedMidpoint = true
                    }
                    image.recycle()
                    return red
                }
                val full = amber()
                assertTrue("Expected the amber control fill, got red $full", full > 240)
                compose.mainClock.autoAdvance = false
                cursor(y)
                assertTrue("Cursor at $x, $y", page.dockDimmed)
                // Down before the visual transition even starts must cross
                // the Compose overlay to the existing remote trackpad.
                tap(x, y)
                pinned()
                val samples = List(16) {
                    compose.mainClock.advanceTimeByFrame()
                    compose.waitForIdle()
                    amber()
                }
                assertTrue("Expected intermediate frames: $samples", savedMidpoint && samples.distinct().size >= 4)
                assertTrue("Fade reversed: $samples", samples.zipWithNext().all { (a, b) -> b <= a })
                assertTrue("Dock did not settle near 20%: $samples", samples.last() in 57..68)
                compose.mainClock.autoAdvance = true
                compose.waitForIdle()
                looper.idleFor(java.time.Duration.ofMillis(365))
                control("Restore controls").assertHeightIsAtLeast(48.dp)
                control("Keyboard").assertDoesNotExist()
                assertFalse(page.keyboardOpen)
                assertEquals(listOf("pointerClick"), calls)
                capture(page.root, 390, 820, "dock-dimmed")
                pinned()
                control("Restore controls").performClick()
                assertFalse(page.dockDimmed)
                cursor(y)
                compose.waitForIdle()
                assertFalse("Edge override dropped while still inside", page.dockDimmed)
                control("Keyboard").assertIsEnabled()
                cursor(300f)
                looper.idleFor(java.time.Duration.ofMillis(450))
                cursor(y)
                looper.idleFor(java.time.Duration.ofMillis(450))
                assertTrue(page.dockDimmed)
                cursor(300f)
                looper.idleFor(java.time.Duration.ofMillis(450))
                assertFalse(page.dockDimmed)
                capture(page.root, 390, 820, "dock-restored")
                pinned()
                setDurationScale(0f)
                cursor(y)
                looper.idleFor(java.time.Duration.ofMillis(17))
                assertTrue(page.dockDimmed)
                control("Restore controls").performClick()
                click("Trackpad")
                cursor(y)
                assertFalse(page.dockDimmed)
                assertEquals(1, calls.count { it == "pointerClick" })
                pinned()
            } finally {
                compose.mainClock.autoAdvance = true
                setDurationScale(scale)
                page.end()
            }
        }
    }

    @Test fun supportOpensOnlyFromSettingsOnExplicitTap() {
        withViewer { activity ->
            val viewer = home(Ui(activity), directMac)
            val client = org.robolectric.Shadows.shadowOf(activity)
            attach(viewer, 390, 820)
            compose.onNodeWithText("Support Nearview").assertDoesNotExist()
            assertNull(client.nextStartedActivity)
            control("Settings and relays").performClick()
            val support = compose.onNodeWithText("Support Nearview")
            support.performScrollTo().assertIsDisplayed().assertHasClickAction()
            assertNull(client.nextStartedActivity)
            support.performClick()
            val browser = requireNotNull(client.nextStartedActivity)
            assertEquals(android.content.Intent.ACTION_VIEW, browser.action)
            assertEquals(BuildConfig.SUPPORT_URL, browser.dataString)
            assertEquals("https", browser.data?.scheme)
            assertNull(browser.extras)
            assertNull(client.nextStartedActivity)
        }
    }

    @Test fun trackpadHomeSettingsPersistAndCancelDoesNotSave() {
        withViewer { activity ->
            val view = home(Ui(activity), directMac)
            attach(view, 390, 820)
            control("Settings and relays").performClick()
            compose.onNodeWithText("Trackpad Gestures").performScrollTo().performClick()
            compose.onNodeWithText("Natural Scrolling").performScrollTo().performClick()
            control("Close settings").performScrollTo().performClick()
            assertTrue(TrackpadPreferences.read(activity).natural)
            control("Settings and relays").performClick()
            compose.onNodeWithText("Trackpad Gestures").performScrollTo().performClick()
            compose.onNodeWithText("Natural Scrolling").performScrollTo().performClick()
            control("2-Finger Pinch").performScrollTo().performClick()
            click("Zoom Tablet Screen")
            control("Trackpad Speed").performScrollTo().performSemanticsAction(
                androidx.compose.ui.semantics.SemanticsActions.SetProgress
            ) { it(0.7f) }
            compose.onNodeWithText("Save").performScrollTo().performClick()
            val settings = TrackpadPreferences.read(activity)
            assertFalse(settings.natural)
            assertTrue(settings.localPinch)
            assertEquals(0.7f, settings.speed, 0.001f)
        }
    }

    @Config(shadows = [PlatformSurface::class])
    @Test fun liveGrantAndDelayedTrackpadReplyUseTheSameAttachedCanvas() {
        withViewer { activity ->
            var reply: String? = null
            val submitted = mutableListOf<Pair<ULong, String>>()
            val gestures = mutableListOf<Int>()
            val bridge = sessionBridge({ reply }) { name, args ->
                if (name == "pointerClick" || name == "pointerDelta" || name == "trackpadInput") {
                    submitted += (args.first() as Long).toULong() to name
                    if (name == "trackpadInput") gestures += (args.last() as ByteArray)[2].toInt()
                }
            }
            val page = SessionScreen(Ui(activity), {}, {}, {}, { fail(it) })
            page.attached(Controls(bridge), SessionEvent.Connected(2476u, 1600u, 1u, true, true))
            attach(page.root, 390, 820)
            val surface = page.screen.holder.surface
            val f = Fingers { assertTrue(page.root.dispatchTouchEvent(it)) }
            for (n in 1..4) { f.land(n); f.finish() }
            assertTrue(submitted.isEmpty())
            assertFalse(page.approved)
            page.reflect(SessionEvent.Access(7u, emptyList(), false, true))
            // The authenticated reply can arrive after Access, before UI telemetry.
            reply = "macos"
            for (n in 1..4) { f.land(n); f.finish() }
            assertEquals(HostPlatform.MACOS, page.trackpadHost)
            assertEquals(listOf("pointerClick", "trackpadInput", "trackpadInput", "trackpadInput"),
                submitted.map { it.second })
            assertEquals(listOf(3, 4, 12), gestures)
            assertTrue(submitted.all { it.first == 7uL })
            f.land(3)
            page.reflect(SessionEvent.Access(0u, emptyList(), false, false))
            f.move(x = 50)
            f.finish()
            assertEquals(4, submitted.size)
            assertFalse(page.approved)
            page.reflect(SessionEvent.Access(9u, emptyList(), false, true))
            f.land(4)
            f.move(y = -48)
            f.finish()
            assertEquals(9uL to "trackpadInput", submitted.last())
            assertEquals(8, gestures.last())
            assertSame(surface, page.screen.holder.surface)
            page.end()
        }
    }

    @Config(shadows = [PlatformSurface::class])
    @Test fun canvasOwnsAdditionalFingersOverChromeAndModeChangesRouteImmediately() {
        withViewer { activity ->
            val packets = mutableListOf<ByteArray>()
            val session = sessionBridge({ "macos" }) { name, args ->
                if (name == "trackpadInput") packets += args.last() as ByteArray
            }
            val page = SessionScreen(Ui(activity), {}, {}, {}, { fail(it) })
            page.attached(Controls(session), SessionEvent.Connected(2476u, 1600u, 1u, true, true))
            page.reflect(SessionEvent.Access(8u, emptyList(), false, true))
            attach(page.root, 390, 820)
            val surface = page.screen.holder.surface
            val before = page.zoom
            val f = Fingers { assertTrue(page.root.dispatchTouchEvent(it)) }
            val menu = control("More controls").fetchSemanticsNode().boundsInRoot.center
            f.down(108, 240)
            f.down(menu.x.toInt(), menu.y.toInt(), after = 35)
            f.finish()
            compose.waitForIdle()
            assertNull(page.menu)
            assertArrayEquals(byteArrayOf(7, 1, 3), packets.single())
            packets.clear()
            f.land(2)
            f.move(spread = 60)
            f.finish()
            f.land(2)
            f.move(y = 38)
            f.finish()
            assertEquals(setOf(1, 2), packets.map { it[2].toInt() }.toSet())
            assertEquals(before, page.zoom)
            control("Trackpad. Switch to Touch").performClick()
            packets.clear()
            f.land(2, drift = 0)
            f.move(spread = 60)
            f.finish()
            assertTrue(packets.isEmpty())
            assertNotEquals(before, page.zoom)
            val local = page.zoom
            control("Touch. Switch to Trackpad").performClick()
            f.land(2)
            f.move(spread = 60)
            f.finish()
            assertTrue(packets.isNotEmpty() && packets.all { it[2].toInt() == 2 })
            assertEquals(local, page.zoom)
            assertSame(surface, page.screen.holder.surface)
            page.end()
        }
    }

    @Config(shadows = [PlatformSurface::class])
    @Test fun precisionEdgesFeedbackAndOemFallbackFollowApprovalAndFocus() {
        withViewer { activity ->
            val packets = mutableListOf<ByteArray>()
            val session = sessionBridge({ "macos" }) { name, args ->
                if (name == "trackpadInput") packets += args.last() as ByteArray
            }
            val page = SessionScreen(Ui(activity), {}, {}, {}, { fail(it) })
            page.attached(Controls(session), SessionEvent.Connected(2476u, 1600u, 1u, false, false))
            attach(page.root, 390, 820)
            val canvas = page.screen.parent as View
            val surface = page.screen.holder.surface
            fun edges(enabled: Boolean) {
                val rects = canvas.systemGestureExclusionRects
                if (!enabled) return assertTrue(rects.isEmpty())
                assertEquals(2, rects.size)
                assertEquals(0, rects.first().left)
                assertEquals(canvas.width, rects.last().right)
                assertTrue(rects.all { it.top >= 0 && it.bottom <= canvas.height && it.height() in 1..200 })
            }
            edges(false)
            page.reflect(SessionEvent.Access(2u, emptyList(), false, true))
            edges(true)
            val f = Fingers { assertTrue(page.root.dispatchTouchEvent(it)) }
            f.land(2)
            f.finish()
            compose.onNodeWithText("Right-click").assertIsDisplayed()
            capture(page.root, 390, 820, "trackpad-confirmation")
            compose.mainClock.advanceTimeBy(1000)
            compose.onNodeWithText("Right-click").assertDoesNotExist()
            f.land(3)
            f.cancel()
            assertEquals(1, packets.size)
            compose.onNodeWithText("Gesture interrupted").assertIsDisplayed()
            control("More controls").performClick()
            edges(false)
            compose.onNodeWithText("Gestures").performScrollTo().performClick()
            compose.onNodeWithText("screenshots", substring = true).performScrollTo().assertIsDisplayed()
            compose.onNodeWithText("App Exposé").performScrollTo().assertHeightIsAtLeast(48.dp)
            capture(page.root, 390, 820, "trackpad-gesture-fallback")
            click("App Exposé")
            assertNull(page.menu)
            assertArrayEquals(byteArrayOf(7, 1, 9), packets.last())
            edges(true)
            page.toggleMode()
            edges(false)
            page.toggleMode()
            edges(true)
            page.openKeyboard()
            edges(false)
            page.release()
            attach(page.root, 820, 390)
            edges(true)
            page.reflect(SessionEvent.Access(0u, emptyList(), false, false))
            edges(false)
            page.overview(local.nearview.core.PadShortcut.ALL_WINDOWS)
            assertEquals(2, packets.size)
            assertSame(surface, page.screen.holder.surface)
            page.end()
        }
    }

    @Config(shadows = [PlatformSurface::class])
    @Test fun trackpadGuidesStripAndFingerRoutingKeepTheSameSurface() {
        withViewer { activity ->
            for (host in listOf(HostPlatform.MACOS, HostPlatform.WINDOWS)) {
                val windows = host == HostPlatform.WINDOWS
                val width = if (windows) 860 else 390
                val height = if (windows) 700 else 820
                val calls = mutableListOf<String>()
                val packets = mutableListOf<ByteArray>()
                val session = sessionBridge({ host.field }) { name, args ->
                    calls += name
                    if (name == "trackpadInput") packets += args.last() as ByteArray
                }
                val page = SessionScreen(Ui(activity), {}, {}, {}, { fail(it) })
                page.attached(Controls(session), SessionEvent.Connected(2476u, 1600u, 1u, true, true))
                page.reflect(SessionEvent.Access(7u, emptyList(), false, true))
                val surface = page.screen.holder.surface
                attach(page.root, width, height)
                fun pinned() {
                    assertSame(surface, page.screen.holder.surface)
                    assertEquals(width, page.screen.measuredWidth)
                    assertEquals(height, page.screen.measuredHeight)
                }
                var clock = android.os.SystemClock.uptimeMillis()
                fun touch(action: Int, n: Int, dx: Int = 0) {
                    clock += 15
                    val ids = Array(n) { MotionEvent.PointerProperties().apply { id = it; toolType = MotionEvent.TOOL_TYPE_FINGER } }
                    val coords = Array(n) { MotionEvent.PointerCoords().apply { x = 80f + 60f * it + dx; y = 210f } }
                    val event = MotionEvent.obtain(0L, clock, action, n, ids, coords, 0, 0, 1f, 1f, 0, 0,
                        InputDevice.SOURCE_TOUCHSCREEN, 0)
                    // Once More owns the stage, even a trailing system cancel
                    // is declined. Opening it must have released the drag already.
                    try { assertEquals(action != MotionEvent.ACTION_CANCEL, page.root.dispatchTouchEvent(event)) }
                    finally { event.recycle() }
                }
                for (count in 1..4) {
                    touch(MotionEvent.ACTION_DOWN, 1)
                    for (i in 2..count) touch(MotionEvent.ACTION_POINTER_DOWN or ((i - 1) shl 8), i)
                    for (i in count downTo 2) touch(MotionEvent.ACTION_POINTER_UP or ((i - 1) shl 8), i)
                    touch(MotionEvent.ACTION_UP, 1)
                }
                assertEquals(1, calls.count { it == "pointerClick" })
                assertEquals(3, packets.size)
                local.nearview.core.PadMapper(host.field).use { mapper ->
                    val clicks = packets.flatMap { mapper.translate(it) }.filterIsInstance<local.nearview.core.PadOperation.Button>()
                    assertEquals(listOf(2, 2, 3, 3), clicks.map { it.number.toInt() })
                    assertTrue(mapper.reset().isEmpty())
                }
                assertFalse(page.keyboardOpen)
                packets.clear()
                touch(MotionEvent.ACTION_DOWN, 1)
                touch(MotionEvent.ACTION_UP, 1)
                touch(MotionEvent.ACTION_DOWN, 1)
                touch(MotionEvent.ACTION_MOVE, 1, 25)
                control("More controls").performClick()
                local.nearview.core.PadMapper(host.field).use { mapper ->
                    assertEquals(listOf(local.nearview.core.PadOperation.Button(1u, true),
                        local.nearview.core.PadOperation.Button(1u, false)), packets.flatMap { mapper.translate(it) })
                    assertTrue(mapper.reset().isEmpty())
                }
                touch(MotionEvent.ACTION_CANCEL, 1)
                assertEquals(2, packets.size)
                compose.onNodeWithText("Gestures").performScrollTo().assertHeightIsAtLeast(48.dp).performClick()
                compose.onNodeWithText("Trackpad Gestures").assertIsDisplayed()
                compose.onNodeWithText(host.title).assertIsDisplayed()
                compose.onAllNodesWithText(if (windows) "Task View" else "Mission Control", substring = true)
                    .assertCountEquals(3)
                compose.onNodeWithText(host.swipeUp).assertHasClickAction()
                capture(page.root, width, height, "gestures-" + host.field)
                pinned()
                val was = page.preferences.natural
                compose.onNodeWithText("Natural Scrolling").performScrollTo().performClick()
                assertEquals(!was, TrackpadPreferences.read(activity).natural)
                control("3-Finger Swipe Left/Right").performScrollTo().assertIsDisplayed()
                capture(page.root, width, height, "gesture-options-" + host.field)
                control("Close menu").performClick()
                control("Keyboard").performClick()
                attach(page.root, width, height)
                if (windows) {
                    for (key in listOf("Win", "Alt", "Ctrl")) control("$key, tap once").assertExists()
                    for (key in listOf("Snap Left", "Snap Right", "Task View", "Copy", "Paste", "Undo")) {
                        compose.onNodeWithText(key).assertHasClickAction()
                    }
                    click("Snap Left")
                    assertEquals("trackpadInput", calls.last())
                    assertArrayEquals(byteArrayOf(7, 1, 13, 1), packets.last())
                    click("Task View")
                    assertArrayEquals(byteArrayOf(7, 1, 8), packets.last())
                    click("Copy")
                    assertEquals("chord", calls.last())
                    capture(page.root, width, height, "windows-keyboard")
                } else {
                    control("Command, tap once").assertExists()
                    compose.onNodeWithText("Snap Left").assertDoesNotExist()
                }
                pinned()
                control("Dismiss keyboard").performClick()
                page.end()
            }
        }
    }

    @Test fun moreShowsAvailableToolsAndClipboardRequiresAnExplicitDraftAndSend() {
        withViewer { activity ->
            val sent = mutableListOf<String>()
            val session = sessionBridge { action, args ->
                when (action) {
                    "releaseHeld" -> Unit
                    "compose" -> sent += args[1] as String
                    else -> fail("Unexpected action $action")
                }
            }
            val page = SessionScreen(Ui(activity), {}, {}, {}, { fail(it) })
            page.attached(Controls(session), SessionEvent.Connected(2476u, 1600u, 1u, true, true))
            attach(page.root, 390, 820)
            click("More")
            for (name in listOf("Display", "Quality", "Audio", "Clipboard", "Stats", "Disconnect")) {
                compose.onNodeWithText(name).assertIsDisplayed().assertHeightIsAtLeast(48.dp)
            }
            compose.onNodeWithText("Display").assertIsNotEnabled()
            compose.onNodeWithText("Quality").assertIsNotEnabled()
            click("Clipboard")
            compose.onNodeWithText("Type / Dictate").assertIsNotEnabled()
            control("Back to More").performClick()
            click("Stats")
            assertTrue(page.hud)
            control("Hide session details").performClick()
            page.reflect(SessionEvent.Access(17u, emptyList(), false, true))
            page.quality(SessionEvent.Quality(1u, 2476u, 1600u, 2476u, 1600u, 20u, 3u), true)
            click("More")
            capture(page.root, 390, 820, "more")
            click("Clipboard")
            capture(page.root, 390, 820, "clipboard")
            click("Type / Dictate")
            compose.onNode(hasSetTextAction()).assertIsFocused()
            assertTrue(page.draft.isEmpty() && sent.isEmpty())
            compose.onNode(hasSetTextAction()).performTextInput("Check this")
            assertTrue(sent.isEmpty())
            click("Send")
            assertEquals(listOf("Check this"), sent)
            control("Dismiss keyboard").performClick()
            page.end()
        }
    }

    @Test
    @Config(qualifiers = "sw800dp-w1200dp-h1100dp-mdpi")
    fun tabletHomeReflowsAtSixHundredWithoutLosingTheSelectedComputer() {
        withViewer { activity ->
            val actions = mutableListOf<String>()
            val view = home(Ui(activity), directMac) { actions += it }
            fun wide(w: Int) {
                capture(view, w, 800, "tablet-home-$w")
                val saved = compose.onNodeWithText("Saved Computers").getUnclippedBoundsInRoot()
                val nearby = compose.onNodeWithText("Nearby Computers").getUnclippedBoundsInRoot()
                assertEquals(saved.top, nearby.top)
                assertTrue(saved.right < nearby.left)
                val search = view.button("Search Wi-Fi")
                assertTrue(search.isShown)
                assertTrue(search.performClick())
                assertEquals("Cancel search", search.text.toString())
                assertEquals(search.text.toString(), search.contentDescription.toString())
                assertTrue(search.performClick())
                assertEquals("Search Wi-Fi", search.text.toString())
                assertEquals(search.text.toString(), search.contentDescription.toString())
                compose.onNodeWithText("Connect").assertIsDisplayed().assertHasClickAction()
                compose.onNodeWithText("Scan QR").assertIsDisplayed().assertHasClickAction()
                compose.onNodeWithText("Paste Code").assertIsDisplayed().assertHasClickAction()
            }
            wide(1120)
            control("Settings and relays").performClick()
            compose.onNodeWithText("Name on this device").assertExists()
            compose.onNodeWithText("Save").assertIsDisplayed().assertWidthIsAtLeast(48.dp)
            control("Close settings").performClick()
            wide(600)
            capture(view, 599, 840, "tablet-narrow")
            assertTrue(view.button("Nearby Computers").isShown)
            compose.onNodeWithText("Search Wi-Fi").assertDoesNotExist()
            compose.onNodeWithText("Saved Computers").assertIsDisplayed()
            wide(768)
            click("Verify ID")
            click("Done")
            click("Connect")
            assertEquals(listOf("Connect"), actions)
            capture(home(Ui(activity)), 1120, 800, "tablet-welcome")
        }
    }

    @Test
    @Config(qualifiers = "sw800dp-w1200dp-h1100dp-night-mdpi")
    fun tabletDarkHomeAndBoundedCodeForm() {
        withViewer { activity ->
            val ui = Ui(activity)
            val view = home(ui, directMac)
            capture(view, 1120, 800, "tablet-home-night")
            val form = PairPages(ui).entry(false, {}, code, "") { _, _, _ -> false }
            capture(form, 1024, 748, "tablet-code-night")
            val field = form.nodes().filterIsInstance<EditText>().single()
            assertTrue(field.width in 400..568)
            val scanner = ui.scanner(View(activity))
            capture(scanner, 1024, 768, "tablet-scanner-bounds")
            val bounds = (scanner as ViewGroup).getChildAt(0)
            assertEquals(552, bounds.width)
            assertEquals(720, bounds.height)
            assertEquals(512, bounds.left + bounds.width / 2)
        }
    }

    @Test
    @Config(qualifiers = "sw800dp-w1200dp-h1100dp-mdpi", shadows = [PlatformSurface::class])
    fun tabletWindowResizesPreserveSecureSurfaceGrantAndAspect() {
        withViewer { activity ->
            val session = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SessionInterface::class.java)) { _, _, _ ->
                null
            } as SessionInterface
            val input = Controls(session)
            val page = SessionScreen(Ui(activity), {}, {}, {}, { fail(it) })
            page.attached(input, SessionEvent.Connected(2476u, 1600u, 1u, true, true))
            page.reflect(SessionEvent.Access(7u, emptyList(), false, true))
            val surface = page.screen.holder.surface
            for ((width, height) in listOf(820 to 1080, 1120 to 760, 632 to 780, 385 to 804, 980 to 750)) {
                capture(page.root, width, height, "tablet-fit-$width")
                assertEquals("Fit", page.zoom)
                assertSame(surface, page.screen.holder.surface)
                assertEquals(7uL, input.grant)
                assertEquals(width, page.screen.width)
                assertEquals(height, page.screen.height)
                val w = width * page.screen.scaleX
                val h = height * page.screen.scaleY
                assertEquals(2476f / 1600, w / h, 0.002f)
                assertTrue(w <= width + 1 && h <= height + 1)
                val dock = listOf("Control. Switch", "Trackpad. Switch", "Keyboard", "Zoom mode.", "Rotate to", "More controls")
                    .map {
                        control(it).assertIsDisplayed().assertHeightIsAtLeast(48.dp).assertWidthIsAtLeast(48.dp)
                            .getUnclippedBoundsInRoot()
                    }
                val left = dock.minOf { it.left.value }
                val right = dock.maxOf { it.right.value }
                assertTrue(right - left <= 560)
                assertEquals(width * 0.5f, (left + right) / 2, 1f)
            }
            click("Fit")
            assertEquals("1:1", page.zoom)
            attach(page.root, 600, 930)
            assertEquals("1:1", page.zoom)
            assertEquals(2476f, page.screen.width * page.screen.scaleX, 1f)
            click("Keyboard")
            attach(page.root, 900, 840)
            page.keyboardInsets(page.keyboardToken, 290, 80)
            assertTrue(page.keyboardOpen)
            assertSame(surface, page.screen.holder.surface)
            assertEquals(840, page.screen.height)
            page.end()
        }
    }

    @Test
    @Config(qualifiers = "sw800dp-w1024dp-h900dp-mdpi", shadows = [PlatformSurface::class])
    fun tabletMousePenAndPhysicalChordsUseTheCurrentLease() {
        withViewer { activity ->
            val calls = mutableListOf<Pair<String, List<Any?>>>()
            val wire = sessionBridge { name, args -> calls += name to args }
            val page = SessionScreen(Ui(activity), {}, {}, {}, { fail(it) })
            page.attached(Controls(wire), SessionEvent.Connected(2000u, 1000u, 1u, true, true))
            attach(page.root, 1000, 800)
            fun send(action: Int, mask: Int = 0, x: Float = 500f, y: Float = 400f,
                     tool: Int = MotionEvent.TOOL_TYPE_MOUSE) {
                val properties = MotionEvent.PointerProperties().apply { id = 0; toolType = tool }
                val point = MotionEvent.PointerCoords().apply {
                    this.x = x
                    this.y = y
                    if (action == MotionEvent.ACTION_SCROLL) {
                        setAxisValue(MotionEvent.AXIS_VSCROLL, -1f)
                        setAxisValue(MotionEvent.AXIS_HSCROLL, 0.5f)
                    }
                }
                val kind = if (tool == MotionEvent.TOOL_TYPE_MOUSE) InputDevice.SOURCE_MOUSE else InputDevice.SOURCE_STYLUS
                val e = MotionEvent.obtain(100, 104, action, 1, arrayOf(properties), arrayOf(point),
                    0, mask, 1f, 1f, 6, 0, kind, 0)
                try {
                    when (action) {
                        MotionEvent.ACTION_DOWN, MotionEvent.ACTION_MOVE, MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL ->
                            page.root.dispatchTouchEvent(e)
                        else -> page.root.dispatchGenericMotionEvent(e)
                    }
                } finally { e.recycle() }
            }
            fun buttons() = calls.filter { it.first == "hardwareButton" }.map {
                (it.second[1] as Byte).toInt() to (it.second[2] as Boolean)
            }
            send(MotionEvent.ACTION_HOVER_MOVE)
            send(MotionEvent.ACTION_BUTTON_PRESS, MotionEvent.BUTTON_SECONDARY)
            assertTrue(calls.isEmpty())
            page.reflect(SessionEvent.Access(44u, emptyList(), false, true))
            send(MotionEvent.ACTION_DOWN, 1, y = 110f) // Above the 2:1 image.
            send(MotionEvent.ACTION_UP, y = 110f)
            assertTrue(calls.isEmpty())
            repeat(15) { send(MotionEvent.ACTION_HOVER_MOVE, x = 90f + it) }
            send(MotionEvent.ACTION_HOVER_MOVE, x = 750f)
            assertTrue(calls.isEmpty())
            compose.mainClock.advanceTimeBy(80)
            org.robolectric.Shadows.shadowOf(android.os.Looper.getMainLooper())
                .idleFor(80, java.util.concurrent.TimeUnit.MILLISECONDS)
            assertEquals(listOf("pointerPosition"), calls.map { it.first })
            assertEquals(listOf<Any>(44L, 750000, 500000), calls.single().second)
            for ((i, bit) in listOf(1, 2, 4).withIndex()) {
                send(MotionEvent.ACTION_DOWN, bit)
                send(MotionEvent.ACTION_BUTTON_PRESS, bit)
                send(MotionEvent.ACTION_MOVE, bit, x = 640f)
                send(MotionEvent.ACTION_BUTTON_RELEASE, y = 110f)
                send(MotionEvent.ACTION_UP, y = 110f)
                assertEquals(listOf(i + 1 to true, i + 1 to false), buttons().takeLast(2))
            }
            assertEquals(6, buttons().size)
            send(MotionEvent.ACTION_SCROLL)
            val delta = calls.last()
            assertEquals("pointerDelta", delta.first)
            assertTrue((delta.second[1] as Double) > 0 && (delta.second[2] as Double) < 0)
            assertEquals(true, delta.second[3])
            page.toggleMode()
            send(MotionEvent.ACTION_DOWN, tool = MotionEvent.TOOL_TYPE_STYLUS)
            send(MotionEvent.ACTION_MOVE, x = 630f, tool = MotionEvent.TOOL_TYPE_STYLUS)
            send(MotionEvent.ACTION_UP, x = 650f, tool = MotionEvent.TOOL_TYPE_STYLUS)
            assertEquals(listOf(1 to true, 1 to false), buttons().takeLast(2))
            assertTrue(calls.any { it.first == "pointerPosition" && it.second[1] == 650000 })
            send(MotionEvent.ACTION_DOWN, MotionEvent.BUTTON_STYLUS_PRIMARY, tool = MotionEvent.TOOL_TYPE_STYLUS)
            send(MotionEvent.ACTION_CANCEL, tool = MotionEvent.TOOL_TYPE_STYLUS)
            assertEquals(listOf(2 to true, 2 to false), buttons().takeLast(2))
            val mods = KeyEvent.META_CTRL_ON or KeyEvent.META_SHIFT_ON or KeyEvent.META_ALT_ON or KeyEvent.META_META_ON
            for (usage in listOf(KeyEvent.KEYCODE_TAB, KeyEvent.KEYCODE_ESCAPE, KeyEvent.KEYCODE_DPAD_RIGHT,
                KeyEvent.KEYCODE_F12)) {
                for (action in listOf(KeyEvent.ACTION_DOWN, KeyEvent.ACTION_UP)) {
                    assertTrue(page.hardware(KeyEvent(10, 11, action, usage, 0, mods, 6, 0, 0, InputDevice.SOURCE_KEYBOARD)))
                }
            }
            val keys = calls.filter { it.first == "hardwareKey" }.map { (it.second[1] as Short).toInt() }
            assertEquals(listOf(43, 41, 79, 69).flatMap { listOf(224, 225, 226, 227, it, it, 227, 226, 225, 224) }, keys)
            assertFalse(page.keyboardOpen)
            send(MotionEvent.ACTION_DOWN, 1)
            page.release()
            assertEquals("releaseHeld", calls.last().first)
            assertEquals(listOf(1 to true, 1 to false), buttons().takeLast(2))
            assertTrue(calls.all { it.second.first() == 44L })
            send(MotionEvent.ACTION_HOVER_MOVE)
            page.reflect(SessionEvent.Access(0u, emptyList(), false, false))
            val atRevoke = calls.size
            page.reflect(SessionEvent.Access(47u, emptyList(), false, true))
            compose.mainClock.advanceTimeBy(90)
            assertEquals(atRevoke, calls.size)
            page.end()
        }
    }

    @Test fun sensorNativePreviewFillsTheWindowWithoutStretching() {
        for (sensor in listOf(0, 90, 180, 270)) {
            for (rotation in 0..3) {
                for ((w, h) in listOf(1032f to 660f, 380f to 696f, 580f to 580f)) {
                    val transform = cameraTransform(android.util.Size(1280, 720), sensor, rotation, w, h)
                    val frame = android.graphics.RectF(0f, 0f, w, h)
                    transform.mapRect(frame)
                    val quarterTurn = (sensor / 90 + rotation) % 2 == 1
                    assertEquals(if (quarterTurn) 720f / 1280 else 1280f / 720, frame.width() / frame.height(), 0.001f)
                    assertEquals(w / 2f, frame.centerX(), 0.01f)
                    assertEquals(h / 2f, frame.centerY(), 0.01f)
                    assertTrue(frame.width() >= w - .01f && frame.height() >= h - .01f)
                    val axis = floatArrayOf(1f, 0f)
                    transform.mapVectors(axis)
                    assertTrue(when (rotation) {
                        0 -> axis[0] > 0
                        1 -> axis[1] < 0
                        2 -> axis[0] < 0
                        else -> axis[1] > 0
                    })
                }
            }
        }
    }

    @Test fun externalKeysStayInsideAnApprovedSession() {
        withViewer { activity ->
            val calls = mutableListOf<Pair<String, List<Any?>>>()
            val wire = sessionBridge { name, args -> calls += name to args }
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

    @Config(qualifiers = "sw390dp-w390dp-h844dp-mdpi")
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
            capture(page.root, 390, 820, "more-view")
            compose.onNodeWithText("Display 1").assertHeightIsAtLeast(48.dp).performClick()
            compose.onNodeWithText("Display 1 (Built-in)", substring = true).assertIsSelected().performClick()
            assertEquals(2f, page.screen.scaleX, 0.01f)
            click("Readable")
            assertEquals("Fit", page.zoom)
            assertEquals(1f, page.screen.scaleX, 0.01f)
            click("Fit")
            assertEquals("1:1", page.zoom)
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
            for ((route, label) in listOf(PeerRoute.LAN to "Wi-Fi", PeerRoute.DIRECT to "Direct P2P",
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
            control("More controls").performClick()
            capture(page.root, 820, 360, "more-wide")
            control("Disconnect").assertIsDisplayed().performClick()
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
            capture(home(ui, directMac), 320, 740, "large-paired")
            compose.onNodeWithText("Direct P2P").assertIsDisplayed()
            compose.onNodeWithText("Connect").assertIsDisplayed()
            val review = pages.review(local.nearview.core.InvitationPreview("macos",
                listOf("workstation.local", "fd12::3"), 49514u, code, 1u), code.reversed(), true, {}) {}
            capture(review, 320, 660, "large-review")
            val session = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SessionInterface::class.java)) { _, _, _ ->
                null
            } as SessionInterface
            val page = SessionScreen(ui, {}, {}, {}, {})
            page.attached(Controls(session), SessionEvent.Connected(1920u, 1080u, null, true, true))
            page.macros(Macro.defaults())
            capture(page.root, 320, 590, "large-view")
            control("More controls").performClick()
            control("Disconnect").assertIsDisplayed().assertWidthIsAtLeast(48.dp)
            assertTrue(control("Disconnect").getUnclippedBoundsInRoot().right <= 320.dp)
            control("Close menu").performClick()
            page.reflect(SessionEvent.Access(4u, listOf(225u), false, true))
            page.expand(true)
            capture(page.root, 320, 590, "large-controls")
            capture(page.root, 640, 275, "large-landscape")
            control("Keyboard").performClick()
            page.insets(androidx.core.graphics.Insets.NONE, 158)
            control("Command, tap once").performClick()
            capture(page.root, 640, 275, "large-ime")
            control("Dismiss keyboard").assertIsDisplayed().assertHeightIsAtLeast(48.dp)
            control("Type / Dictate").performClick()
            compose.onNode(hasSetTextAction()).performTextInput("line\ntwo")
            capture(page.root, 640, 275, "large-compose")
            control("Dismiss keyboard").assertIsDisplayed().assertHeightIsAtLeast(48.dp).performClick()
            page.insets(androidx.core.graphics.Insets.NONE, 0)
            assertTrue(page.draft.isEmpty())
            var muted = false
            val panels = Panels(page, { emptyList() }) { _, _ -> fail("Unexpected save") }
            panels.audio(true, false, 67) { value, _ -> muted = value }
            capture(page.root, 320, 620, "large-audio")
            page.root.button("Mute host audio").performClick()
            assertTrue(muted)
            panels.audioOff()
            assertTrue(page.root.nodes().filterIsInstance<TextView>().any { it.text.toString() == "No host audio" })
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
            review.button("Codes match · Request pairing").performClick()
            assertEquals("direct_only", selected)
            val origins = listOf("https://one.invalid", "https://two.invalid")
            val prefilled = pages.reviewDirect(code, code.reversed(), {}, origins) { selected = it }
            assertEquals(origins.joinToString("\n"), prefilled.nodes().filterIsInstance<EditText>().single().text.toString())
            assertTrue(prefilled.button("Test Relays").isEnabled)
            assertEquals("direct_only", selected)
            prefilled.button("Codes match · Request pairing").performClick()
            assertEquals(origins.joinToString("\n"), selected)
            selected = "direct_only"
            val relay = pages.relay("auto", {}) { selected = it }
            relay.button("Custom Relays").performClick()
            val input = relay.nodes().filterIsInstance<EditText>().single()
            assertFalse(input.isSaveEnabled)
            input.setText("http://relay.invalid/path")
            assertFalse(relay.button("Test Relays").isEnabled)
            relay.button("Save").performClick()
            assertEquals("direct_only", selected)
            capture(relay, 320, 720, "peer-relay")
            input.setText("https://relay.invalid")
            relay.button("Save").performClick()
            assertEquals("https://relay.invalid", selected)
            val paired = home(Ui(activity), directMac, selected) {
                if (it == "Relays") selected = ""
            }
            capture(paired, 390, 820, "peer-paired")
            assertFalse(paired.nodes().filterIsInstance<TextView>().any { it.text.contains("nv3.") })
            compose.onNodeWithText("Custom Relay").assertHeightIsAtLeast(48.dp).performClick()
            assertTrue(selected.isEmpty())
            selected = "custom"
            control("Settings and relays").performClick()
            compose.onNodeWithText("Relay Settings · Custom Relays").performScrollTo().performClick()
            assertTrue(selected.isEmpty())
        }
    }
}
