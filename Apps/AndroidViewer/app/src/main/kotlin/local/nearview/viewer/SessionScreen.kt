package local.nearview.viewer

import android.app.Activity
import android.content.pm.ActivityInfo
import android.graphics.Color
import android.graphics.Rect
import android.graphics.RectF
import android.view.Gravity
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.SurfaceView
import android.view.View
import android.view.ViewConfiguration
import android.view.accessibility.AccessibilityNodeInfo
import android.view.inputmethod.InputMethodManager
import android.widget.FrameLayout
import android.widget.TextView
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.ComposeView
import androidx.core.graphics.Insets
import local.nearview.core.Monitor
import local.nearview.core.PadShortcut
import local.nearview.core.padShortcut
import local.nearview.core.PeerPath
import local.nearview.core.PeerRoute
import local.nearview.core.SessionEvent
import local.nearview.core.SwitchedMonitor
import local.nearview.core.ViewportMode
import kotlin.math.roundToInt

/** Presentation preferences only. No grant, modifier, draft or queued action. */
internal data class SessionLayout(val trackpad: Boolean = true, val dev: Boolean = false)
internal enum class KeyboardMode { OFF, LIVE, COMPOSE }
internal enum class SessionMenu { MORE, QUALITY, DISPLAY, CLIPBOARD, GESTURES }

/** A session owns one secure decoder target and one unscaled input stage.
 * Compose is an independent overlay. Neither chrome nor IME insets enter
 * the layout of the stage or the SurfaceView, even for one frame. */
internal class SessionScreen(
    val ui: Ui,
    val disconnect: () -> Unit,
    private val openSound: () -> Unit,
    private val edit: () -> Unit,
    private val explain: (String) -> Unit,
) {
    private val context = ui.context
    private val colors = ui.colors
    val root = FrameLayout(context).apply {
        setBackgroundColor(colors.canvas)
        isSaveFromParentEnabled = false
        isMotionEventSplittingEnabled = false
    }
    private val dockFrame = RectF()
    private var cursor: Pair<Double, Double>? = null
    private var restoredAtEdge = false
    private val content = object : FrameLayout(context) {
        // The first pointer selects either the canvas or the Compose controls.
        // A second finger over the dock must not click a button or split a swipe.
        init { isMotionEventSplittingEnabled = false }
        private var throughDock = false
        override fun dispatchTouchEvent(event: MotionEvent): Boolean {
            // Decide on down, before Compose can claim a disabled button.
            // A drag stays with its original target through the entire fade.
            if (event.actionMasked == MotionEvent.ACTION_DOWN) {
                throughDock = dockDimmed && dockFrame.contains(event.x, event.y)
            }
            return if (throughDock) stage.dispatchTouchEvent(event) else super.dispatchTouchEvent(event)
        }
    }
    private val stage: FrameLayout = object : FrameLayout(context) {
        private val secondary = Runnable {
            if (connected && !editing && isAttachedToWindow) pointer.longPress(input)
        }
        override fun dispatchGenericMotionEvent(event: MotionEvent): Boolean {
            if (!connected || editing || menu != null || !approved) return false
            val step = ViewConfiguration.get(context).scaledVerticalScrollFactor / resources.displayMetrics.density
            return try {
                pointer.device(event, input, step.toDouble()) || super.dispatchGenericMotionEvent(event)
            } catch (_: Exception) {
                release()
                true
            }
        }
        override fun dispatchTouchEvent(event: MotionEvent): Boolean {
            if (!connected || editing || menu != null) return false
            try {
                if (event.actionMasked != MotionEvent.ACTION_MOVE) removeCallbacks(secondary)
                if (event.actionMasked == MotionEvent.ACTION_DOWN && approved && trackpad) {
                    parent.requestDisallowInterceptTouchEvent(true)
                    refreshTrackpad()
                }
                if (pointer.device(event, input)) return true
                pointer.event(event, input)
                if (event.actionMasked == MotionEvent.ACTION_DOWN && pointer.mode == MobilePointer.Mode.TOUCH) {
                    postDelayed(secondary, ViewConfiguration.getLongPressTimeout().toLong())
                }
            } catch (_: Exception) {
                release()
                explain("Touch interrupted. Lift all fingers and try again.")
            } finally {
                if (event.actionMasked == MotionEvent.ACTION_UP || event.actionMasked == MotionEvent.ACTION_CANCEL) {
                    parent?.requestDisallowInterceptTouchEvent(false)
                }
                if (approved && input?.interactive != true) {
                    renderAccess()
                    explain("Control interrupted. Check host approval.")
                }
            }
            return true
        }
    }.apply {
        // This plane uses the host's absolute pixel coordinates in every
        // locale. The separate Compose chrome inherits the device layout direction.
        layoutDirection = View.LAYOUT_DIRECTION_LTR
        setBackgroundColor(colors.canvas)
    }
    val screen = SurfaceView(context).apply {
        setSecure(true)
        if (android.os.Build.VERSION.SDK_INT >= 34) setSurfaceLifecycle(SurfaceView.SURFACE_LIFECYCLE_FOLLOWS_ATTACHMENT)
        keepScreenOn = true
        contentDescription = "Shared desktop"
    }
    private val veil = ui.label("Connecting…", 19, true, Color.WHITE).apply {
        gravity = Gravity.CENTER
        setBackgroundColor(colors.canvas)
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
    private val chrome = ComposeView(context)
    private var panel: View? = null
    private var report: TextView? = null
    private var preferDev = false
    private var size = Dimensions(16, 9)
    private var input: Controls? = null
    private var rates = ""
    private var stages = ""
    private var coded: String? = null
    private var activeIme = false
    private var priorHide = false
    private var liveInput: LiveInput? = null
    var keyboardToken by mutableLongStateOf(0L)
        private set
    private var safe = Insets.NONE
    private var mandatory = Insets.NONE
    private var sheetBottom = 0
    val editing get() = panel != null
    val presets = listOf("Sharp Text", "Balanced", "Data Saver")
    private val details = listOf("Refinement off", "Waiting for stillness", "Refinement delayed", "Text refined", "Refinement skipped")
    var connected by mutableStateOf(false)
        private set
    var approved by mutableStateOf(false)
        private set
    var authorized by mutableStateOf(false)
        private set
    var canToggle by mutableStateOf(false)
        private set
    var collapsed by mutableStateOf(false)
        private set
    var dockDimmed by mutableStateOf(false)
        private set
    var expanded by mutableStateOf(false)
        private set
    var trackpad by mutableStateOf(SessionLayout().trackpad)
        private set
    var rotationLocked by mutableStateOf(false)
        private set
    var landscape by mutableStateOf(false)
        private set
    var zoom by mutableStateOf("Fit")
        private set
    var sound by mutableStateOf("Audio off")
        private set
    var menu by mutableStateOf<SessionMenu?>(null)
        private set
    var inventory by mutableStateOf(emptyList<Monitor>())
        private set
    var quality by mutableStateOf<SessionEvent.Quality?>(null)
        private set
    var canSharpen by mutableStateOf(false)
        private set
    var route by mutableStateOf("Connecting")
        private set
    var routeDescription by mutableStateOf("")
        private set
    var highDelay by mutableStateOf(false)
        private set
    var telemetry by mutableStateOf("")
        private set
    var hud by mutableStateOf(false)
        private set
    var macros by mutableStateOf(emptyList<Macro>())
        private set
    var held by mutableStateOf(emptySet<Int>())
        private set
    var keyboard by mutableStateOf(KeyboardMode.OFF)
        private set
    var sticky by mutableStateOf(emptyMap<Int, Boolean>())
        private set
    var shortcuts by mutableStateOf(emptyList<Shortcut>())
        private set
    var composing by mutableStateOf("")
        private set
    var draft by mutableStateOf("")
        private set
    var bottomBar by mutableIntStateOf(0)
        private set
    var numericIme by mutableIntStateOf(0)
        private set
    val keyboardOpen get() = keyboard != KeyboardMode.OFF

    private val pointer = MobilePointer(context.resources.displayMetrics.density.toDouble(), ::drawFrame).apply {
        preferences = TrackpadPreferences.read(context)
        feedback = ::confirmGesture
    }
    var gestureCue by mutableStateOf<TrackpadCue?>(null)
        private set

    private fun confirmGesture(cue: TrackpadCue) {
        if (cue.tactile) stage.performHapticFeedback(android.view.HapticFeedbackConstants.CLOCK_TICK)
        gestureCue = cue
    }

    fun clearCue(cue: TrackpadCue) {
        if (gestureCue === cue) gestureCue = null
    }

    fun overview(action: PadShortcut) {
        val controller = input ?: return
        val host = trackpadHost ?: return
        if (menu != SessionMenu.GESTURES || !approved) return
        val title = when (action) {
            PadShortcut.ALL_WINDOWS -> host.swipeUp
            PadShortcut.EXPOSE -> host.swipeDown
            else -> return
        }
        openMenu(null)
        if (!perform { trackpad(padShortcut(action), controller.grant) }) return
        confirmGesture(TrackpadCue(title, true))
    }

    var trackpadHost by mutableStateOf<HostPlatform?>(null)
        private set
    val windows get() = trackpadHost == HostPlatform.WINDOWS
    var preferences by mutableStateOf(pointer.preferences)
        private set

    fun changePreferences(value: TrackpadPreferences) {
        preferences = value
        pointer.preferences = value
        value.save(context)
    }

    fun refreshTrackpad() {
        if (!connected || trackpadHost != null) return
        trackpadHost = input?.negotiatedTrackpad() ?: return
        updateKeys()
    }

    private var tablet = context.tabletDisplay()
    private var diameter = ui.dp(16)
    private var keyboardConfig = context.resources.configuration.keyboard

    private fun project(reset: Boolean) {
        pointer.layout(stage.width, stage.height, size, reset, input,
            context.resources.displayMetrics.density.toDouble(), tablet)
    }

    fun configurationChanged() {
        val next = context.resources.configuration.keyboard
        if (keyboardConfig != next) release()
        keyboardConfig = next
        tablet = context.tabletDisplay()
        diameter = ui.dp(16)
        marker.layoutParams = marker.layoutParams.apply { width = diameter; height = diameter }
        project(false)
        stage.requestLayout()
    }

    private fun drawFrame(scale: Double, x: Double, y: Double, width: Double, height: Double) {
        if (stage.width == 0 || stage.height == 0) return
        // MediaCodec fills the secure surface. The compositor maps its full
        // image into the Rust rectangle without scaling a CPU-side bitmap.
        screen.scaleX = (width / stage.width).toFloat()
        screen.scaleY = (height / stage.height).toFloat()
        screen.translationX = x.toFloat()
        screen.translationY = y.toFloat()
        zoom = when (pointer.preset) {
            ViewportMode.FIT -> "Fit"
            ViewportMode.READABLE -> "Readable"
            ViewportMode.ACTUAL -> "1:1"
            null -> "${(100 * scale).roundToInt()}%"
        }
    }

    init {
        root.addView(content, FrameLayout.LayoutParams(MATCH, MATCH))
        content.addView(stage, FrameLayout.LayoutParams(MATCH, MATCH))
        stage.addView(screen, FrameLayout.LayoutParams(MATCH, MATCH))
        stage.addView(marker, FrameLayout.LayoutParams(diameter, diameter, Gravity.TOP or Gravity.START))
        pointer.paint = { point ->
            cursor = point
            updateDock()
            if (point == null || point.first !in 0.0..stage.width.toDouble() ||
                point.second !in 0.0..stage.height.toDouble()) marker.visibility = View.INVISIBLE
            else {
                marker.translationX = point.first.toFloat() - diameter * 0.5f
                marker.translationY = point.second.toFloat() - diameter * 0.5f
                marker.visibility = View.VISIBLE
            }
        }
        pointer.collapse = ::collapse
        pointer.toggleKeyboard = ::toggleKeyboard
        stage.addView(veil, FrameLayout.LayoutParams(MATCH, MATCH))
        stage.addOnLayoutChangeListener { _, left, top, right, bottom, oldLeft, oldTop, oldRight, oldBottom ->
            // Only a real window-size change may resize the decoder target.
            // Compose and IME updates never alter the stage constraints.
            if (right > left && bottom > top && (right - left != oldRight - oldLeft ||
                    bottom - top != oldBottom - oldTop)) {
                screen.holder.setFixedSize(right - left, bottom - top)
            }
            if (landscape != (stage.width > stage.height)) openMenu(null)
            landscape = stage.width > stage.height
            updateGestureEdges()
            project(false)
        }
        content.addView(chrome, FrameLayout.LayoutParams(MATCH, MATCH))
        chrome.setContent { SessionChrome(this@SessionScreen) }
        configurePointer()
        access(null, 0u, emptyList())
    }

    // Both bounds are in the stage's unscaled physical pixels, including
    // cutouts and edge-to-edge system bars. The grab tab stays independent.
    fun dockBounds(left: Float, top: Float, right: Float, bottom: Float) {
        val origin = IntArray(2)
        content.getLocationInWindow(origin)
        dockFrame.set(left - origin[0], top - origin[1], right - origin[0], bottom - origin[1])
        updateDock()
    }

    fun removeDock() {
        dockFrame.setEmpty()
        updateDock()
    }

    private fun updateDock() {
        val point = cursor
        val inside = point != null && dockFrame.contains(point.first.toFloat(), point.second.toFloat())
        if (!inside) restoredAtEdge = false
        dockDimmed = inside && !restoredAtEdge && approved && trackpad && !collapsed &&
            !editing && menu == null
    }

    fun dockHandle() {
        pointer.cancel(input)
        if (dockDimmed) {
            restoredAtEdge = true
            updateDock()
        } else collapse()
    }

    // Reserve only the precision swipe area on the two side edges. Leave
    // mandatory navigation, the keyboard and all menus under system control.
    private fun updateGestureEdges() {
        if (android.os.Build.VERSION.SDK_INT < 29) return
        val enabled = approved && trackpad && !editing && menu == null && !keyboardOpen && numericIme == 0
        val top = maxOf(safe.top, mandatory.top)
        val available = stage.height - top - maxOf(safe.bottom, mandatory.bottom)
        val extent = minOf(ui.dp(200), available)
        val edge = minOf(stage.width / 4, ui.dp(32))
        val y = top + (available - extent) / 2
        val rects = if (!enabled || extent <= 0 || edge <= 0) emptyList() else listOf(
            Rect(0, y, edge, y + extent),
            Rect(stage.width - edge, y, stage.width, y + extent),
        )
        if (stage.systemGestureExclusionRects != rects) stage.systemGestureExclusionRects = rects
    }

    fun insets(bars: Insets, imeBottom: Int, gestures: Insets = Insets.NONE) {
        mandatory = gestures
        safe = bars
        bottomBar = bars.bottom
        numericIme = imeBottom
        updateGestureEdges()
        sheetBottom = maxOf(bars.bottom, imeBottom)
        chrome.setPadding(bars.left, bars.top, bars.right, 0)
        panel?.setPadding(bars.left, bars.top, bars.right, sheetBottom)
    }

    fun keyboardInsets(token: Long, ime: Int, dock: Int) {
        if (!keyboardOpen || token != keyboardToken) return
        if (activeIme && ime == 0) {
            // A hide requested for the previous connection can finish after
            // the new editor has focused. Reassert that editor once, only
            // during the handoff. Back and explicit dismiss always release.
            if (priorHide) {
                priorHide = false
                activeIme = false
                liveInput?.show()
            } else {
                release()
                return
            }
        }
        if (ime > 0) activeIme = true
        pointer.keyboard(ime + dock)
    }

    private fun configurePointer() {
        screen.setOnClickListener { activate(false) }
        screen.setOnLongClickListener { activate(true); true }
        screen.accessibilityDelegate = object : View.AccessibilityDelegate() {
            override fun onInitializeAccessibilityNodeInfo(host: View, info: AccessibilityNodeInfo) {
                super.onInitializeAccessibilityNodeInfo(host, info)
                if (approved && !editing && menu == null) {
                    info.addAction(AccessibilityNodeInfo.AccessibilityAction(AccessibilityNodeInfo.ACTION_CLICK, "Primary click"))
                    info.addAction(AccessibilityNodeInfo.AccessibilityAction(AccessibilityNodeInfo.ACTION_LONG_CLICK, "Secondary click"))
                }
            }
        }
    }

    private fun activate(secondary: Boolean) {
        if (!editing && menu == null && connected) input?.let { pointer.activate(secondary, it) }
    }

    fun hardware(event: KeyEvent): Boolean {
        val controller = input ?: return false
        if (!controller.interactive || !connected || editing || menu != null || keyboard == KeyboardMode.COMPOSE ||
            !event.isFromSource(android.view.InputDevice.SOURCE_KEYBOARD) ||
            event.deviceId == android.view.KeyCharacterMap.VIRTUAL_KEYBOARD) return false
        if (event.action != KeyEvent.ACTION_DOWN && event.action != KeyEvent.ACTION_UP) return false
        val key = usbKey(event.keyCode) ?: return false
        if (event.isCanceled) release()
        else if (event.repeatCount == 0 || event.action == KeyEvent.ACTION_UP) {
            pointer.cancelPad()
            pointer.flush(controller)
            val flags = (if (event.isCtrlPressed) 1 else 0) or (if (event.isShiftPressed) 2 else 0) or
                (if (event.isAltPressed) 4 else 0) or (if (event.isMetaPressed) 8 else 0)
            if (!controller.chordKey(key, event.action == KeyEvent.ACTION_DOWN, flags)) release()
        }
        return true
    }

    fun layout() = SessionLayout(trackpad, preferDev)
    fun restoreLayout(previous: SessionLayout) {
        trackpad = previous.trackpad
        preferDev = previous.dev
    }

    fun toggleMode() {
        if (input?.interactive != true || editing) return
        release()
        trackpad = !trackpad
        updateGestureEdges()
        pointer.mode(if (trackpad) MobilePointer.Mode.TRACKPAD else MobilePointer.Mode.TOUCH, input)
    }

    fun cycleZoom() {
        if (!connected || editing) return
        pointer.select(when (pointer.preset) {
            ViewportMode.READABLE -> ViewportMode.FIT
            ViewportMode.FIT -> ViewportMode.ACTUAL
            else -> ViewportMode.READABLE
        }, input)
    }

    fun rotate() {
        pointer.cancel(input)
        val activity = context as? Activity ?: return
        activity.requestedOrientation = if (landscape) ActivityInfo.SCREEN_ORIENTATION_SENSOR_PORTRAIT
            else ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE
        rotationLocked = true
    }

    fun unlockRotation() {
        if (rotationLocked) (context as? Activity)?.requestedOrientation = ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED
        rotationLocked = false
    }

    fun displays(values: List<Monitor>) {
        if (menu == SessionMenu.DISPLAY) openMenu(null)
        inventory = values
        pointer.logicalWidth = values.firstOrNull { it.isActive }?.logicalWidth?.toInt() ?: 0
    }

    fun switched(target: SwitchedMonitor) {
        release()
        if (inventory.any { it.displayId == target.displayId }) {
            displays(inventory.map { it.copy(isActive = it.displayId == target.displayId) })
        }
        project(true)
        inventory.firstOrNull { it.isActive }?.let { screen.announceForAccessibility("Switched to " + it.label) }
    }

    fun quality(status: SessionEvent.Quality, sharp: Boolean) {
        if (status.preset.toInt() !in 1..presets.size || status.detail.toInt() !in details.indices) return
        canSharpen = sharp
        quality = status
        updateVideo()
    }

    fun rates(hevc: Boolean?, recent: UInt?, target: UShort?) {
        val codec = when (hevc) { true -> "HEVC"; false -> "H.264"; null -> "Video" }
        rates = listOfNotNull(codec, recent?.let { "$it kb/s" }, target?.let { "Target $it kb/s" }).joinToString(" · ")
        updateVideo()
    }

    fun dimensions(event: SessionEvent.Configure) {
        coded = "${event.width}×${event.height}"
        // Actual is one *coded* pixel per physical pixel, independent of
        // motion, the host's logical dimensions or the overlay layout.
        size = Dimensions(event.width.toInt(), event.height.toInt())
        project(false)
        updateVideo()
    }

    fun pipeline(sample: SessionEvent.Pipeline, decodeUs: UInt, viewerDrops: UInt) {
        fun ms(value: UInt) = if (value == 0u) "—" else "%.1f ms".format(value.toDouble() / 1000)
        val lane = if (sample.datagram) "Datagram" else "Stream"
        stages = "Encode ${ms(sample.encodeUs)} · Decode ${ms(decodeUs)}\n" +
            "Send queue ${sample.queue} ${if (sample.queue.toInt() == 1) "frame" else "frames"} · Stale ${sample.stale.toLong() + viewerDrops.toLong()}\n" +
            "${sample.fps} fps · %.2f Mbps".format(sample.kbps.toDouble() / 1000) + " · $lane ${sample.pointerHz} Hz"
        updateVideo()
    }

    private fun updateVideo() {
        val q = quality
        val description = if (q != null) {
            val decoded = coded ?: "${q.width}×${q.height}"
            "Capture ${q.captureWidth}×${q.captureHeight} · Decode $decoded\n" +
                presets[q.preset.toInt() - 1] + " · " + details[q.detail.toInt()]
        } else coded?.let { "Decode $it" }.orEmpty()
        telemetry = listOf(rates, description, stages).filter { it.isNotEmpty() }.joinToString("\n")
        report?.text = listOfNotNull(route, telemetry, q?.let { "Ceiling ${it.ceiling} Mb/s" })
            .filter { it.isNotEmpty() }.joinToString("\n")
    }

    fun openMenu(value: SessionMenu?) {
        if (value != null) release()
        menu = value
        updateGestureEdges()
        screen.importantForAccessibility = if (value == null) View.IMPORTANT_FOR_ACCESSIBILITY_AUTO
            else View.IMPORTANT_FOR_ACCESSIBILITY_NO
        if (value != null) hud = false
        updateDock()
    }

    fun chooseQuality(id: Int) {
        openMenu(null)
        if (!connected || editing || quality == null || id == 1 && !canSharpen) return
        if (quality?.preset?.toInt() != id && input?.selectQuality(id) != true) {
            explain("Video quality unavailable. Check sharing on the host.")
        }
    }

    fun chooseDisplay(item: Monitor) {
        openMenu(null)
        if (!connected || editing || item !in inventory) return
        if (!item.isActive && input?.select(item.displayId) != true) {
            explain("Display unavailable. Check sharing on the host.")
        }
    }

    fun toggleHud() {
        pointer.cancel(input)
        hud = !hud
    }

    fun showReport() {
        if (editing || !connected) return
        openMenu(null)
        val values = ui.label("", 16).apply { setTextIsSelectable(true) }
        sheet("Session Report", ui.page(ui.body().apply { add(values) }), ::dismiss)
        report = values
        updateVideo()
    }

    private fun perform(action: Controls.() -> Boolean): Boolean {
        if (editing || input?.interactive != true || !connected) return false
        pointer.commitTap()
        pointer.cancelPad()
        pointer.flush(input)
        val ok = input?.action() == true
        if (!ok) {
            if (input?.interactive != true) renderAccess()
            explain("Check host approval and release conflicting modifiers before typing.")
        }
        updateKeys()
        return ok
    }

    fun resize(width: UShort, height: UShort) {
        release()
        size = Dimensions(width.toInt(), height.toInt())
        project(true)
    }

    fun pending(resuming: Boolean) {
        connected = false
        displays(emptyList())
        quality = null
        rates = ""
        stages = ""
        coded = null
        hud = false
        veil.visibility = View.VISIBLE
        veil.text = if (resuming) "Reconnecting…" else "Connecting…"
        route = if (resuming) "Reconnecting" else "Connecting"
        access(null, 0u, emptyList())
    }

    fun attached(session: Controls, event: SessionEvent.Connected) {
        connected = true
        resize(event.width, event.height)
        access(session, 0u, emptyList())
        veil.visibility = View.GONE
        route = if (event.wan) "Anywhere" else "Wi-Fi"
        soundStatus(event.audio, false)
    }

    fun audio() { if (connected) openSound() }
    fun soundStatus(available: Boolean, muted: Boolean) {
        sound = when {
            !available -> "Audio off"
            muted -> "Muted"
            else -> "Audio live"
        }
    }

    fun path(wan: Boolean, rttMs: UInt, active: PeerPath? = null) {
        pointer.frames.fps = if (active?.route == PeerRoute.LAN || (active == null && !wan)) 120 else 60
        val ms = active?.rttMs?.roundToInt() ?: rttMs.toInt()
        highDelay = ms >= 80
        val link = active?.route?.title() ?: if (wan) "Anywhere" else "Wi-Fi"
        route = "$link · $ms ms"
        routeDescription = when {
            active != null -> "$link, round trip $ms milliseconds, minimum " +
                active.minimumMs.roundToInt() + ", queue delay " + active.queueMs.roundToInt() + " milliseconds"
            highDelay -> "High round trip time, $ms milliseconds. Possible relay."
            else -> route
        }
        updateVideo()
    }

    fun toggleInput() {
        val control = input ?: return
        if (!connected || editing || !control.canToggle) return
        release()
        pointer.clear()
        control.toggleInput()
        renderAccess()
    }

    fun reconcile(event: SessionEvent.Cursor) {
        if (input?.interactive == true) pointer.reconcile(event)
    }

    fun access(changed: Controls?, epoch: ULong, held: List<UShort>, paused: Boolean = false, canToggle: Boolean = false) {
        if (changed !== input || changed?.grant != epoch || paused) {
            // Cancel local jobs while the old epoch is still identifiable.
            // The sender handles the remote release at its grant boundary.
            closeKeyboard()
            pointer.cancel(null)
            pointer.clear()
            openMenu(null)
        }
        if (changed !== input) {
            input?.revoke()
            trackpadHost = changed?.trackpadHost
        }
        input = changed
        input?.reflect(epoch, held, paused, canToggle)
        if (input?.interactive == true) refreshTrackpad()
        renderAccess()
    }

    private fun renderAccess() {
        val previous = approved
        approved = input?.interactive == true
        updateGestureEdges()
        authorized = input?.hostInteractiveAuthorized == true
        canToggle = input?.canToggle == true
        if (!approved) {
            gestureCue = null
            closeKeyboard()
            pointer.clear()
        }
        screen.isClickable = approved
        screen.isLongClickable = approved
        screen.isFocusable = approved
        if (previous != approved) expanded = approved && preferDev
        pointer.mode(when {
            !approved -> MobilePointer.Mode.INSPECT
            trackpad -> MobilePointer.Mode.TRACKPAD
            else -> MobilePointer.Mode.TOUCH
        }, input)
        updateKeys()
    }

    private fun updateKeys() {
        held = input?.held.orEmpty()
        sticky = input?.sticky.orEmpty()
        shortcuts = input?.shortcuts.orEmpty()
    }

    fun reflect(event: SessionEvent.Access) = access(input, event.epoch, event.held, event.paused, event.canToggle)
    fun macros(values: List<Macro>) { macros = values }
    fun runMacro(macro: Macro) { perform { run(macro) } }
    fun toggleKey(key: Int) { perform { toggle(key) } }
    fun tapKey(key: Int) { perform { tap(key) } }
    fun editMacros() { if (held.isNotEmpty()) release() else edit() }

    fun toggleKeyboard() {
        if (keyboardOpen) release() else openKeyboard()
    }

    fun openDraft() {
        openMenu(null)
        openKeyboard(KeyboardMode.COMPOSE)
    }

    fun openKeyboard(mode: KeyboardMode = KeyboardMode.LIVE) {
        if (!approved || editing || menu != null || keyboardOpen) return
        // Resolve a pending field tap before changing input focus.
        pointer.commitTap()
        release()
        val token = ++keyboardToken
        priorHide = numericIme > 0 && mode == KeyboardMode.LIVE
        if (priorHide) root.postOnAnimation {
            root.postOnAnimation { if (token == keyboardToken) priorHide = false }
        }
        keyboard = mode
        updateGestureEdges()
        expanded = false
        collapsed = false
        hud = false
        updateDock()
    }

    fun liveEditor(): LiveInput {
        val token = keyboardToken
        fun current() = approved && keyboard == KeyboardMode.LIVE && token == keyboardToken
        return LiveInput(context, ::current, { text ->
            if (text.any { it == '\n' || it == '\r' || it == '\t' }) {
                // A multiline paste needs review. Keep any unsent text
                // from the previous Compose visit in this keyboard session.
                compose()
                draft += text
                true
            } else perform { type(text) }
        }, { usage -> perform { softKey(usage) } }, { composing = it }, ::release).also { liveInput = it }
    }

    fun latch(key: Int, time: Long) {
        if (keyboard == KeyboardMode.LIVE) perform { latch(key, time) }
    }

    fun softKey(key: Int) {
        if (keyboard == KeyboardMode.LIVE) perform { softKey(key) }
    }

    fun shortcut(action: Shortcut) {
        if (keyboard == KeyboardMode.LIVE) perform { shortcut(action) }
    }

    fun compose() {
        if (!keyboardOpen || !approved) return
        keyboardToken++
        priorHide = false
        activeIme = false
        liveInput?.retire()
        liveInput = null
        pointer.cancel(input)
        input?.release()
        updateKeys()
        composing = ""
        keyboard = if (keyboard == KeyboardMode.LIVE) KeyboardMode.COMPOSE else KeyboardMode.LIVE
    }

    fun changeDraft(text: String) {
        if (keyboard == KeyboardMode.COMPOSE) draft = text
    }

    fun sendDraft() {
        if (keyboard == KeyboardMode.COMPOSE && validDraft(draft) && perform { type(draft) }) draft = ""
    }

    private fun closeKeyboard() {
        if (!keyboardOpen) return
        keyboardToken++
        keyboard = KeyboardMode.OFF
        updateGestureEdges()
        liveInput?.retire()
        liveInput = null
        priorHide = false
        updateDock()
        draft = ""
        composing = ""
        activeIme = false
        pointer.keyboard(0)
        root.findFocus()?.clearFocus()
        context.getSystemService(InputMethodManager::class.java)?.hideSoftInputFromWindow(root.windowToken, 0)
    }

    fun release() {
        gestureCue = null
        closeKeyboard()
        pointer.cancel(input)
        input?.release()
        updateKeys()
    }

    fun end() {
        release()
        pointer.clear()
        input?.revoke()
        connected = false
        renderAccess()
        unlockRotation()
    }

    fun back(): Boolean = when {
        menu != null -> { openMenu(null); true }
        keyboardOpen -> { release(); true }
        hud -> { hud = false; true }
        expanded -> { expand(false); true }
        collapsed -> { collapse(); true }
        else -> false
    }

    fun collapse() {
        release()
        expanded = false
        hud = false
        collapsed = !collapsed
        updateDock()
    }

    fun expand(open: Boolean) {
        if (!open) release()
        expanded = open && input?.interactive == true
        preferDev = expanded
    }

    fun sheet(title: String, body: View, back: () -> Unit) {
        release()
        dismiss()
        hud = false
        val page = ui.column().apply {
            isClickable = true
            setBackgroundColor(colors.base)
            setPadding(safe.left, safe.top, safe.right, sheetBottom)
            add(ui.row().apply {
                setBackgroundColor(colors.panel)
                setPadding(ui.dp(8), ui.dp(4), ui.dp(8), ui.dp(4))
                add(ui.button("Back", Style.PLAIN, action = back), WRAP)
                add(ui.label(title, 18, true).apply { gravity = Gravity.CENTER }, 0, WRAP, 1f)
                add(ui.button("End", Style.DANGER, "Disconnect", disconnect), WRAP)
            })
            add(body, MATCH, 0, 1f)
        }
        panel = page
        updateGestureEdges()
        updateDock()
        content.importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS
        content.descendantFocusability = FrameLayout.FOCUS_BLOCK_DESCENDANTS
        root.addView(page, FrameLayout.LayoutParams(MATCH, MATCH))
        page.accessibilityPaneTitle = title
    }

    fun dismiss() {
        val old = panel ?: return
        context.getSystemService(InputMethodManager::class.java)?.hideSoftInputFromWindow(old.windowToken, 0)
        root.removeView(old)
        panel = null
        updateGestureEdges()
        updateDock()
        report = null
        content.importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_AUTO
        content.descendantFocusability = FrameLayout.FOCUS_AFTER_DESCENDANTS
    }
}
