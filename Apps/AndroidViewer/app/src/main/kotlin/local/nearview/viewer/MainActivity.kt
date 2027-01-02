package local.nearview.viewer

import android.Manifest
import android.content.res.Configuration
import android.graphics.Rect
import androidx.activity.ComponentActivity
import androidx.activity.addCallback
import androidx.activity.result.contract.ActivityResultContracts
import androidx.core.graphics.Insets
import androidx.core.view.ViewCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import android.app.KeyguardManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import android.view.HapticFeedbackConstants
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.view.SurfaceHolder
import android.view.TextureView
import android.view.View
import android.view.WindowManager
import android.view.inputmethod.InputMethodManager
import android.widget.FrameLayout
import android.widget.Toast
import java.util.concurrent.Executors
import local.nearview.core.Device
import local.nearview.core.EndReason
import local.nearview.core.Enrollment
import local.nearview.core.InvitationPreview
import local.nearview.core.Peer
import local.nearview.core.PeerKey
import local.nearview.core.PeerRoute
import local.nearview.core.peerPreview
import local.nearview.core.SessionEvent
import local.nearview.core.reviewedPeer

// During an IME dismissal Android can report the bars as hidden before
// the outgoing three-button Home target stops handling touches. Keep the
// controls out of that strip even in immersive mode. Video stays edge to edge.
internal fun WindowInsetsCompat.sessionControls(): Insets = Insets.max(
    getInsets(WindowInsetsCompat.Type.systemBars() or WindowInsetsCompat.Type.displayCutout()),
    getInsetsIgnoringVisibility(WindowInsetsCompat.Type.navigationBars()),
)

/** A new Activity starts at local pairing or Connect. An Intent, saved bundle,
 * remote peer or stale permission callback can never initiate a session. */
class MainActivity : ComponentActivity() {
    private val main = Handler(Looper.getMainLooper())
    private val io = Executors.newSingleThreadExecutor()
    private val returning = ReturnIntent()
    private val vault by lazy { Vault(applicationContext) }
    private lateinit var frame: FrameLayout
    private lateinit var ui: Ui
    private lateinit var pages: PairPages
    private var back: (() -> Unit)? = null
    private var resumed = false
    private var active = false
    private var covered = false
    private val viewerKind get() = if (tabletDisplay()) "android_tablet" else "android_phone"
    private var generation = 0L
    private var device: Device? = null
    private var paired: Peer? = null
    private var key: PeerKey? = null
    private var directJoin: DirectJoin? = null
    private var policy = "auto"
    private var savedComputer = SavedComputer()

    private data class Storage(
        val device: Device, val key: PeerKey, val peer: Peer?, val policy: String, val macros: List<Macro>,
        val info: SavedComputer,
    )
    private var macros = emptyList<Macro>()
    private var camera: PairCamera? = null
    private var offer: Enrollment? = null
    private var permission: Boolean? = null

    private var stage: SessionScreen? = null
    private var panels: Panels? = null
    private var worker: ViewerWorker? = null
    private var sound = false
    private var hevc = true
    private var preferredQuality: UByte = 1u
    private var layout = SessionLayout()
    private var audioAvailable = false
    private var mute = false
    private var volume = 80

    private val privacy = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            when (intent.action) {
                Intent.ACTION_SCREEN_OFF -> suspendViewer(EndReason.SCREEN_LOCK)
                Intent.ACTION_SCREEN_ON, Intent.ACTION_USER_PRESENT -> wake()
            }
        }
    }

    @Suppress("DEPRECATION")
    override fun onCreate(savedInstanceState: Bundle?) {
        val dark = Palette(this).dark
        setTheme(if (dark) android.R.style.Theme_Material_NoActionBar else android.R.style.Theme_Material_Light_NoActionBar)
        super.onCreate(null)
        window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        if (Build.VERSION.SDK_INT >= 33) setRecentsScreenshotEnabled(false)
        onBackPressedDispatcher.addCallback(this) { goBack() }
        WindowCompat.setDecorFitsSystemWindows(window, false)
        window.attributes = window.attributes.apply {
            layoutInDisplayCutoutMode = if (Build.VERSION.SDK_INT >= 30)
                WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS
            else WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
        }
        ui = Ui(this)
        pages = PairPages(ui)
        frame = object : FrameLayout(this) {
            override fun dispatchTouchEvent(event: android.view.MotionEvent): Boolean {
                if (covered) return true
                return super.dispatchTouchEvent(event)
            }
            override fun dispatchGenericMotionEvent(event: android.view.MotionEvent): Boolean {
                if (stage != null && (covered || !hasWindowFocus())) return false
                return super.dispatchGenericMotionEvent(event)
            }
            // Intercept physical keys at the viewer content boundary before
            // any local child can consume a supported remote shortcut.
            override fun dispatchKeyEvent(event: android.view.KeyEvent): Boolean {
                if (resumed && active && hasWindowFocus() && unlocked() && stage?.hardware(event) == true) return true
                return super.dispatchKeyEvent(event)
            }
        }.apply {
            descendantFocusability = FrameLayout.FOCUS_AFTER_DESCENDANTS
            isFocusableInTouchMode = true
            setBackgroundColor(ui.colors.base)
            isSaveFromParentEnabled = false
            if (Build.VERSION.SDK_INT >= 30) {
                importantForContentCapture = View.IMPORTANT_FOR_CONTENT_CAPTURE_NO_EXCLUDE_DESCENDANTS
            }
            importantForAutofill = View.IMPORTANT_FOR_AUTOFILL_NO_EXCLUDE_DESCENDANTS
            filterTouchesWhenObscured = true
        }
        setContentView(frame)
        ViewCompat.setOnApplyWindowInsetsListener(frame) { _, insets ->
            applyInsets(insets)
            insets
        }
        // API 28–29 do not deliver typed IME insets with adjustNothing.
        // Derive only the overlay clearance from the visible window.
        if (Build.VERSION.SDK_INT < 30) {
            val visible = Rect()
            frame.viewTreeObserver.addOnGlobalLayoutListener {
                if (stage != null) {
                    frame.getWindowVisibleDisplayFrame(visible)
                    val keyboard = (frame.height - visible.bottom).takeIf { it > dp(96) } ?: 0
                    ViewCompat.getRootWindowInsets(frame)?.let { applyInsets(it, keyboard) }
                }
            }
        }
        frame.requestApplyInsets()
        val filter = IntentFilter(Intent.ACTION_SCREEN_OFF).apply {
            addAction(Intent.ACTION_SCREEN_ON)
            addAction(Intent.ACTION_USER_PRESENT)
        }
        if (Build.VERSION.SDK_INT >= 33) registerReceiver(privacy, filter, RECEIVER_NOT_EXPORTED)
        else registerReceiver(privacy, filter)
    }

    private fun unlocked() = getSystemService(PowerManager::class.java)?.isInteractive == true &&
        getSystemService(KeyguardManager::class.java)?.isKeyguardLocked == false

    override fun onResume() {
        super.onResume()
        resumed = true
        if (covered) {
            if (!unlocked()) suspendViewer(EndReason.SCREEN_LOCK)
            else {
                covered = false
                frame.foreground = null
                worker?.muted = mute
            }
        }
        wake()
    }

    override fun onPause() {
        resumed = false
        main.removeCallbacks(recheckUnlock)
        // Older split-screen hosts pause a visible pane when focus moves.
        // Keep its surface attached under an opaque cover. Never continue
        // playback, typing or control in a hidden or locked Activity.
        when {
            !unlocked() -> suspendViewer(EndReason.SCREEN_LOCK)
            isInMultiWindowMode && stage != null -> {
                covered = true
                frame.foreground = android.graphics.drawable.ColorDrawable(ui.colors.base)
                stage?.release()
                worker?.muted = true
            }
            else -> suspendViewer(EndReason.BACKGROUND)
        }
        super.onPause()
    }

    override fun onStop() {
        if (active) suspendViewer(if (unlocked()) EndReason.BACKGROUND else EndReason.SCREEN_LOCK)
        super.onStop()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (!hasFocus) stage?.release() else {
            wake()
            restoreImmersive()
        }
    }

    override fun onDestroy() {
        resumed = false
        suspendViewer(EndReason.DISCONNECT)
        unregisterReceiver(privacy)
        io.shutdown()
        super.onDestroy()
    }

    private fun goBack() { back?.invoke() ?: finish() }

    private fun suspendViewer(reason: EndReason) {
        main.removeCallbacks(recheckUnlock)
        if (reason == EndReason.BACKGROUND) {
            if (active) returning.pause()
        } else {
            returning.clear()
            permission = null
        }
        active = false
        covered = false
        frame.foreground = null
        generation++
        closeReview()
        endMedia(reason)
        device?.close()
        device = null
        key?.close()
        key = null
        policy = "auto"
        paired = null
        savedComputer = SavedComputer()
        macros = emptyList()
        // A full opaque cover also protects split screen and app transitions.
        display(View(this).apply { setBackgroundColor(ui.colors.base) })
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        // Preserve the worker, direct endpoint, decoder target, draft and
        // current authentication epoch. The stage owns the new projection.
        stage?.configurationChanged()
        restoreImmersive()
        camera?.transform()
        frame.requestApplyInsets()
    }

    private fun applyInsets(insets: WindowInsetsCompat, legacyIme: Int? = null) {
        val bars = insets.getInsets(WindowInsetsCompat.Type.systemBars() or WindowInsetsCompat.Type.displayCutout())
        val ime = legacyIme ?: insets.getInsets(WindowInsetsCompat.Type.ime()).bottom
        val page = stage
        if (page != null) {
            frame.setPadding(0, 0, 0, 0)
            page.insets(insets.sessionControls(), ime, insets.getInsets(WindowInsetsCompat.Type.mandatorySystemGestures()))
        } else frame.setPadding(bars.left, bars.top, bars.right, maxOf(bars.bottom, ime))
    }

    private fun restoreImmersive() {
        val page = stage ?: return
        if (page.keyboardOpen || page.editing || covered) return
        WindowCompat.getInsetsController(window, frame).apply {
            systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            hide(WindowInsetsCompat.Type.systemBars())
        }
    }

    @Suppress("DEPRECATION")
    private fun display(content: View, action: (() -> Unit)? = null) {
        back = action
        getSystemService(InputMethodManager::class.java)?.hideSoftInputFromWindow(frame.windowToken, 0)
        val viewing = stage?.root === content
        window.setSoftInputMode(if (viewing) WindowManager.LayoutParams.SOFT_INPUT_ADJUST_NOTHING
            else WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE)
        WindowCompat.getInsetsController(window, frame).apply {
            isAppearanceLightStatusBars = !viewing && !ui.colors.dark
            isAppearanceLightNavigationBars = !viewing && !ui.colors.dark
            if (viewing) restoreImmersive() else show(WindowInsetsCompat.Type.systemBars())
        }
        if (viewing) frame.setPadding(0, 0, 0, 0)
        frame.removeAllViews()
        frame.addView(content, FrameLayout.LayoutParams(MATCH, MATCH))
        ViewCompat.getRootWindowInsets(frame)?.let { applyInsets(it) }
        frame.requestApplyInsets()
    }

    // On a display handoff SCREEN_ON or focus may precede the interactive
    // power and unlocked keyguard readings. A device without a PIN may
    // never issue a later USER_PRESENT. Re-check briefly while resumed,
    // without ever revealing content while locked or restoring a lock's
    // cleared return intent.
    private val recheckUnlock = Runnable { activate() }
    private fun wake() {
        main.removeCallbacks(recheckUnlock)
        if (!resumed || active) return
        activate()
        if (!active) for (delay in listOf(160L, 480L, 1200L, 2600L)) {
            main.postDelayed(recheckUnlock, delay)
        }
    }

    private fun activate() {
        if (!resumed || active || isFinishing || isDestroyed || !unlocked()) return
        main.removeCallbacks(recheckUnlock)
        active = true
        openStorage()
    }

    /** Discard work completed after pause, lock, cancellation or a new attempt.
     * All file writes are serialized with the next read of the same vault. */
    private fun <T> background(
        work: () -> T, discard: (T) -> Unit = {}, complete: (Result<T>) -> Unit,
    ) {
        val token = generation
        io.execute {
            val result = runCatching(work)
            main.post {
                if (active && token == generation && !isFinishing && unlocked()) complete(result)
                else {
                    result.onSuccess(discard)
                    if (active && token == generation && !isFinishing && !unlocked()) {
                        suspendViewer(EndReason.SCREEN_LOCK)
                        wake()
                    }
                }
            }
        }
    }

    private fun openStorage() {
        generation++
        device?.close()
        device = null
        key?.close()
        key = null
        policy = "auto"
        display(pages.message("Nearview", "Opening secure storage…"))
        background({
            val peer = vault.peer()
            val values = vault.macros()
            val option = vault.policy()
            val info = vault.presentation()
            val current = vault.device()
            try { Storage(current, vault.endpointKey(), peer, option, values, info) }
            catch (failure: Throwable) { current.close(); throw failure }
        }, { it.device.close(); it.key.close() }) { result ->
            val (current, endpoint, target, option, saved, info) = result.getOrElse { error ->
                if (error is LinkageError) {
                    returning.clear()
                    display(pages.message("Viewer unavailable",
                        "Install a matching Nearview build for this device. Your pairing is unchanged."))
                } else storageError()
                return@background
            }
            device = current
            key = endpoint
            policy = option
            paired = target
            macros = saved
            savedComputer = info
            val share = target?.let(returning::resume)
            if (target != null && share != null) start(target, share) else home()
        }
    }

    private fun storageError() {
        returning.clear()
        fun reset() {
            display(pages.confirm("Reset this viewer?",
                "This permanently removes this viewer’s identity, computer pairing and local macros. Pair both devices again.",
                "Reset viewer", ::storageError) {
                display(pages.message("Nearview", "Resetting local storage…"))
                background({ vault.reset() }) { if (it.isSuccess) openStorage() else storageError() }
            }, ::storageError)
        }
        display(pages.confirm("Secure storage unavailable",
            "Unlock this device and retry. If its Android Keystore key was lost, reset this viewer to pair again.",
            "Reset options", ::openStorage, "Retry", ::reset), null)
    }

    private fun closeReview() {
        camera?.close()
        camera = null
        offer?.let { it.cancel(); it.close() }
        offer = null
        directJoin?.cancel()
        directJoin = null
    }

    private fun home(message: String? = null) {
        generation++
        closeReview()
        returning.clear()
        val id = device ?: return
        val target = paired
        val request = permission
        permission = null
        if (request == true && cameraPermitted()) {
            scan()
            return
        }
        val note = if (request == false) "Camera access is off. Allow Camera in Settings or use Paste Code." else message
        // Verify ID must use the same local identity as the reviewed connection.
        // Manual setup always shows the LAN certificate, including when unpaired.
        val viewer = if (target?.direct == true) {
            key?.fingerprint() ?: return storageError()
        } else id.fingerprint()
        display(ViewerHome(ui, viewer, target, savedComputer, policy, note, sound, hevc,
            scan = ::offerScan, paste = { enter(false) }, manual = { enter(true, it) },
            connect = { target?.let { start(it, null) } }, forget = { forget() },
            relays = { target?.let { relayOptions(it) } }, save = ::saveSettings,
            cameraSettings = if (request == false) ::openCameraSettings else null).view())
    }

    private fun saveSettings(name: String, audio: Boolean, video: Boolean) {
        sound = audio
        hevc = video
        val target = paired
        if (target == null || savedComputer.label == name) {
            home()
            return
        }
        val update = savedComputer.copy(label = name)
        display(pages.message("Nearview", "Saving the computer name…"))
        background({ vault.updatePresentation(target, update) }) { result ->
            if (result.isSuccess) {
                savedComputer = update
                home()
            } else home("Couldn’t save the name. Check local storage and try again.")
        }
    }

    private fun rememberRoute(target: Peer, route: PeerRoute) {
        if (savedComputer.lastRoute == route) return
        val update = savedComputer.copy(lastRoute = route)
        savedComputer = update
        // Serialize with all other protected writes. A failed cosmetic
        // update neither ends a live session nor replaces the paired pin.
        background({ vault.updatePresentation(target, update) }) { }
    }

    private fun relayOptions(target: Peer) {
        if (!target.direct || paired != target || stage != null) return
        display(pages.relay(policy, { home() }) { selected ->
            display(pages.message("Nearview", "Saving connection settings…"))
            background({ vault.updatePolicy(target, selected) }) {
                if (it.isFailure) storageError() else {
                    policy = selected
                    home()
                }
            }
        }) { home() }
    }

    // Validate first. A second scan of the same computer can restore its
    // host-side approval. Replacing a different pin needs explicit consent,
    // and the existing trust record stays in place until enrollment finishes.
    private fun reviewReplacement(pin: String, direct: Boolean, begin: () -> Unit) {
        val current = paired
        if (current == null || (current.direct == direct && current.fingerprint == pin)) {
            begin()
            return
        }
        display(pages.confirm("Replace saved computer?",
            "If pairing succeeds, this device will replace the saved computer. Other viewers won’t change.",
            "Replace and Pair", { home() }, action = begin)) { home() }
    }

    private fun forget() {
        display(pages.confirm("Forget this computer?",
            "Connecting again will require pairing. The host keeps its own list of approved viewers.",
            "Forget Computer", { home() }) {
            display(pages.message("Nearview", "Removing the saved pairing…"))
            background({ vault.forget() }) {
                if (it.isSuccess) {
                    paired = null
                    savedComputer = SavedComputer()
                    policy = "auto"
                    sound = false
                    home()
                } else storageError()
            }
        }) { home() }
    }

    private fun cameraPermitted() = checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED

    private fun cameraResult(granted: Boolean) {
        permission = granted && cameraPermitted()
        if (active && device != null) home()
    }

    private val cameraRequest = registerForActivityResult(ActivityResultContracts.RequestPermission(), ::cameraResult)
    private val cameraSettings = registerForActivityResult(ActivityResultContracts.StartActivityForResult()) {
        cameraResult(cameraPermitted())
    }

    private fun openCameraSettings() {
        val intent = Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", packageName, null))
        try { cameraSettings.launch(intent) }
        catch (_: android.content.ActivityNotFoundException) { home("Open app settings to allow Camera or use Paste Code.") }
    }

    private fun offerScan() {
        if (!packageManager.hasSystemFeature(PackageManager.FEATURE_CAMERA_ANY)) {
            home("Camera unavailable. Use Paste Code instead.")
        } else scan()
    }

    private fun scan() {
        if (!cameraPermitted()) {
            cameraRequest.launch(Manifest.permission.CAMERA)
            return
        }
        val texture = TextureView(this)
        display(ui.scanner(ui.column().apply {
            background = ui.shape(ui.colors.panel, 22)
            clipToOutline = true
            add(ui.row().apply {
                setPadding(ui.dp(12), ui.dp(6), ui.dp(8), ui.dp(6))
                add(ui.label("Scan QR", 20, true), 0, WRAP, 1f)
                add(ui.button("Cancel", Style.PLAIN) { home() }, WRAP)
            })
            add(texture, MATCH, 0, 1f)
            add(ui.button("Paste Code", Style.PLAIN) { closeReview(); enter(false) })
        })) { home() }
        camera = PairCamera(texture) { code ->
            closeReview()
            if (code == null) home("Camera unavailable. Use Paste Code instead.")
            else if (review(false, "", "", code)) confirmHaptic()
            else home("Invalid or expired code. Request a new code on the host.")
        }.also { it.start() }
    }

    private fun enter(manual: Boolean, suggestion: String = "") {
        display(pages.entry(manual, { home() }, device?.fingerprint(), suggestion) { address, port, code ->
            review(manual, address, port, code)
        }) { home() }
    }

    private fun review(manual: Boolean, address: String, port: String, raw: String): Boolean {
        val id = device ?: return false
        val code = raw.trim()
        if (!manual && (code.startsWith("nearview://pair/3/") || code.startsWith("nearview://pair/4/"))) return reviewDirect(code)
        val preview = try {
            if (manual) {
                val target = reviewedPeer(address, port.toUShortOrNull() ?: return false, code)
                InvitationPreview("unknown", listOf(target.address), target.port, target.fingerprint, 0u)
            } else Enrollment.parse(code).also { offer = it }.preview()
        } catch (_: Exception) {
            closeReview()
            return false
        }
        if (preview.fingerprint == id.fingerprint()) {
            closeReview()
            return false
        }
        val platform = HostPlatform.from(preview.hostPlatform)
        display(pages.review(preview, id.fingerprint(), !manual, { home() }) { selected ->
            reviewReplacement(preview.fingerprint, direct = false) {
                val pending = offer
                if (manual) savePeer(reviewedPeer(selected, preview.port, preview.fingerprint), platform)
                else if (pending != null) {
                    display(pages.waitForApproval(id.fingerprint()) { home() }) { home() }
                    val kind = viewerKind
                    background({ pending.enrollDevice(id, selected, preview.fingerprint, kind) }) { result ->
                        result.fold({ savePeer(it, platform) }) {
                            home("Pairing didn’t finish. Check both devices and request a new code on the host.")
                        }
                    }
                }
            }
        }) { home() }
        return true
    }

    private fun reviewDirect(code: String): Boolean {
        val identity = key ?: return false
        val preview = runCatching { peerPreview(code) }.getOrNull() ?: return false
        val pin = identity.fingerprint()
        if (preview.fingerprint == pin) return false
        val platform = HostPlatform.from(preview.hostPlatform)
        display(pages.reviewDirect(preview.fingerprint, pin, { home() }, preview.customRelays, platform) { chosen ->
            if (chosen == "direct_only" && !preview.lan) {
                home("Connect both devices to the same Wi-Fi network, then create a new code.")
            } else reviewReplacement(preview.fingerprint, direct = true) {
                val task = DirectJoin()
                directJoin = task
                display(pages.waitForApproval(pin) { home() }) { home() }
                val kind = viewerKind
                background({ task.join(identity, chosen, code, preview.fingerprint, kind) }) { result ->
                    result.fold({ savePeer(it, platform, chosen) }) {
                        home("Check Relay Settings and create a new code on your computer.")
                    }
                }
            }
        }) { home() }
        return true
    }

    private fun confirmHaptic() {
        frame.performHapticFeedback(if (Build.VERSION.SDK_INT >= 30) HapticFeedbackConstants.CONFIRM
            else HapticFeedbackConstants.VIRTUAL_KEY)
    }

    private fun savePeer(target: Peer, platform: HostPlatform, chosen: String = "auto") {
        closeReview()
        val previous = paired
        display(pages.message("Nearview", "Saving the verified computer…"))
        background({ vault.remember(target, chosen, platform, expected = previous) }) { result ->
            savedComputer = result.getOrElse { storageError(); return@background }
            if (previous?.fingerprint != target.fingerprint || previous.direct != target.direct) sound = false
            paired = target
            policy = chosen
            confirmHaptic()
            home()
        }
    }

    private fun start(target: Peer, share: ULong?, delayMs: Long = 0) {
        if (!active || !unlocked() || paired != target) return
        val id = device ?: return
        val identity = key ?: return
        val token = ++generation
        val page = SessionScreen(ui, { disconnect() }, ::openSound, { panels?.list() }) {
            Toast.makeText(this, it, Toast.LENGTH_SHORT).show()
        }
        if (share != null) page.restoreLayout(layout)
        stage = page
        panels = Panels(page, { macros }) { values, done ->
            background({ vault.update(values) }) {
                if (it.isSuccess) {
                    macros = values
                    page.macros(values)
                }
                done(it.isSuccess)
            }
        }
        page.macros(macros)
        page.pending(share != null)
        page.screen.holder.addCallback(object : SurfaceHolder.Callback {
            override fun surfaceCreated(holder: SurfaceHolder) {
                main.postDelayed({
                    if (token == generation && active && unlocked() && stage === page &&
                        worker == null && holder.surface.isValid) {
                        val job = ViewerWorker(applicationContext, id, target, identity, policy,
                            holder.surface, share, hevc, sound, preferredQuality, ::event)
                        job.muted = covered || mute
                        job.volume = volume
                        worker = job
                        job.start()
                    }
                }, delayMs)
            }

            override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) = Unit
            override fun surfaceDestroyed(holder: SurfaceHolder) {
                if (stage !== page) return
                endMedia(EndReason.DISCONNECT)
                main.post {
                    if (token == generation && active) home("Display closed. Connect again when ready.")
                }
            }
        })
        display(page.root) {
            if (page.editing) panels?.back() else if (!page.back()) disconnect()
        }
    }

    private fun openSound() {
        panels?.audio(audioAvailable, mute, volume) { muted, level ->
            mute = muted
            volume = level
            worker?.muted = muted
            worker?.volume = level
            stage?.soundStatus(audioAvailable, muted)
        }
    }

    private fun endMedia(reason: EndReason) {
        val current = stage
        stage = null
        panels = null
        if (current != null) layout = current.layout()
        current?.end()
        worker?.stop(reason)
        worker = null
        audioAvailable = false
    }

    private fun disconnect() {
        endMedia(EndReason.DISCONNECT)
        home()
    }

    private fun event(job: ViewerWorker, value: SessionEvent) {
        val page = stage ?: return
        val target = paired ?: return
        if (job !== worker || !active) return
        if (!unlocked()) {
            suspendViewer(EndReason.SCREEN_LOCK)
            return
        }
        when (value) {
            is SessionEvent.Connected -> {
                val input = job.controls() ?: return
                returning.connected(target, value.sharing)
                page.attached(input, value)
                audioAvailable = value.audio
                page.soundStatus(value.audio, mute)
            }
            is SessionEvent.Quality -> {
                preferredQuality = value.preset
                page.quality(value, job.canSharpen)
            }
            is SessionEvent.Displays -> page.displays(value.monitors)
            is SessionEvent.Switched -> page.switched(value.monitor)
            is SessionEvent.Resize -> page.resize(value.width, value.height)
            is SessionEvent.Access -> page.reflect(value)
            is SessionEvent.Cursor -> page.reconcile(value)
            is SessionEvent.Configure -> page.dimensions(value)
            is SessionEvent.Pipeline -> {
                page.refreshTrackpad()
                page.pipeline(value, job.decodeUs, job.stale)
            }
            is SessionEvent.Path -> {
                val measured = value.active?.route ?: if (!value.wan) PeerRoute.LAN else null
                measured?.let { rememberRoute(target, it) }
                page.path(value.wan, value.rttMs, value.active)
                page.rates(value.hevc, value.videoKbps, value.targetKbps)
            }
            SessionEvent.AudioOff -> {
                audioAvailable = false
                page.soundStatus(false, mute)
                panels?.audioOff()
            }
            is SessionEvent.Ended -> {
                endMedia(EndReason.DISCONNECT)
                val next = returning.retry(target, value.retryable)
                if (next == null) home(value.message) else start(target, next.first, next.second)
            }
            else -> Unit // The worker consumes all compressed media.
        }
    }

}
