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
    private var paused = false
    private var capable = false
    private var waiting = false
    val hostInteractiveAuthorized get() = epoch != 0uL
    val interactive get() = hostInteractiveAuthorized && !paused && !waiting
    val canToggle get() = hostInteractiveAuthorized && capable && !waiting

    fun toggleInput(): Boolean {
        if (!canToggle) return false
        val enable = !interactive
        waiting = true
        physical.clear()
        borrowed.clear()
        held = emptySet()
        return try {
            session.setInputEnabled(epoch, enable)
            true
        } catch (_: Exception) {
            revoke()
            false
        }
    }

    fun reflect(grant: ULong, keys: List<UShort>, paused: Boolean = false, canToggle: Boolean = false) {
        // Do not resurrect held state from feedback emitted before the mode change.
        if (waiting && grant == epoch && grant != 0uL) return
        waiting = false
        this.paused = paused
        capable = canToggle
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

/** One replaceable position or accumulated relative travel per display tick. */
internal class PointerFrames {
    var fps = 60
    private var lastNs: Long? = null
    private var point: Pair<UInt,UInt>? = null
    private var dx = 0.0
    private var dy = 0.0
    val pending get() = point != null || dx != 0.0 || dy != 0.0

    fun position(value: Pair<UInt,UInt>) {
        point = value
        dx = 0.0
        dy = 0.0
    }
    fun move(x: Double, y: Double) {
        if (!x.isFinite() || !y.isFinite()) return
        point = null
        dx += x
        dy += y
    }
    fun clear() {
        point = null
        dx = 0.0
        dy = 0.0
        lastNs = null
    }
    fun send(now: Long, input: Controls?, edge: Boolean = false) {
        if (!pending) return
        val interval = if (fps > 60) 8_333_333L else 16_666_666L
        if (!edge && lastNs?.let { now >= it && now - it + 500_000L < interval } == true) return
        val target = point
        if (target != null) input?.position(target) else input?.move(dx, dy, false)
        clear()
        lastNs = now
    }
}

internal class CursorProjection {
    private var x = 0.5
    private var y = 0.5
    private var width = 0
    private var height = 0
    private var through = 0u
    private var target: Pair<Double, Double>? = null
    private var visible = false
    val correcting get() = target != null

    fun move(dx: Double, dy: Double, logicalWidth: Double, logicalHeight: Double) {
        val w = if (width > 0) width.toDouble() else logicalWidth
        val h = if (height > 0) height.toDouble() else logicalHeight
        x = (x + dx / (w - 1).coerceAtLeast(1.0)).coerceIn(0.0, 1.0)
        y = (y + dy / (h - 1).coerceAtLeast(1.0)).coerceIn(0.0, 1.0)
        visible = true
        target = null
    }
    fun reconcile(sample: local.nearview.core.SessionEvent.Cursor, pending: Boolean) {
        if (sample.through < through) return
        through = sample.through
        width = sample.width.toInt()
        height = sample.height.toInt()
        if (pending) return
        target = sample.x.toDouble() / 1e6 to sample.y.toDouble() / 1e6
        if (!visible) step(true)
    }
    fun step(reduced: Boolean) {
        val goal = target ?: return
        val dx = goal.first - x
        val dy = goal.second - y
        if (reduced || maxOf(kotlin.math.abs(dx) * width, kotlin.math.abs(dy) * height) < 0.25) {
            x = goal.first
            y = goal.second
            target = null
        } else {
            x += 0.42 * dx
            y += 0.42 * dy
        }
        visible = true
    }
    fun local(left: Double, top: Double, width: Double, height: Double): Pair<Double,Double>? =
        if (visible) (left + x * width) to (top + y * height) else null
}
