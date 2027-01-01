package local.nearview.viewer

import android.content.Context
import android.text.InputType
import android.view.KeyEvent
import android.view.View
import android.view.inputmethod.BaseInputConnection
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputConnection
import android.view.inputmethod.InputMethodManager

/** Live typing has no editable history, selection, prediction or implicit
 * command submission. Keep an IME's unfinished composition locally until
 * commit. Each connection dies with this keyboard opening and grant. */
internal class LiveInput(
    context: Context,
    private val active: () -> Boolean,
    private val commit: (String) -> Boolean,
    private val press: (Int) -> Boolean,
    private val composing: (String) -> Unit,
    private val dismiss: () -> Unit,
) : View(context) {
    // Layout inspection and inflation have no authorized session.
    constructor(context: Context) : this(context, { false }, { false }, { false }, {}, {})

    private var serial = 0

    init {
        isSaveEnabled = false
        isFocusableInTouchMode = true
        importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
        importantForAutofill = IMPORTANT_FOR_AUTOFILL_NO
    }

    // Focus requests and their one-frame retry have the same lifetime as
    // the connection. Retiring a field cancels both before the next opens.
    private val retry = Runnable {
        if (active() && isAttachedToWindow && isFocused) {
            context.getSystemService(InputMethodManager::class.java)?.showSoftInput(this, 0)
        }
    }
    private val focusEditor = Runnable {
        if (isAttachedToWindow && active() && requestFocus()) {
            context.getSystemService(InputMethodManager::class.java)?.let { keyboard ->
                keyboard.restartInput(this)
                if (!keyboard.showSoftInput(this, 0)) postOnAnimation(retry)
            }
        }
    }

    fun show() {
        removeCallbacks(focusEditor)
        removeCallbacks(retry)
        post(focusEditor)
    }

    fun retire() {
        serial++
        removeCallbacks(focusEditor)
        removeCallbacks(retry)
    }

    override fun onDetachedFromWindow() {
        retire()
        super.onDetachedFromWindow()
    }

    override fun onKeyPreIme(keyCode: Int, event: KeyEvent): Boolean {
        if (keyCode == KeyEvent.KEYCODE_BACK && active()) {
            if (event.action == KeyEvent.ACTION_UP && !event.isCanceled) dismiss()
            return true
        }
        return super.onKeyPreIme(keyCode, event)
    }

    override fun onCheckIsTextEditor() = active()

    override fun onCreateInputConnection(outAttrs: EditorInfo): InputConnection? {
        if (!active()) return null
        val token = ++serial
        outAttrs.inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS or
            InputType.TYPE_TEXT_FLAG_MULTI_LINE
        outAttrs.imeOptions = EditorInfo.IME_ACTION_NONE or EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING or
            EditorInfo.IME_FLAG_NO_FULLSCREEN or EditorInfo.IME_FLAG_NO_EXTRACT_UI
        outAttrs.initialSelStart = 0
        outAttrs.initialSelEnd = 0
        return object : BaseInputConnection(this, true) {
            private var open = true
            private fun valid() = open && serial == token && active()

            override fun closeConnection() {
                open = false
                editable?.clear()
                super.closeConnection()
            }

            override fun setComposingText(text: CharSequence?, newCursorPosition: Int): Boolean {
                if (!valid() || text == null || text.length > 8192) return false
                val accepted = super.setComposingText(text, newCursorPosition)
                if (accepted) composing(text.toString())
                return accepted
            }

            override fun finishComposingText(): Boolean {
                if (!valid()) return false
                val pending = editable?.toString().orEmpty()
                return commitText(pending, 1)
            }

            override fun commitText(text: CharSequence?, newCursorPosition: Int): Boolean {
                if (!valid() || text == null || text.length > 8192) return false
                val value = text.toString()
                editable?.clear()
                composing("")
                return when (value) {
                    "" -> true
                    "\n", "\r", "\r\n" -> press(40)
                    "\t" -> press(43)
                    else -> commit(value)
                }
            }

            private fun delete(before: Int, after: Int, points: Boolean): Boolean {
                if (!valid() || before !in 0..32 || after !in 0..32) return false
                val local = editable?.toString().orEmpty()
                if (local.isNotEmpty()) {
                    // Do not backspace on the host for an uncommitted syllable.
                    val end = if (points) local.offsetByCodePoints(0,
                        (local.codePointCount(0, local.length) - before).coerceAtLeast(0))
                    else (local.length - before).coerceAtLeast(0)
                    return setComposingText(local.take(end).dropLastWhile { it.isHighSurrogate() }, 1)
                }
                repeat(before) { if (!press(42)) return false }
                repeat(after) { if (!press(76)) return false }
                return true
            }

            override fun deleteSurroundingText(beforeLength: Int, afterLength: Int) =
                delete(beforeLength, afterLength, false)

            override fun deleteSurroundingTextInCodePoints(beforeLength: Int, afterLength: Int) =
                delete(beforeLength, afterLength, true)

            override fun performEditorAction(actionCode: Int) = valid() && press(40)

            override fun sendKeyEvent(event: KeyEvent): Boolean {
                if (!valid() || event.isCanceled) return false
                if (event.action == KeyEvent.ACTION_UP) return true
                if (event.action != KeyEvent.ACTION_DOWN) return false
                return when (val usage = usbKey(event.keyCode)) {
                    42 -> delete(1, 0, true)
                    in 40..43, in 58..69, in 74..82 -> press(checkNotNull(usage))
                    else -> event.unicodeChar.takeIf { it in 1..Character.MAX_CODE_POINT }?.let {
                        commitText(String(Character.toChars(it)), 1)
                    } ?: false
                }
            }
        }
    }
}
