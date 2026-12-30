package local.nearview.viewer

import android.app.Activity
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
@Config(sdk = [35], manifest = Config.NONE, qualifiers = "w390dp-h844dp-mdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class PreviewTest {
    private val code = "EFAD 7241 191B AA8C 3095 50DC 174F 9706"
    private fun capture(view: View, w: Int, h: Int, name: String) {
        val width = view.context.dp(w)
        val height = view.context.dp(h)
        // This standalone root has no ViewRootImpl to schedule subsequent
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
        Robolectric.buildActivity(Activity::class.java).setup().use { controller ->
            val activity = controller.get()
            val pages = PairPages(Ui(activity))
            var taps = ""
            val welcome = pages.welcome(code, null, { taps += "C" }, { taps += "P" }, { taps += "M" })
            capture(welcome, 390, 820, "pair")
            welcome.button("Scan QR code").performClick()
            welcome.button("Enter pairing code").performClick()
            welcome.button("Enter host details").performClick()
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
            val paired = pages.paired(Peer("workstation.local", 49514u, code), null, true, true, { _, _ -> }, {})
            capture(paired, 390, 820, "paired")
        }
    }

    @Test fun roleButtonRequiresMacApprovalAndResumesFromPausedGrant() {
        Robolectric.buildActivity(Activity::class.java).setup().use { controller ->
            val calls = mutableListOf<String>()
            val session = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SessionInterface::class.java)) { _, method, _ ->
                calls += method.name.substringBefore('-')
                null
            } as SessionInterface
            val page = SessionScreen(Ui(controller.get()), {}, {}, {}, {})
            page.attached(Controls(session), SessionEvent.Connected(960u, 540u, 1u, false, true))
            val pill = page.root.button("View Only (Approve on Mac)")
            assertFalse(pill.isEnabled)
            var epoch = 17uL
            page.reflect(SessionEvent.Access(epoch, emptyList(), false, true))
            repeat(5) {
                assertTrue(page.root.button("Interactive").performClick())
                assertFalse(pill.isEnabled || page.screen.isClickable)
                page.reflect(SessionEvent.Access(++epoch, emptyList(), true, true))
                assertTrue(page.root.button("View Only").performClick())
                page.reflect(SessionEvent.Access(++epoch, emptyList(), false, true))
                assertTrue(page.screen.isClickable)
            }
            page.reflect(SessionEvent.Access(0u, emptyList(), false, false))
            assertTrue(!pill.isEnabled && !page.screen.isClickable)
            assertEquals(10, calls.count { it == "setInputEnabled" })
        }
    }

    @Test fun surfaceFitSurvivesControlAndPointerChanges() {
        Robolectric.buildActivity(Activity::class.java).setup().use { controller ->
            val session = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SessionInterface::class.java)) { _, _, _ ->
                null
            } as SessionInterface
            for ((width, height, tall) in listOf(Triple(390, 820, false), Triple(820, 390, false),
                                                 Triple(390, 820, true), Triple(820, 390, true))) {
                val page = SessionScreen(Ui(controller.get()), {}, {}, {}, {})
                val source = if (tall) SessionEvent.Connected(1080u, 1920u, 1u, false, true)
                             else SessionEvent.Connected(1920u, 1080u, 1u, false, true)
                page.attached(Controls(session), source)
                val original = page.screen
                fun dimensions(mode: String): Pair<Int, Int> {
                    capture(page.root, width, height, "surface-$width-$tall-$mode")
                    assertTrue(original === page.screen && page.screen.width > 0 && page.screen.height > 0)
                    return page.screen.width to page.screen.height
                }
                val before = dimensions("locked")
                page.reflect(SessionEvent.Access(1uL, emptyList(), false, true))
                assertEquals(before, dimensions("touch"))
                page.root.button("Touch").performClick()
                page.reconcile(SessionEvent.Cursor(400000u, 500000u, source.width, source.height, 5u))
                assertEquals(before, dimensions("trackpad"))
                page.expand(true)
                assertEquals(before, dimensions("dev"))
                page.reflect(SessionEvent.Access(2uL, emptyList(), true, true))
                assertEquals(before, dimensions("paused"))
                assertTrue(page.root.nodes().filterIsInstance<TextView>().any { it.text == "Control paused" })
                page.reflect(SessionEvent.Access(0uL, emptyList(), false, false))
                assertTrue(page.root.nodes().filterIsInstance<TextView>().any { it.text == "Mac approval required" })
            }
        }
    }

    @Test fun externalKeysStayInsideAnApprovedSession() {
        Robolectric.buildActivity(Activity::class.java).setup().use { controller ->
            val calls = mutableListOf<Pair<String, List<Any?>>>()
            val wire = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SessionInterface::class.java)) { _, method, args ->
                calls += method.name.substringBefore('-') to args.orEmpty().toList()
                null
            } as SessionInterface
            val page = SessionScreen(Ui(controller.get()), {}, {}, {}, {})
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
        Robolectric.buildActivity(Activity::class.java).setup().use { controller ->
            val calls = mutableListOf<String>()
            val wire = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SessionInterface::class.java)) { _, method, _ ->
                calls += method.name.substringBefore('-')
                null
            } as SessionInterface
            var prefs = SessionLayout(trackpad = true, dev = true)
            repeat(5) { i ->
                val page = SessionScreen(Ui(controller.get()), {}, {}, {}, {})
                val input = Controls(wire)
                page.restoreLayout(prefs)
                page.pending(true)
                page.attached(input, SessionEvent.Connected(1728u, 1080u, 7u, true, true))
                assertFalse(input.interactive)
                assertTrue(page.root.button("Quality").visibility == View.GONE)
                page.quality(SessionEvent.Quality(1u, 2880u, 1800u, 2560u, 1600u, 20u, 3u), true)
                page.rates(true, 7500u, 12000u)
                page.reflect(SessionEvent.Access(i.toULong() + 1uL, emptyList(), false, true))
                assertTrue(input.interactive && input.held.isEmpty())
                assertTrue(page.root.button("Trackpad").contentDescription.contains("Touch"))
                assertTrue(page.root.button("Hide").isEnabled)
                page.reflect(SessionEvent.Access(i.toULong() + 1uL, listOf(227u), false, true))
                if (i == 0) {
                    capture(page.root, 390, 820, "quality")
                    assertTrue(page.root.button("Quality").contentDescription.contains("Sharp Text"))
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
        Robolectric.buildActivity(Activity::class.java).setup().use { controller ->
            val activity = controller.get()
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
            assertTrue(page.root.button("Display 1").height >= activity.dp(48))
            page.root.button("Zoom in").performClick()
            assertEquals(2f, page.screen.scaleX, 0.01f)
            page.switched(local.nearview.core.SwitchedMonitor(2u, 1920u, 1080u, 1.0))
            assertEquals(1f, page.screen.scaleX, 0.01f)
            assertTrue(page.root.button("Display 2").contentDescription.contains("active"))
            assertFalse(calls.any { it.startsWith("pointer") })
            page.displays(inventory)
            assertFalse(page.screen.isClickable)
            page.reflect(SessionEvent.Access(11u, emptyList(), false, true))
            page.root.button("Touch").performClick()
            assertTrue(page.root.button("Trackpad").contentDescription.contains("Touch"))
            page.reflect(SessionEvent.Access(11u, listOf(224u,225u), false, true))
            page.expand(true)
            page.path(true, 103u)
            capture(page.root, 390, 820, "controls")
            for ((route, label) in listOf(PeerRoute.LAN to "LAN", PeerRoute.DIRECT to "Direct P2P",
                PeerRoute.RELAY to "Public Relay", PeerRoute.CUSTOM_RELAY to "Custom Relay")) {
                page.path(false, 0u, PeerPath(route, 107.0, 77.0, 30.0, 0.0))
                val line = page.root.nodes().filterIsInstance<TextView>().single { it.text.contains(label) }
                assertEquals("⚠ $label · 107 ms", line.text.toString())
                assertEquals("$label, round trip 107 milliseconds, minimum 77, queue delay 30 milliseconds",
                    line.contentDescription.toString())
                if (route == PeerRoute.RELAY) capture(page.root, 390, 820, "peer-session")
            }
            assertTrue(page.root.button("Ctrl").isSelected)
            assertTrue(page.root.button("Ctrl").contentDescription.contains("release"))
            assertTrue(page.root.button("Clear").contentDescription.contains("Ctrl, Shift"))
            page.root.button("Clear").performClick()
            assertFalse(page.root.button("Ctrl").isSelected)
            assertTrue(calls.any { it.startsWith("releaseHeld") })
            calls.clear()
            page.reflect(SessionEvent.Access(11u, listOf(225u), false, true))
            page.root.button("Hide").performClick()
            assertTrue(calls.any { it.startsWith("releaseHeld") })
            page.reflect(SessionEvent.Access(11u, emptyList(), false, true))
            page.expand(true)
            capture(page.root, 820, 360, "landscape")
            page.root.button("Disconnect").performClick()
            assertTrue(stopped)
        }
    }

    @Test fun largeTypeDarkModeAndKeyboardRetainEndAndAccessibleAudioControls() {
        Robolectric.buildActivity(Activity::class.java).setup().use { controller ->
            val app = controller.get()
            val config = Configuration(app.resources.configuration).apply {
                uiMode = Configuration.UI_MODE_TYPE_NORMAL or Configuration.UI_MODE_NIGHT_YES
                fontScale = 2f
            }
            val dark = android.view.ContextThemeWrapper(app.createConfigurationContext(config),
                android.R.style.Theme_Material_NoActionBar)
            val ui = Ui(dark)
            assertTrue(ui.colors.dark)
            val pages = PairPages(ui)
            capture(pages.welcome(code, null, {}, {}, {}), 320, 640, "large-pair")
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
            assertEquals("Disconnect", page.root.button("End").contentDescription)
            assertTrue(page.root.button("End").right <= dark.dp(320))
            page.reflect(SessionEvent.Access(4u, listOf(225u), false, true))
            page.expand(true)
            capture(page.root, 320, 590, "large-controls")
            capture(page.root, 640, 275, "large-landscape")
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
            assertTrue("Field clipped below keyboard $rect", rect.bottom <= dark.dp(175))
            assertTrue("Field under header $rect", rect.top >= page.root.button("Back").bottom)
            panels.back()
            panels.back()
            assertFalse(page.editing)
        }
    }

    @Test fun macroValidationPersistsOnlyExplicitSavesAndShowsStorageErrors() {
        Robolectric.buildActivity(Activity::class.java).setup().use { controller ->
            val page = SessionScreen(Ui(controller.get()), {}, {}, {}, {})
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
        Robolectric.buildActivity(Activity::class.java).setup().use { controller ->
            val pages = PairPages(Ui(controller.get()))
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
            val paired = pages.paired(Peer("nv3.fixture", 49515u, code), null, true, true,
                { _, _ -> }, {}, selected) { selected = "" }
            capture(paired, 390, 820, "peer-paired")
            assertFalse(paired.nodes().filterIsInstance<TextView>().any { it.text.contains("nv3.") })
            paired.button("Relay policy · Custom Relays").performClick()
            assertTrue(selected.isEmpty())
        }
    }
}
