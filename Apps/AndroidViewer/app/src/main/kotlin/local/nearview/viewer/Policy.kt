package local.nearview.viewer

import local.nearview.core.Peer
import local.nearview.core.SessionInterface
import kotlin.math.roundToInt

/** Only the resumed Activity owns this object. No saved-state or disk representation. */
internal class ReturnIntent {
    private var peer: Peer? = null
    private var generation: ULong? = null
    private var suspended = false
    private var attempts = 0

    fun connected(target: Peer, share: ULong?) {
        clear()
        if (share != null && share != 0uL) {
            peer = target
            generation = share
        }
    }

    fun pause() { suspended = generation != null }

    fun resume(target: Peer): ULong? {
        if (!suspended) return null
        suspended = false
        if (target != peer) {
            clear()
            return null
        }
        return generation
    }

    fun retry(target: Peer, retryable: Boolean): Pair<ULong, Long>? {
        val current = generation
        if (suspended || current == null) return null
        if (!retryable || peer != target || attempts >= DELAYS.size) {
            clear()
            return null
        }
        return current to DELAYS[attempts++]
    }

    fun clear() {
        generation = null
        peer = null
        suspended = false
        attempts = 0
    }

    private companion object {
        val DELAYS = longArrayOf(0, 250, 500, 1_000, 2_000, 3_000, 4_000, 5_000, 5_000, 5_000)
    }
}

internal data class Dimensions(val width: Int, val height: Int) {
    init { require(width > 0 && height > 0) }

    fun fit(box: Dimensions): Dimensions {
        val factor = minOf(box.width.toDouble() / width, box.height.toDouble() / height)
        return Dimensions((width * factor).roundToInt().coerceAtLeast(1), (height * factor).roundToInt().coerceAtLeast(1))
    }

    // Called only on the aspect-fitted SurfaceView, never its letterbox.
    fun point(x: Float, y: Float): Pair<UInt, UInt>? {
        if (x !in 0f..width.toFloat() || y !in 0f..height.toFloat()) return null
        return (x.toDouble() * 1_000_000 / width).roundToInt().toUInt() to
            (y.toDouble() * 1_000_000 / height).roundToInt().toUInt()
    }
}

internal val modifiers = linkedMapOf("Ctrl" to 224, "Alt" to 226, "Meta" to 227, "Shift" to 225)
internal val specialKeys = linkedMapOf(
    "Esc" to 41, "Tab" to 43, "Enter" to 40, "←" to 80, "↑" to 82, "↓" to 81, "→" to 79,
)
internal val shortcutKeys = specialKeys + ('A'..'Z').associate { it.toString() to (4 + it.code - 'A'.code) } +
    ("1234567890".mapIndexed { index, key -> key.toString() to 30 + index }).toMap()

internal class Macro(val label: String, val text: String = "", val key: Int = 0, val mods: List<Int> = emptyList()) {
    val snippet get() = key == 0

    init {
        require(label.isNotBlank() && label.codePointCount(0, label.length) <= 28 && printable(label))
        if (snippet) {
            require(mods.isEmpty() && text.toByteArray().size in 1..512 && printable(text))
        } else {
            require(text.isEmpty() && key in shortcutKeys.values && mods.size <= 4)
            require(mods.distinct().size == mods.size && mods.all { it in modifiers.values })
        }
    }

    private fun printable(s: String) = s.none { it.isISOControl() || it == '\u2028' || it == '\u2029' } &&
        s.toByteArray().toString(Charsets.UTF_8) == s

    companion object {
        const val LIMIT = 12
        fun defaults() = listOf(
            Macro("Ctrl+C", key = 6, mods = listOf(224)),
            Macro("Cmd+K", key = 14, mods = listOf(227)),
            Macro("Cmd+Tab", key = 43, mods = listOf(227)),
        )
    }
}

/** Mirrors the authenticated sender's access event. Never fabricates a key-up
 * or grants control from the UI. Admission is checked again in the Rust task. */
internal class Controls(private val session: SessionInterface) {
    private var epoch = 0uL
    private val physical = mutableSetOf<Int>()
    private val borrowed = mutableSetOf<Int>()
    var held: Set<Int> = emptySet()
        private set
    val interactive get() = epoch != 0uL

    fun reflect(grant: ULong, keys: List<UShort>) {
        if (epoch != grant) {
            physical.clear()
            borrowed.clear()
        }
        epoch = grant
        held = if (interactive) keys.map { it.toInt() }.toSet() else emptySet()
    }

    fun toggle(key: Int) = perform {
        require(key in modifiers.values && key !in physical)
        session.modifier(epoch, key.toUShort(), key !in held)
    }

    fun tap(key: Int) = perform {
        require(key in specialKeys.values)
        session.tapKey(epoch, key.toUShort())
    }

    fun run(macro: Macro) = perform {
        if (macro.snippet) {
            require(held.isEmpty())
            session.snippet(epoch, macro.text)
        } else {
            require(macro.mods.containsAll(held))
            session.chord(epoch, macro.mods.map { it.toUShort() }, macro.key.toUShort())
        }
    }

    fun click(point: Pair<UInt, UInt>?, secondary: Boolean) = perform {
        requireNotNull(point)
        session.click(epoch, point.first, point.second, secondary)
    }

    // An already-sticky modifier remains down after a physical tap.
    fun hardware(usage: Int, down: Boolean) = perform {
        if (down && physical.add(usage)) {
            if (usage in held) borrowed += usage
            else session.hardwareKey(epoch, usage.toUShort(), true)
        } else if (!down && physical.remove(usage) && !borrowed.remove(usage)) {
            session.hardwareKey(epoch, usage.toUShort(), false)
        }
    }

    fun relativeClick(secondary: Boolean) = perform { session.pointerClick(epoch, secondary) }
    fun drag(down: Boolean) = perform { session.pointerButton(epoch, false, down) }
    fun move(dx: Double, dy: Double, scroll: Boolean) = perform { session.pointerDelta(epoch, dx, dy, scroll) }
    fun position(point: Pair<UInt, UInt>) = perform { session.pointerPosition(epoch, point.first, point.second) }

    // Switching only changes an already authorized view. It never requests control.
    fun selectQuality(preset: Int): Boolean = preset in 1..3 &&
        runCatching { session.selectQuality(preset.toUByte()) }.isSuccess

    fun select(id: UInt): Boolean = runCatching { session.selectDisplay(id) }.isSuccess

    fun release() {
        physical.clear()
        borrowed.clear()
        if (interactive) runCatching { session.releaseHeld(epoch) }
        held = emptySet()
    }

    fun revoke() = reflect(0u, emptyList())

    private inline fun perform(action: () -> Unit): Boolean {
        if (!interactive) return false
        return try {
            action()
            true
        } catch (_: IllegalArgumentException) {
            false
        } catch (_: Exception) {
            revoke()
            false
        }
    }
}

/** Capacity in 10 ms Opus blocks. Keep a narrow window even when Wi-Fi stalls. */
internal class PlaybackWindow {
    private val queue = ArrayDeque<ShortArray>()
    var wan = false
        set(value) {
            field = value
            trim()
        }
    val depthMs get() = queue.size * 10
    val limitMs get() = if (wan) 40 else 60
    fun push(block: ShortArray) {
        require(block.size == 960)
        queue.addLast(block)
        trim()
    }
    private fun trim() {
        while (depthMs > limitMs) queue.removeFirst().fill(0)
    }
    fun next(): ShortArray? = queue.removeFirstOrNull()
    fun clear() {
        while (queue.isNotEmpty()) queue.removeFirst().fill(0)
    }
}
