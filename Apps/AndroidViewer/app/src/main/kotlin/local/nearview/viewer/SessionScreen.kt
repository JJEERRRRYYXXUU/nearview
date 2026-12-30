package local.nearview.viewer

import android.graphics.Color
import android.view.Gravity
import android.view.KeyEvent
import android.view.ViewConfiguration
import android.widget.PopupMenu
import local.nearview.core.Monitor
import local.nearview.core.SwitchedMonitor
import android.view.MotionEvent
import android.view.SurfaceView
import android.view.View
import android.view.accessibility.AccessibilityNodeInfo
import android.view.inputmethod.InputMethodManager
import android.widget.Button
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView
import local.nearview.core.SessionEvent
import local.nearview.core.PeerPath
import local.nearview.core.PeerRoute
import kotlin.math.roundToInt

/** Presentation preferences only. No grant, modifier or queued action. */
internal data class SessionLayout(val trackpad: Boolean = false, val dev: Boolean = false)

/** A secure display slot that never extends into the controls or system bars.
 * The only pointer target is the aspect-fitted video rectangle. */
internal class SessionScreen(
    val ui: Ui,
    private val disconnect: () -> Unit,
    private val openSound: () -> Unit,
    private val edit: () -> Unit,
    private val explain: (String) -> Unit,
) {
    private val context = ui.context
    private val colors = ui.colors
    val root = FrameLayout(context).apply { setBackgroundColor(colors.base) }
    private val column = ui.column()
    private val stage: FrameLayout = object : FrameLayout(context) {
        private val secondary = Runnable {
            if (connected && !editing && isAttachedToWindow) pointer.longPress(input)
        }
        // Touch locations always belong to the unscaled stage. Inverse
        // projection rejects letterbox taps in direct mode.
        override fun dispatchTouchEvent(event: MotionEvent): Boolean {
            if (!connected || editing) return false
            try {
                if (event.actionMasked != MotionEvent.ACTION_MOVE) removeCallbacks(secondary)
                pointer.event(event, input)
                if (event.actionMasked == MotionEvent.ACTION_DOWN && pointer.mode == MobilePointer.Mode.TOUCH) {
                    postDelayed(secondary, ViewConfiguration.getLongPressTimeout().toLong())
                }
            } catch (_: Exception) {
                release()
            }
            return true
        }
    }.apply { setBackgroundColor(Color.BLACK) }
    val screen = SurfaceView(context).apply {
        setSecure(true)
        keepScreenOn = true
        contentDescription = "Shared desktop"
    }
    private val veil = ui.label("Connecting…", 19, true, Color.WHITE).apply {
        gravity = Gravity.CENTER
        setBackgroundColor(Color.BLACK)
        accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
    }
    private val marker = View(context).apply {
        importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
        background = android.graphics.drawable.GradientDrawable().apply {
            shape = android.graphics.drawable.GradientDrawable.OVAL
            setColor(Color.argb(225, 0, 0, 0))
            setStroke(ui.dp(2), Color.WHITE)
        }
        visibility = View.INVISIBLE
    }
    private val lockedRole = "View Only (Approve on Mac)"
    private val role = ui.button("View Only", Style.KEY) { toggleInput() }.apply {
        isEnabled = false
        accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
    }
    private val detail = ui.label("Connecting", 13, color = colors.quiet)
    private val audio = ui.button("Sound", Style.PLAIN, action = openSound)
    private val stop = ui.button("Disconnect", Style.DANGER, action = disconnect)
    private val dev = ui.button("Dev", Style.PLAIN, "Show developer keys") { expand(!expanded) }
    private val editButton = ui.button("Edit", Style.PLAIN, "Edit macros") {
        if (!input?.held.isNullOrEmpty()) release() else edit()
    }
    private val bar = ui.column()
    private val approvalHint = ui.label("", 14, color = colors.quiet).apply { maxWidth = ui.dp(220) }
    private val keys = ui.row()
    private val shortcuts = ui.row()
    private var panel: View? = null
    private var expanded = false
    private var preferDev = false
    private var smallWindow = false
    private val compact get() = smallWindow || size.height >= size.width
    private var size = Dimensions(16, 9)
    private var connected = false
    private val mode = ui.button("Touch", Style.KEY) { toggleMode() }
    private val zoom = ui.button("Zoom in", Style.PLAIN) { zoomAction() }
    private val displayButton = ui.button("Display", Style.KEY) { showDisplays() }.apply { visibility = View.GONE }
    private val presets = listOf("Sharp Text", "Balanced", "Data Saver")
    private val details = listOf("Refinement off", "Waiting for stillness", "Refinement delayed", "Text refined", "Refinement skipped")
    private var quality: SessionEvent.Quality? = null
    private var canSharpen = false
    private var rates = ""
    private var stages = ""
    private var coded: String? = null
    private val qualityButton = ui.button("Quality", Style.KEY, "Video quality") { showQuality() }.apply {
        visibility = View.GONE
    }
    private val hud = ui.label("", 13, color = Color.WHITE).apply {
        setPadding(ui.dp(10), ui.dp(6), ui.dp(10), ui.dp(6))
        background = ui.shape(Color.argb(215, 0, 0, 0), 10)
        visibility = View.GONE
    }
    private var report: TextView? = null
    private var inventory = emptyList<Monitor>()
    private var menu: PopupMenu? = null
    private var zoomed = false
    private var trackpad = false
    private val pointer = MobilePointer(context.resources.displayMetrics.density.toDouble()) { scale, x, y, w, h ->
        val bounds = screen.layoutParams
        if (bounds.width > 0 && bounds.height > 0) {
            screen.scaleX = (w / bounds.width).toFloat()
            screen.scaleY = (h / bounds.height).toFloat()
            // FrameLayout rounds a half-pixel center down for odd margins.
            screen.translationX = (x + (stage.width - bounds.width) % 2 * 0.5).toFloat()
            screen.translationY = (y + (stage.height - bounds.height) % 2 * 0.5).toFloat()
        }
        zoomed = scale > 1.0
        zoom.text = if (zoomed) "1×" else "Zoom in"
        zoom.contentDescription = if (zoomed) "Reset zoom to fit" else "Zoom in"
    }
    private val modifierButtons = mutableMapOf<Int, Button>()
    private var input: Controls? = null
    val editing get() = panel != null

    init {
        root.addView(column, FrameLayout.LayoutParams(MATCH, MATCH))
        // The disabled label may wrap. Size its row once per available
        // width so a shorter grant or pause label cannot resize the video.
        val measureRole = ui.button(lockedRole, Style.KEY) {}
        role.addOnLayoutChangeListener { _, l, _, r, _, oldL, _, oldR, _ ->
            val width = r - l
            if (width > 0 && width != oldR - oldL) {
                measureRole.measure(View.MeasureSpec.makeMeasureSpec(width, View.MeasureSpec.EXACTLY),
                    View.MeasureSpec.makeMeasureSpec(0, View.MeasureSpec.UNSPECIFIED))
                role.minHeight = measureRole.measuredHeight
            }
        }
        val header = ui.row().apply {
            setPadding(ui.dp(12), ui.dp(6), ui.dp(8), ui.dp(6))
            setBackgroundColor(colors.panel)
            add(ui.column().apply {
                add(role)
                add(detail)
            }, 0, WRAP, 1f)
            add(audio, WRAP, start = 4)
            add(stop, WRAP, start = 4)
        }
        column.add(header)
        stage.addView(screen, FrameLayout.LayoutParams(MATCH, MATCH, Gravity.CENTER))
        val diameter = ui.dp(16)
        stage.addView(marker, FrameLayout.LayoutParams(diameter, diameter, Gravity.TOP or Gravity.LEFT))
        pointer.paint = { point ->
            if (point == null || point.first !in 0.0..stage.width.toDouble() ||
                point.second !in 0.0..stage.height.toDouble()) marker.visibility = View.INVISIBLE
            else {
                marker.translationX = point.first.toFloat() - diameter * 0.5f
                marker.translationY = point.second.toFloat() - diameter * 0.5f
                marker.visibility = View.VISIBLE
            }
        }
        stage.addView(hud, FrameLayout.LayoutParams(WRAP, WRAP, Gravity.START or Gravity.TOP).apply {
            setMargins(ui.dp(8), ui.dp(8), ui.dp(8), ui.dp(8))
        })
        stage.addView(veil, FrameLayout.LayoutParams(MATCH, MATCH))
        stage.addOnLayoutChangeListener { _, _, _, _, _, _, _, _, _ -> fit() }
        column.add(stage, MATCH, 0, 1f)
        column.add(bar)
        bar.setBackgroundColor(colors.panel)
        keys.setPadding(ui.dp(4), 0, ui.dp(8), 0)
        shortcuts.setPadding(ui.dp(4), 0, ui.dp(8), 0)
        val names = mapOf("Ctrl" to "Control", "Meta" to "Command", "Alt" to "Option", "Shift" to "Shift",
            "Esc" to "Escape", "←" to "Left arrow", "→" to "Right arrow", "↑" to "Up arrow", "↓" to "Down arrow")
        for ((name, key) in modifiers) {
            val button = ui.button(name, Style.KEY, names.getValue(name)) { perform { toggle(key) } }
            modifierButtons[key] = button
            keys.add(button, WRAP, start = 5)
        }
        for ((name, key) in specialKeys) {
            keys.add(ui.button(name, Style.KEY, names[name] ?: name) { perform { tap(key) } }, WRAP, start = 5)
        }
        root.addOnLayoutChangeListener { _, l, t, r, b, _, _, _, _ ->
            val scale = context.resources.configuration.fontScale
            val narrow = r - l < ui.dp((360 * scale.coerceAtLeast(1f)).toInt())
            val small = b - t < ui.dp(430) || narrow
            stop.text = if (narrow) "End" else "Disconnect"
            audio.text = if (narrow) "♪" else "Sound"
            detail.visibility = if (narrow && scale > 1.45f) View.GONE else View.VISIBLE
            describeRole()
            if (smallWindow != small) {
                smallWindow = small
                rebuildBar()
            }
        }
        mode.contentDescription = "Touch. Switch to Trackpad"
        configurePointer()
        access(null, 0u, emptyList())
    }

    private fun configurePointer() {
        screen.setOnClickListener { activate(false) }
        screen.setOnLongClickListener { activate(true); true }
        screen.accessibilityDelegate = object : View.AccessibilityDelegate() {
            override fun onInitializeAccessibilityNodeInfo(host: View, info: AccessibilityNodeInfo) {
                super.onInitializeAccessibilityNodeInfo(host, info)
                if (input?.interactive == true && !editing) {
                    info.addAction(AccessibilityNodeInfo.AccessibilityAction(AccessibilityNodeInfo.ACTION_CLICK, "Primary click"))
                    info.addAction(AccessibilityNodeInfo.AccessibilityAction(AccessibilityNodeInfo.ACTION_LONG_CLICK, "Secondary click"))
                }
            }
        }
    }

    private fun activate(secondary: Boolean) {
        if (!editing && connected) input?.let { pointer.activate(secondary, it) }
    }

    fun hardware(event: KeyEvent): Boolean {
        val controller = input ?: return false
        if (!controller.interactive || !connected || editing || menu != null || !event.isFromSource(
                android.view.InputDevice.SOURCE_KEYBOARD) || event.deviceId == android.view.KeyCharacterMap.VIRTUAL_KEYBOARD
        ) return false
        if (event.action != KeyEvent.ACTION_DOWN && event.action != KeyEvent.ACTION_UP) return false
        val key = usbKey(event.keyCode) ?: return false
        if (event.isCanceled) release()
        else if (event.repeatCount == 0 || event.action == KeyEvent.ACTION_UP) {
            pointer.flush(controller)
            controller.hardware(key, event.action == KeyEvent.ACTION_DOWN)
        }
        return true
    }

    fun layout() = SessionLayout(trackpad, preferDev)
    fun restoreLayout(previous: SessionLayout) {
        trackpad = previous.trackpad
        preferDev = previous.dev
        describeMode()
    }

    private fun toggleMode() {
        if (input?.interactive != true || editing) return
        release()
        trackpad = !trackpad
        describeMode()
        pointer.mode(if (trackpad) MobilePointer.Mode.TRACKPAD else MobilePointer.Mode.TOUCH, input)
    }

    private fun describeMode() {
        mode.text = if (trackpad) "Trackpad" else "Touch"
        mode.contentDescription = if (trackpad) "Trackpad. Switch to Touch" else "Touch. Switch to Trackpad"
    }

    private fun zoomAction() {
        if (connected && !editing) pointer.zoom(if (zoomed) 0.25 else 2.0, input)
    }

    fun displays(values: List<Monitor>) {
        menu?.dismiss()
        inventory = values
        val active = values.indexOfFirst { it.isActive }
        pointer.logicalWidth = values.getOrNull(active)?.logicalWidth?.toInt() ?: 0
        displayButton.visibility = if (values.size > 1 && active >= 0) View.VISIBLE else View.GONE
        if (active >= 0) {
            // Use the same safe ordinal as the menu. Voice access retains the full label.
            displayButton.text = values[active].label.substringBefore(" (")
            displayButton.contentDescription = "Switch display. " + values[active].label + " active"
        }
    }

    fun switched(target: SwitchedMonitor) {
        release()
        if (inventory.any { it.displayId == target.displayId }) {
            displays(inventory.map { it.copy(isActive = it.displayId == target.displayId) })
        }
        // Geometry on the media stream owns decoder dimensions.
        fit(reset = true)
        displayButton.announceForAccessibility("Switched to " + displayButton.text)
    }

    fun quality(status: SessionEvent.Quality, sharp: Boolean) {
        val name = presets.getOrNull(status.preset.toInt() - 1) ?: return
        if (status.detail.toInt() !in details.indices) return
        canSharpen = sharp
        quality = status
        qualityButton.visibility = View.VISIBLE
        qualityButton.contentDescription = "Video quality. $name"
        updateVideo()
    }

    fun rates(hevc: Boolean?, recent: UInt?, target: UShort?) {
        val codec = when (hevc) { true -> "HEVC"; false -> "H.264"; null -> "Video" }
        rates = listOfNotNull(codec, recent?.let { "$it kb/s" }, target?.let { "Target $it kb/s" }).joinToString(" · ")
        updateVideo()
    }

    fun dimensions(event: SessionEvent.Configure) {
        coded = "${event.width}×${event.height}"
        updateVideo()
    }
    fun pipeline(sample: SessionEvent.Pipeline, decodeUs: UInt, viewerDrops: UInt) {
        fun ms(value: UInt) = if (value == 0u) "—" else "%.1f ms".format(value.toDouble() / 1000)
        val lane = if (sample.datagram) "Datagram" else "Stream"
        stages = "Encode ${ms(sample.encodeUs)} · Decode ${ms(decodeUs)}\n" +
            "Send queue ${sample.queue} ${if (sample.queue.toInt() == 1) "frame" else "frames"} · Stale ${sample.stale.toLong() + viewerDrops.toLong()}\n" +
            "${sample.fps} fps · %.2f Mbps".format(sample.kbps.toDouble() / 1000) +
            " · $lane ${sample.pointerHz} Hz"
        updateVideo()
    }

    private fun updateVideo() {
        val q = quality ?: return
        val decoded = coded ?: "${q.width}×${q.height}"
        val size = "Capture ${q.captureWidth}×${q.captureHeight} · Decode $decoded"
        val state = presets[q.preset.toInt() - 1] + " · " + details[q.detail.toInt()]
        val lines = listOf(rates, size, state, stages, detail.text.toString()).filter { it.isNotEmpty() }.joinToString("\n")
        hud.text = lines
        report?.text = lines + "\nCeiling ${q.ceiling} Mb/s"
    }

    private fun showQuality() {
        val current = quality ?: return
        if (!connected || editing) return
        release()
        val popup = PopupMenu(context, qualityButton)
        for ((index, name) in presets.withIndex()) {
            popup.menu.add(0, index + 1, index, name).apply {
                isEnabled = index != 0 || canSharpen
                isCheckable = true
                isChecked = current.preset.toInt() == index + 1
            }
        }
        popup.menu.add(1, 4, 3, if (hud.visibility == View.VISIBLE) "Hide telemetry" else "Show telemetry")
        popup.menu.add(1, 5, 4, "Session Report")
        menu = popup
        popup.setOnDismissListener { if (menu === it) menu = null }
        popup.setOnMenuItemClickListener {
            when (val id = it.itemId) {
                4 -> hud.visibility = if (hud.visibility == View.VISIBLE) View.GONE else View.VISIBLE
                5 -> showReport()
                else -> if (quality?.preset?.toInt() != id && input?.selectQuality(id) != true) {
                    explain("Video quality unavailable. Check sharing on the Mac.")
                }
            }
            true
        }
        popup.show()
    }

    fun showReport() {
        if (quality == null || editing || !connected) return
        val values = ui.label("", 16).apply { setTextIsSelectable(true) }
        sheet("Session Report", ui.page(ui.body().apply { add(values) }), ::dismiss)
        report = values
        updateVideo()
    }

    private fun showDisplays() {
        if (!connected || editing || inventory.size <= 1) return
        release()
        val choices = inventory
        val popup = PopupMenu(context, displayButton)
        for ((i, item) in choices.withIndex()) {
            popup.menu.add(0, i, i, item.label + " · " + item.pixelWidth + " × " + item.pixelHeight).apply {
                isCheckable = true
                isChecked = item.isActive
            }
        }
        menu = popup
        popup.setOnDismissListener { if (menu === it) menu = null }
        popup.setOnMenuItemClickListener {
            val item = choices[it.itemId]
            if (inventory === choices && !item.isActive && input?.select(item.displayId) != true) {
                explain("Display unavailable. Check sharing on the Mac.")
            }
            true
        }
        popup.show()
    }

    private fun perform(action: Controls.() -> Boolean) {
        if (editing || input?.interactive != true || !connected) return
        pointer.flush(input)
        if (input?.action() != true) explain("Check Mac approval and release any conflicting modifiers.")
    }

    private fun fit(reset: Boolean = false) {
        if (stage.width <= 0 || stage.height <= 0) return
        val fit = size.fit(Dimensions(stage.width, stage.height))
        if (screen.layoutParams.width != fit.width || screen.layoutParams.height != fit.height) {
            screen.layoutParams = FrameLayout.LayoutParams(fit.width, fit.height, Gravity.CENTER)
        }
        pointer.layout(stage.width, stage.height, size, reset, input)
    }

    fun resize(width: UShort, height: UShort) {
        val wasCompact = compact
        size = Dimensions(width.toInt(), height.toInt())
        if (wasCompact != compact) rebuildBar()
        fit(reset = true)
    }

    fun pending(resuming: Boolean) {
        connected = false
        displays(emptyList())
        quality = null
        rates = ""
        stages = ""
        coded = null
        qualityButton.visibility = View.GONE
        hud.visibility = View.GONE
        veil.visibility = View.VISIBLE
        veil.text = if (resuming) "Reconnecting…" else "Connecting…"
        detail.text = if (resuming) "Reconnecting" else "Connecting"
        audio.isEnabled = false
        access(null, 0u, emptyList())
    }

    fun attached(session: Controls, event: SessionEvent.Connected) {
        connected = true
        resize(event.width, event.height)
        access(session, 0u, emptyList())
        veil.visibility = View.GONE
        detail.text = if (event.wan) "WAN" else "LAN"
        audio.isEnabled = true
        soundStatus(event.audio, false)
    }

    fun soundStatus(available: Boolean, muted: Boolean) {
        audio.contentDescription = when {
            !available -> "Sound unavailable"
            muted -> "Sound muted. Open sound controls"
            else -> "Open sound controls"
        }
        audio.isEnabled = connected
    }

    fun path(wan: Boolean, rttMs: UInt, active: PeerPath? = null) {
        pointer.frames.fps = if (active?.route == PeerRoute.LAN || (active == null && !wan)) 120 else 60
        val ms = active?.rttMs?.roundToInt() ?: rttMs.toInt()
        val high = ms >= 80
        val link = when (active?.route) {
            PeerRoute.LAN -> "LAN"
            PeerRoute.DIRECT -> "Direct P2P"
            PeerRoute.RELAY -> "Public Relay"
            PeerRoute.CUSTOM_RELAY -> "Custom Relay"
            null -> if (wan) "WAN" else "LAN"
        }
        val summary = (if (high) "⚠ " else "") + "$link · $ms ms"
        detail.text = summary
        detail.contentDescription = when {
            active != null -> "$link, round trip $ms milliseconds, minimum " +
                active.minimumMs.roundToInt() + ", queue delay " + active.queueMs.roundToInt() + " milliseconds"
            high -> "High round trip time, $ms milliseconds. Possible relay."
            else -> summary
        }
        updateVideo()
        detail.setTextColor(if (high) colors.warning else colors.quiet)
        describeRole()
    }

    private fun describeRole() {
        role.contentDescription = if (detail.visibility == View.GONE) {
            role.text.toString() + ", " + (detail.contentDescription ?: detail.text)
        } else role.text
    }

    private fun toggleInput() {
        val control = input ?: return
        if (!connected || editing || !control.canToggle) return
        val previous = control.interactive
        pointer.clear()
        control.toggleInput()
        renderAccess(previous)
    }

    fun reconcile(event: SessionEvent.Cursor) {
        if (input?.interactive == true) pointer.reconcile(event)
    }

    fun access(changed: Controls?, epoch: ULong, held: List<UShort>, paused: Boolean = false, canToggle: Boolean = false) {
        val previous = input?.interactive == true
        if (changed !== input) input?.revoke()
        input = changed
        input?.reflect(epoch, held, paused, canToggle)
        renderAccess(previous)
    }

    private fun renderAccess(previous: Boolean) {
        val approved = input?.interactive == true
        role.text = when {
            approved -> "Interactive"
            input?.hostInteractiveAuthorized == true -> "View Only"
            else -> lockedRole
        }
        role.isEnabled = input?.canToggle == true
        approvalHint.text = if (input?.hostInteractiveAuthorized == true) "Control paused" else "Mac approval required"
        if (!approved) pointer.clear()
        role.setTextColor(if (approved) colors.warning else colors.ink)
        screen.isClickable = approved
        screen.isLongClickable = approved
        screen.isFocusable = approved
        if (previous != approved) expanded = approved && preferDev
        pointer.mode(when {
            !approved -> MobilePointer.Mode.INSPECT
            trackpad -> MobilePointer.Mode.TRACKPAD
            else -> MobilePointer.Mode.TOUCH
        }, input)
        describeRole()
        updateKeys()
        if (approved != previous || bar.childCount == 0) rebuildBar()
    }

    private fun updateKeys() {
        // This action stays pinned even when a selected key has scrolled away.
        val held = input?.held.orEmpty()
        val names = modifiers.filterValues { it in held }.keys.joinToString(", ")
        editButton.text = if (held.isEmpty()) "Edit" else "Clear"
        editButton.contentDescription = if (held.isEmpty()) "Edit macros" else "Release held keys, $names"
        ui.style(editButton, Style.PLAIN, held.isNotEmpty())
        for ((code, button) in modifierButtons) {
            val selected = input?.held?.contains(code) == true
            ui.style(button, Style.KEY, selected)
            val name = when (code) { 224 -> "Control"; 226 -> "Option"; 227 -> "Command"; else -> "Shift" }
            button.contentDescription = if (selected) "$name held. Activate to release" else "Hold $name"
        }
    }

    fun reflect(event: SessionEvent.Access) = access(input, event.epoch, event.held, event.paused, event.canToggle)

    fun macros(values: List<Macro>) {
        shortcuts.removeAllViews()
        for (macro in values) {
            shortcuts.add(ui.button(macro.label, Style.KEY, "Run " + macro.label) { perform { run(macro) } },
                WRAP, start = 5)
        }
    }

    fun release() {
        pointer.cancel(input)
        input?.release()
        updateKeys()
    }

    fun expand(open: Boolean) {
        if (!open) release()
        expanded = open && input?.interactive == true
        preferDev = expanded
        rebuildBar()
    }

    private fun rebuildBar() {
        bar.removeAllViews()
        listOf(displayButton, qualityButton, zoom, mode, dev, keys, shortcuts, editButton, approvalHint).forEach {
            (it.parent as? android.view.ViewGroup)?.removeView(it)
        }
        val approved = input?.interactive == true
        val navigation = ui.row().apply {
            // In compact height the navigation row sits inside tools. Share
            // its insets so approving input cannot shrink the SurfaceView.
            val inset = if (compact && approved) 0 else ui.dp(4)
            setPadding(ui.dp(6), inset, ui.dp(6), inset)
            add(displayButton, WRAP)
            add(qualityButton, WRAP, start = 4)
            if (approved) add(mode, WRAP, start = 4)
            add(zoom, WRAP, start = 4)
            if (!approved) add(approvalHint, WRAP, start = 6)
        }
        if (!compact || !approved) bar.add(ui.horizontal(navigation))
        if (!approved) return
        dev.text = if (expanded) "Hide" else "Dev"
        dev.contentDescription = if (expanded) "Hide developer keys and release held input" else "Show developer keys"
        val tools = ui.row().apply {
            setPadding(ui.dp(4), ui.dp(4), ui.dp(4), ui.dp(4))
            add(dev, WRAP)
            if (compact) {
                // Keep the canvas tall and End pinned even with large text.
                val merged = ui.row().apply {
                    if (expanded) add(keys, WRAP)
                    add(navigation, WRAP)
                    add(shortcuts, WRAP)
                }
                add(ui.horizontal(merged), 0, WRAP, 1f)
            } else add(ui.horizontal(shortcuts), 0, WRAP, 1f)
            add(editButton, WRAP, start = 5)
        }
        if (!compact && expanded) bar.add(ui.horizontal(keys), top = 5)
        bar.add(tools)
    }

    fun sheet(title: String, body: View, back: () -> Unit) {
        release()
        dismiss()
        val page = ui.column().apply {
            isClickable = true
            setBackgroundColor(colors.base)
            add(ui.row().apply {
                setBackgroundColor(colors.panel)
                setPadding(ui.dp(8), ui.dp(6), ui.dp(8), ui.dp(6))
                add(ui.button("Back", Style.PLAIN, action = back), WRAP)
                add(ui.label(title, 18, true).apply { gravity = Gravity.CENTER }, 0, WRAP, 1f)
                add(ui.button("End", Style.DANGER, "Disconnect", disconnect), WRAP)
            })
            add(body, MATCH, 0, 1f)
        }
        panel = page
        column.importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS
        column.descendantFocusability = LinearLayout.FOCUS_BLOCK_DESCENDANTS
        root.addView(page, FrameLayout.LayoutParams(MATCH, MATCH))
        page.accessibilityPaneTitle = title
    }

    fun dismiss() {
        val old = panel ?: return
        context.getSystemService(InputMethodManager::class.java)?.hideSoftInputFromWindow(old.windowToken, 0)
        root.removeView(old)
        panel = null
        report = null
        column.importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_AUTO
        column.descendantFocusability = LinearLayout.FOCUS_AFTER_DESCENDANTS
    }
}
