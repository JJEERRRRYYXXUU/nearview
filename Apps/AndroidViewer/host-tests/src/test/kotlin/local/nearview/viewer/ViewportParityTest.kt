package local.nearview.viewer

import java.io.File
import local.nearview.core.*
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], manifest = Config.NONE)
class ViewportParityTest {
    @Test fun sharedInitialModeInSplitAndExpandedWindows() {
        val json = JSONObject(File(checkNotNull(System.getProperty("nearview.vectors"))).readText())
        val cases = json.getJSONArray("initialViewport")
        assertTrue(cases.length() >= 10)
        repeat(cases.length()) { index ->
            val row = cases.getJSONObject(index)
            val screen = row.getJSONArray("screen")
            val actual = initialViewportMode(screen.getDouble(0), screen.getDouble(1), row.getBoolean("tablet"))
            assertEquals(ViewportMode.valueOf(row.getString("mode").uppercase()), actual)
        }
    }

    @Test fun presetsEdgesAndKeyboardMatchTheAppleAndRustVectors() {
        val json = JSONObject(File(checkNotNull(System.getProperty("nearview.vectors"))).readText())
        val cases = json.getJSONArray("phoneViewport")
        for (i in 0 until cases.length()) {
            val row = cases.getJSONObject(i)
            fun n(name: String, index: Int) = row.getJSONArray(name).getDouble(index)
            fun verify(name: String, x: Double, y: Double) {
                assertEquals(n(name, 0), x, 1e-8)
                assertEquals(n(name, 1), y, 1e-8)
            }
            val base = MobileViewport(n("screen", 0), n("screen", 1), n("video", 0), n("video", 1), 1.0, 0.0, 0.0)
            val density = row.getDouble("density")
            val frame = frameForMode(base, ViewportMode.valueOf(row.getString("mode").uppercase()), density)
            assertEquals(row.getDouble("scale"), frame.scale, 1e-8)
            verify("size", frame.width, frame.height)
            val view = base.copy(scale = frame.scale)
            val x = n("focus", 0)
            val y = n("focus", 1)
            val edge = followCursor(view, x, y, 0.18)
            verify("follow", edge.panX, edge.panY)
            val keyboard = keyboardFrame(view, row.getDouble("inset"), density, x, y)
            verify("keyboard", keyboard.panX, keyboard.panY)
            val presented = view.copy(panX = keyboard.panX, panY = keyboard.panY)
            val restored = stepPan(presented, 0.0, 0.0, 16.0, density, true)
            assertEquals(frame, restored)
            assertEquals(frame, keyboardFrame(view, 0.0, density, x, y))
        }
    }

    @Test fun keyboardEdgesAreBoundedBeforeTheyReachTheWire() {
        assertEquals(1.toUByte(), stickyTap(false, false, 0u))
        assertEquals(2.toUByte(), stickyTap(true, false, 200u))
        assertEquals(0.toUByte(), stickyTap(true, true, 100u))
        assertEquals(6.toUShort(), shortcutUsage("C"))
        assertNull(shortcutUsage("好"))
        assertEquals(listOf("雪🙂", "\n", "A", "\t", "B"), composeParts("雪🙂\r\nA\tB"))
        assertFalse(composeValid("\n".repeat(33)))
        assertTrue(composeValid("文".repeat(1400)))
    }
}
