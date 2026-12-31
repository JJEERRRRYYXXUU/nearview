package local.nearview.viewer

import android.app.Activity
import android.text.InputType
import android.view.KeyEvent
import android.view.inputmethod.EditorInfo
import java.lang.reflect.Proxy
import local.nearview.core.MobileLedger
import local.nearview.core.SessionInterface
import local.nearview.core.composeParts
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], manifest = Config.NONE)
class KeyboardTest {
    @Test fun liveInputCommitsOnlyFinishedUnicodeAndRejectsOldConnections() {
        Robolectric.buildActivity(Activity::class.java).setup().use { controller ->
            var enabled = true
            val messages = mutableListOf<String>()
            val keys = mutableListOf<Int>()
            var composition = ""
            val editor = LiveInput(controller.get(), { enabled }, { messages.add(it) }, { keys.add(it) },
                { composition = it }, { enabled = false })
            val attributes = EditorInfo()
            val connection = checkNotNull(editor.onCreateInputConnection(attributes))
            assertTrue(attributes.inputType and InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS != 0)
            assertTrue(attributes.imeOptions and EditorInfo.IME_FLAG_NO_FULLSCREEN != 0)
            assertTrue(connection.setComposingText("ni", 1))
            assertTrue(connection.setComposingText("你好", 1))
            assertEquals("你好", composition)
            assertTrue(messages.isEmpty())
            assertTrue(connection.commitText("您好", 1))
            assertTrue(connection.finishComposingText())
            assertTrue(connection.setComposingText("é🎹", 1))
            assertTrue(connection.deleteSurroundingTextInCodePoints(1, 0))
            assertTrue(connection.finishComposingText())
            assertTrue(connection.commitText("⚡️", 1))
            assertTrue(connection.commitText("\r\n", 1))
            assertTrue(connection.sendKeyEvent(KeyEvent(KeyEvent.ACTION_DOWN, KeyEvent.KEYCODE_DEL)))
            assertTrue(connection.sendKeyEvent(KeyEvent(KeyEvent.ACTION_UP, KeyEvent.KEYCODE_DEL)))
            assertTrue(connection.commitText("\t", 1))
            assertTrue(connection.deleteSurroundingText(0, 1))
            assertFalse(connection.deleteSurroundingText(9999, 0))
            val fresh = checkNotNull(editor.onCreateInputConnection(EditorInfo()))
            assertFalse(connection.commitText("stale", 1))
            fresh.setComposingText("not submitted", 1)
            fresh.closeConnection()
            assertFalse(fresh.finishComposingText())
            enabled = false
            assertNull(editor.onCreateInputConnection(EditorInfo()))
            assertEquals(listOf("您好", "é", "⚡️"), messages)
            assertEquals(listOf(40, 42, 43, 76), keys)
        }
    }

    @Test fun latchLockChipsAndComposeRespectTheSameRustLedgerAcrossCutoffs() {
        val ledger = MobileLedger()
        ledger.use {
            val edges = mutableListOf<Int>()
            val wire = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SessionInterface::class.java)) { _, method, args ->
                val values = args.orEmpty()
                val name = method.name.substringBefore('-')
                fun usage(i: Int) = (values[i] as Short).toInt()
                when (name) {
                    "modifier" -> {
                        val down = values[2] as Boolean
                        assertTrue(ledger.transition(usage(1), down))
                        edges += if (down) usage(1) else -usage(1)
                    }
                    "tapKey" -> {
                        assertTrue(ledger.transition(usage(1), true))
                        assertTrue(ledger.transition(usage(1), false))
                        edges += usage(1)
                    }
                    "chord" -> edges += usage(2)
                    "compose" -> {
                        assertTrue(ledger.releaseAll().isEmpty())
                        assertEquals("first\n第二行\t🍉", values[1] as String)
                    }
                    "setInputEnabled", "releaseHeld" -> edges += ledger.releaseAll().map { key -> -key }
                    else -> fail("Unexpected command $name")
                }
                null
            } as SessionInterface
            val input = Controls(wire)
            assertFalse(input.latch(227, 100))
            input.reflect(3u, emptyList(), canToggle = true)
            // Only consecutive, monotonic taps on the same key can lock.
            assertTrue(input.latch(227, 10))
            assertTrue(input.latch(226, 20))
            assertTrue(input.latch(227, 30))
            assertEquals(mapOf(226 to false), input.sticky)
            assertTrue(input.latch(226, 40))
            assertTrue(input.sticky.isEmpty())
            assertTrue(input.latch(225, 60))
            assertTrue(input.latch(225, 59))
            assertTrue(input.sticky.isEmpty() && ledger.releaseAll().isEmpty())
            assertEquals(listOf(227, 226, -227, -226, 225, -225), edges)
            edges.clear()
            assertTrue(input.latch(227, 100))
            assertEquals(false, input.sticky[227])
            assertEquals(listOf("Copy", "Paste", "Cut", "Undo", "Redo", "All", "Spotlight", "Switch App",
                "Save", "Close"), input.shortcuts.map { it.name })
            assertTrue(input.type("c"))
            assertTrue(input.sticky.isEmpty())
            assertEquals(listOf(227, 6, -227), edges)
            assertTrue(input.latch(224, 810))
            assertTrue(input.latch(224, 968))
            assertEquals(true, input.sticky[224])
            assertEquals(listOf("Ctrl+C", "Ctrl+D", "Ctrl+Z", "Ctrl+L", "Ctrl+R"), input.shortcuts.map { it.name })
            input.shortcuts.forEach { assertTrue(input.shortcut(it)) }
            assertTrue(input.softKey(69))
            assertTrue(input.latch(224, 990))
            assertEquals(listOf(224, 6, 7, 29, 15, 21, 69, -224), edges.drop(3))
            assertTrue(input.latch(226, 1230))
            assertFalse(input.type("漢字"))
            assertTrue(input.latch(226, 1800))
            assertTrue(input.type("first\n第二行\t🍉"))
            repeat(4) { assertTrue(input.latch(224 + it, 2120)) }
            input.release()
            assertEquals(listOf(-227, -226, -225, -224), edges.takeLast(4))
            assertTrue(input.sticky.isEmpty() && ledger.releaseAll().isEmpty())
            assertTrue(input.latch(225, 2800))
            assertTrue(input.toggleInput())
            assertTrue(input.sticky.isEmpty() && ledger.releaseAll().isEmpty())
            assertFalse(input.softKey(40))
            assertFalse(input.type("c"))
            input.reflect(0uL, emptyList())
            assertFalse(input.latch(227, 2900))
        }
    }

    @Test fun compositionPreservesLineBreaksWithoutInjectingAnExtraReturn() {
        val value = "家".repeat(341) + "🍉\r\nline\t2"
        assertTrue(validDraft(value))
        assertEquals(listOf("家".repeat(341), "🍉", "\n", "line", "\t", "2"), composeParts(value))
        for (invalid in listOf("", "\u0000", "x\u007f", "\uD800", "🍉".repeat(2049), "\n".repeat(33))) {
            assertFalse(validDraft(invalid))
        }
    }
}
