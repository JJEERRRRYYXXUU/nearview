package local.nearview.viewer

import android.animation.ValueAnimator
import android.os.SystemClock
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.FastOutSlowInEasing
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.tween
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.PressInteraction
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowLeft
import androidx.compose.material.icons.automirrored.filled.Send
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.layout.boundsInWindow
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import kotlin.math.roundToInt
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.collectLatest
import local.nearview.core.PadShortcut

/** Video under the floating controls is untrusted, so the glass has a dark
 * backing in both appearances. All interactive foregrounds stay opaque. */
internal object SessionColors {
    val glass = Color(0xF0161B24)
    val edge = Color(0xFF394454)
    val key = Color(0xFF293447)
    val action = Color(0xFFA1C5FF)
    val control = Color(0xFFFFCB79)
    val onControl = Color(0xFF241902)
    val stop = Color(0xFFFFADAA)
    val active = Color(0xFF1257C9)
    val healthy = Color(0xFF73DFAD)
    val secondary = Color(0xFFB4C2D8)
    val theme = darkColorScheme(primary = action, onPrimary = Color.Black, primaryContainer = active,
        onPrimaryContainer = Color.White, surface = Color(0xFF161B24), onSurface = Color.White,
        onSurfaceVariant = secondary, surfaceVariant = key, error = stop)
}

private val hairline = BorderStroke(Dp.Hairline, SessionColors.edge)
private val keyLabel = TextStyle(fontSize = 11.5.sp, lineHeight = 15.sp, fontWeight = FontWeight.Medium)

@Composable
internal fun SessionChrome(page: SessionScreen) {
    MaterialTheme(colorScheme = SessionColors.theme) {
        val density = LocalDensity.current
        val ime = maxOf(WindowInsets.ime.getBottom(density), page.numericIme)
        val bottom = with(density) { maxOf(ime, page.bottomBar).toDp() }
        BoxWithConstraints(Modifier.fillMaxSize().padding(bottom = bottom)) {
            var toolsHeight by remember { mutableIntStateOf(0) }
            val remaining = maxHeight - with(density) { toolsHeight.toDp() }
            val compact = maxHeight < 215.dp || LocalDensity.current.fontScale > 1.6f && maxHeight < 300.dp
            val fitsDock = !page.keyboardOpen || (maxHeight >= 320.dp && density.fontScale <= 1.4f) ||
                maxHeight >= 440.dp
            val menu = page.menu
            if (menu != null) {
                SessionMenuPanel(page, menu, twoColumns = menu == SessionMenu.MORE && maxWidth >= 600.dp)
                return@BoxWithConstraints
            }
            Column(Modifier.align(Alignment.TopCenter).padding(horizontal = 8.dp, vertical = 4.dp),
                horizontalAlignment = Alignment.CenterHorizontally) {
                if (!page.collapsed && (!page.keyboardOpen || remaining >= 64.dp)) {
                    Status(page)
                    if (page.hud) SessionDetails(page,
                        Modifier.heightIn(max = (remaining - 60.dp).coerceAtLeast(80.dp)))
                }
                GestureNotice(page)
            }
            if (page.connected) {
                Column(Modifier.align(Alignment.BottomCenter).fillMaxWidth().onSizeChanged { toolsHeight = it.height },
                    horizontalAlignment = Alignment.CenterHorizontally) {
                    when {
                        page.collapsed -> Surface(Modifier.align(Alignment.End).padding(8.dp),
                            color = SessionColors.glass, contentColor = Color.White, shape = CircleShape, border = hairline) {
                            ChromeButton(page::collapse) { Icon(Icons.Default.KeyboardArrowUp, "Show controls") }
                        }
                        fitsDock -> Toolbar(page)
                    }
                    val token = page.keyboardToken
                    if (page.keyboardOpen) key(token) {
                        LaunchedEffect(ime, toolsHeight) {
                            if (toolsHeight > 0) page.keyboardInsets(token, ime, toolsHeight)
                        }
                        KeyboardDock(page, compact, Modifier.fillMaxWidth())
                    }
                }
            }
        }
    }
}

@Composable
private fun ChromeButton(
    action: () -> Unit,
    modifier: Modifier = Modifier,
    content: @Composable () -> Unit,
) {
    IconButton(action, modifier.size(48.dp), colors = IconButtonDefaults.iconButtonColors(
        contentColor = SessionColors.action), content = content)
}

// Text draws above the video without another touch target. Repeated
// gestures restart one timer, never a queue of toasts or an IME inset.
@Composable
private fun GestureNotice(page: SessionScreen) {
    val cue = page.gestureCue ?: return
    val alpha = remember(cue) { Animatable(1f) }
    LaunchedEffect(cue) {
        delay(720)
        if (ValueAnimator.areAnimatorsEnabled()) alpha.animateTo(0f, tween(130))
        page.clearCue(cue)
    }
    if (!page.hud && !page.collapsed && !page.keyboardOpen) {
        Text(cue.title, Modifier.padding(top = 4.dp).graphicsLayer { this.alpha = alpha.value }
            .background(SessionColors.glass, CircleShape).padding(horizontal = 14.dp, vertical = 6.dp),
            style = MaterialTheme.typography.labelMedium, color = Color.White)
    }
}

@Composable
private fun Status(page: SessionScreen) {
    if (!page.connected) {
        TextButton(page.disconnect, Modifier.heightIn(min = 48.dp)) {
            Icon(Icons.Default.Close, null)
            Spacer(Modifier.width(6.dp))
            Text("Cancel")
        }
        return
    }
    val mode = if (page.approved) "Control" else "View"
    val detail = if (page.hud) "Hide session details" else "Show session details"
    Box(Modifier.heightIn(min = 48.dp).clip(CircleShape).clickable(role = Role.Button, onClick = page::toggleHud)
        .semantics {
            contentDescription = detail
            stateDescription = "Live, $mode"
            liveRegion = LiveRegionMode.Polite
        }, contentAlignment = Alignment.Center) {
        Surface(shape = CircleShape, color = SessionColors.glass, contentColor = Color.White, border = hairline) {
            Row(Modifier.padding(horizontal = 14.dp, vertical = 8.dp), verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Box(Modifier.size(9.dp).background(SessionColors.healthy, CircleShape))
                Text(mode, color = if (page.approved) SessionColors.control else Color.White,
                    style = MaterialTheme.typography.labelLarge)
            }
        }
    }
}

@Composable
private fun SessionDetails(page: SessionScreen, modifier: Modifier) {
    Surface(modifier.widthIn(max = 380.dp), shape = RoundedCornerShape(20.dp),
        color = SessionColors.glass, contentColor = Color.White, border = hairline) {
        Column(Modifier.verticalScroll(rememberScrollState()).padding(horizontal = 16.dp, vertical = 12.dp),
            verticalArrangement = Arrangement.spacedBy(6.dp)) {
            Text(page.route, color = if (page.highDelay) SessionColors.control else SessionColors.healthy,
                style = MaterialTheme.typography.titleSmall, modifier = Modifier.semantics {
                    contentDescription = page.routeDescription
                })
            if (!page.approved) Text(if (page.authorized) "Control paused" else "Approve on Host",
                color = SessionColors.control, style = MaterialTheme.typography.labelLarge)
            if (page.telemetry.isNotEmpty()) Text(page.telemetry, style = MaterialTheme.typography.bodySmall)
            Row(Modifier.horizontalScroll(rememberScrollState())) {
                Key("Report", action = page::showReport)
                Key(page.sound, name = "Sound controls. " + page.sound, action = page::audio)
            }
        }
    }
}

/** Only this layer fades. The opaque edge target sits above its hit frame.
 * Hit testing in SessionScreen changes immediately, including mid-fade. */
@Composable
private fun Toolbar(page: SessionScreen) {
    val dimmed = page.dockDimmed
    val target = if (dimmed) 0.2f else 1f
    val opacity = if (ValueAnimator.areAnimatorsEnabled()) {
        animateFloatAsState(target, tween(130, easing = FastOutSlowInEasing), label = "Cursor over dock")
    } else rememberUpdatedState(target)
    DisposableEffect(page) { onDispose { page.removeDock() } }
    Column(Modifier.widthIn(max = 576.dp).padding(horizontal = 8.dp).padding(bottom = 8.dp),
        horizontalAlignment = Alignment.CenterHorizontally) {
        Box(Modifier.size(84.dp, 48.dp).clip(CircleShape)
            .clickable(role = Role.Button, onClick = page::dockHandle)
            .semantics { contentDescription = if (dimmed) "Restore controls" else "Hide controls" },
            contentAlignment = Alignment.BottomCenter) {
            Box(Modifier.size(58.dp, 18.dp).background(SessionColors.glass, RoundedCornerShape(12.dp, 12.dp, 0.dp, 0.dp)),
                contentAlignment = Alignment.Center) {
                Box(Modifier.size(32.dp, 4.dp).background(SessionColors.secondary, CircleShape))
            }
        }
        Column(Modifier.graphicsLayer { alpha = opacity.value }.onGloballyPositioned { coordinates ->
            val frame = coordinates.boundsInWindow()
            page.dockBounds(frame.left, frame.top, frame.right, frame.bottom)
        }.then(if (dimmed) Modifier.clearAndSetSemantics { } else Modifier),
            horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(4.dp)) {
            if (page.expanded && page.approved) DeveloperKeys(page)
            Surface(shape = RoundedCornerShape(32.dp), color = SessionColors.glass, contentColor = Color.White, border = hairline) {
                BoxWithConstraints(Modifier.padding(4.dp)) {
                    val measurer = rememberTextMeasurer()
                    val density = LocalDensity.current
                    val cell = remember(measurer, density) {
                        val widest = listOf("Keyboard", "Trackpad", "Readable").maxOf {
                            measurer.measure(it, keyLabel).size.width
                        }
                        with(density) { (widest.toDp() + 6.dp).coerceAtLeast(48.dp) }
                    }
                    val columns = when {
                        maxWidth >= cell * 6 -> 6
                        maxWidth >= cell * 3 -> 3
                        else -> 2
                    }
                    Column(Modifier.fillMaxWidth()) {
                        repeat(6 / columns) { row ->
                            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                                repeat(columns) { col -> DockButton(page, row * columns + col) }
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun RowScope.DockButton(page: SessionScreen, index: Int) {
    val control = page.approved
    val input = if (page.trackpad) "Trackpad" else "Touch"
    val role = if (control) "Control" else "View"
    when (index) {
        0 -> DockAction(role, when {
            !page.authorized -> "View. Approve on Host"
            !page.canToggle -> role
            control -> "Control. Switch to View"
            else -> "View. Switch to Control"
        }, when {
            !page.authorized -> null
            control -> Glyph.CONTROL
            else -> Glyph.VIEW
        }, page.canToggle, control, onClick = page::toggleInput)
        1 -> DockAction(input, if (page.trackpad) "Trackpad. Switch to Touch" else "Touch. Switch to Trackpad",
            if (page.trackpad) Glyph.TRACKPAD else Glyph.TOUCH, control, onClick = page::toggleMode)
        2 -> DockAction("Keyboard", "Keyboard", Glyph.KEYBOARD, control,
            typing = page.keyboardOpen, onClick = page::toggleKeyboard)
        3 -> DockAction(page.zoom, "Zoom mode. " + page.zoom, if (page.zoom == "Fit") Glyph.FIT else Glyph.ZOOM,
            onClick = page::cycleZoom)
        4 -> DockAction("Rotate", if (page.landscape) "Rotate to portrait" else "Rotate to landscape",
            Glyph.ROTATE, onClick = page::rotate)
        5 -> DockAction("More", "More controls", Glyph.MORE) { page.openMenu(SessionMenu.MORE) }
    }
}

@Composable
private fun RowScope.DockAction(
    title: String, name: String, glyph: Glyph?, enabled: Boolean = true, controlling: Boolean = false,
    typing: Boolean = false, onClick: () -> Unit,
) {
    val background = when {
        controlling -> SessionColors.control
        typing -> SessionColors.active
        else -> Color.Transparent
    }
    val ink = when {
        controlling -> SessionColors.onControl
        !enabled -> SessionColors.secondary
        else -> Color.White
    }
    Column(Modifier.weight(1f).heightIn(min = 56.dp).clip(RoundedCornerShape(26.dp)).background(background)
        .clickable(enabled = enabled, role = Role.Button, onClick = onClick)
        .semantics {
            contentDescription = name
            if (controlling || typing) selected = true
        }.padding(vertical = 6.dp),
        horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(3.dp, Alignment.CenterVertically)) {
        CompositionLocalProvider(LocalContentColor provides ink) {
            if (glyph == null) Icon(Icons.Default.Lock, null, Modifier.size(22.dp))
            else StudioIcon(glyph, Modifier.size(22.dp))
            Text(title, style = keyLabel)
        }
    }
}

// Fade only a continuing strip. Keep pinned actions and the end of the
// list fully opaque, including with a right-to-left keyboard layout.
@Composable
private fun ScrollKeys(
    modifier: Modifier = Modifier,
    spacing: Dp = 0.dp,
    content: @Composable RowScope.() -> Unit,
) {
    val scroll = rememberScrollState()
    Box(modifier.drawWithContent {
        drawContent()
        if (scroll.canScrollForward) {
            val end = if (layoutDirection == LayoutDirection.Rtl) 0f else size.width
            val start = end + (if (end == 0f) 1 else -1) * 22.dp.toPx()
            drawRect(Brush.horizontalGradient(listOf(Color.Transparent, SessionColors.glass), start, end))
        }
    }) {
        Row(Modifier.horizontalScroll(scroll), horizontalArrangement = Arrangement.spacedBy(spacing), content = content)
    }
}

@Composable
private fun DeveloperKeys(page: SessionScreen) {
    val keyNames = if (page.windows) windowsModifiers else modifiers
    Surface(shape = RoundedCornerShape(20.dp), color = SessionColors.glass, contentColor = Color.White, border = hairline) {
        Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.padding(4.dp)) {
            ScrollKeys(Modifier.weight(1f).padding(end = 6.dp)) {
                for ((name, usage) in keyNames) {
                    val held = usage in page.held
                    Key(name, if (held) "$name held. Activate to release" else "Hold $name",
                        highlighted = held) { page.toggleKey(usage) }
                }
                for ((name, usage) in specialKeys) Key(name, keyName(name)) { page.tapKey(usage) }
                for (macro in page.macros) Key(macro.label, "Run " + macro.label) { page.runMacro(macro) }
            }
            val held = keyNames.filterValues { it in page.held }.keys.joinToString(", ")
            if (page.held.isEmpty()) Key("Edit", "Edit macros", action = page::editMacros)
            else Key("Clear", "Release held keys, $held", highlighted = true, action = page::editMacros)
            ChromeButton({ page.expand(false) }) { Icon(Icons.Default.Close, "Hide developer keys") }
        }
    }
}

/** An in-window popover avoids giving a second Android window IME focus.
 * The stage ignores input until the menu closes, including outside taps. */
@Composable
private fun BoxScope.SessionMenuPanel(page: SessionScreen, menu: SessionMenu, twoColumns: Boolean) {
    val title = when (menu) {
        SessionMenu.MORE -> "More"
        SessionMenu.DISPLAY -> "Display"
        SessionMenu.QUALITY -> "Quality"
        SessionMenu.CLIPBOARD -> "Clipboard"
        SessionMenu.GESTURES -> "Trackpad Gestures"
    }
    Box(Modifier.matchParentSize().background(Color.Black.copy(alpha = .24f))
        .clickable(indication = null, interactionSource = remember { MutableInteractionSource() }) { page.openMenu(null) }
        .clearAndSetSemantics { })
    Surface(Modifier.align(Alignment.BottomEnd).padding(8.dp)
        .widthIn(max = when { twoColumns -> 680.dp; menu == SessionMenu.GESTURES -> 480.dp; else -> 368.dp }).fillMaxWidth()
        .semantics { paneTitle = title },
        shape = RoundedCornerShape(26.dp), color = SessionColors.glass, contentColor = Color.White, border = hairline) {
        Column(Modifier.padding(horizontal = 12.dp, vertical = 8.dp)) {
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                if (menu != SessionMenu.MORE) ChromeButton({ page.openMenu(SessionMenu.MORE) }) {
                    Icon(Icons.AutoMirrored.Filled.KeyboardArrowLeft, "Back to More")
                }
                Text(title, Modifier.weight(1f).padding(horizontal = 8.dp).semantics { heading() },
                    style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.SemiBold)
                ChromeButton({ page.openMenu(null) }) { Icon(Icons.Default.Close, "Close menu") }
            }
            key(menu) {
                Column(Modifier.weight(1f, fill = false).verticalScroll(rememberScrollState())) {
                    when (menu) {
                        SessionMenu.MORE -> if (twoColumns) {
                            Row(horizontalArrangement = Arrangement.spacedBy(16.dp)) {
                                Column(Modifier.weight(1f)) { MediaControls(page) }
                                Column(Modifier.weight(1f)) { SessionTools(page) }
                            }
                        } else {
                            MediaControls(page)
                            SessionTools(page)
                        }
                        SessionMenu.DISPLAY -> Displays(page)
                        SessionMenu.QUALITY -> Quality(page)
                        SessionMenu.GESTURES -> Box(Modifier.padding(horizontal = 8.dp)) {
                            TrackpadPanel(page.trackpadHost, page.preferences, true,
                                if (page.approved) page::overview else null, page::changePreferences)
                        }
                        SessionMenu.CLIPBOARD -> {
                            Text(if (page.approved) {
                                "Touch and hold in the draft to paste text from this device. Review it, then tap Send to type it on the host."
                            } else "Ask the host owner to allow Control to type pasted text.",
                                Modifier.padding(10.dp), color = SessionColors.secondary)
                            MenuAction("Type / Dictate", Glyph.KEYBOARD, enabled = page.approved, action = page::openDraft)
                        }
                    }
                }
            }
            if (menu == SessionMenu.MORE) {
                HorizontalDivider(color = SessionColors.edge)
                MenuAction("Disconnect", Glyph.DISCONNECT, destructive = true, action = page.disconnect)
            }
        }
    }
}

@Composable
private fun MediaControls(page: SessionScreen) {
    val active = page.inventory.firstOrNull { it.isActive }
    val preset = page.quality?.let { page.presets[it.preset.toInt() - 1] }
    MenuAction("Display", Glyph.MAC, active?.label?.substringBefore(" (") ?: "On Host",
        name = active?.let { "Switch display. ${it.label} active" } ?: "Display. Selected on Host",
        enabled = page.inventory.isNotEmpty()) { page.openMenu(SessionMenu.DISPLAY) }
    MenuAction("Quality", Glyph.QUALITY, preset ?: "Auto", name = "Video quality. " + (preset ?: "Auto"),
        enabled = preset != null) { page.openMenu(SessionMenu.QUALITY) }
    MenuAction("Audio", Glyph.AUDIO, page.sound.removePrefix("Audio ").replaceFirstChar { it.uppercase() },
        name = "Sound controls. " + page.sound) { page.openMenu(null); page.audio() }
    if (page.rotationLocked) MenuAction("Auto Rotate", Glyph.ROTATE) { page.openMenu(null); page.unlockRotation() }
}

@Composable
private fun SessionTools(page: SessionScreen) {
    MenuAction("Gestures", Glyph.TRACKPAD) { page.openMenu(SessionMenu.GESTURES) }
    MenuAction("Clipboard", Glyph.CLIPBOARD) { page.openMenu(SessionMenu.CLIPBOARD) }
    MenuAction("Stats", Glyph.STATS) { page.openMenu(null); page.toggleHud() }
    HorizontalDivider(color = SessionColors.edge)
    MenuAction("Report", Glyph.REPORT, action = page::showReport)
    if (page.approved) MenuAction(if (page.expanded) "Hide developer keys" else "Developer keys", Glyph.KEYS) {
        page.openMenu(null)
        page.expand(!page.expanded)
    }
}

@Composable
private fun MenuAction(title: String, icon: Glyph, value: String? = null, name: String = title,
                       enabled: Boolean = true, destructive: Boolean = false, action: () -> Unit) {
    val ink = when {
        destructive -> SessionColors.stop
        enabled -> Color.White
        else -> SessionColors.secondary
    }
    Row(Modifier.fillMaxWidth().heightIn(min = 52.dp).clip(RoundedCornerShape(14.dp))
        .clickable(enabled = enabled, role = Role.Button, onClick = action)
        .semantics { contentDescription = name }.padding(horizontal = 10.dp, vertical = 8.dp),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
        CompositionLocalProvider(LocalContentColor provides ink) { StudioIcon(icon, Modifier.size(22.dp)) }
        val stacked = LocalDensity.current.fontScale > 1.3f
        Column(Modifier.weight(1f)) {
            Text(title, style = MaterialTheme.typography.bodyLarge, color = ink)
            if (stacked && value != null) Text(value, style = MaterialTheme.typography.bodyMedium, color = SessionColors.secondary)
        }
        if (!stacked && value != null) Text(value, Modifier.widthIn(max = 144.dp),
            style = MaterialTheme.typography.bodyMedium, color = SessionColors.secondary)
    }
}

@Composable
private fun Displays(page: SessionScreen) {
    for (item in page.inventory) {
        DropdownMenuItem(text = { Text("${item.label} · ${item.pixelWidth} × ${item.pixelHeight}") },
            onClick = { page.chooseDisplay(item) }, modifier = Modifier.semantics { selected = item.isActive },
            trailingIcon = { if (item.isActive) Icon(Icons.Default.Check, null) })
    }
}

@Composable
private fun Quality(page: SessionScreen) {
    val selectedPreset = page.quality?.preset?.toInt() ?: return
    page.presets.forEachIndexed { index, name ->
        val active = selectedPreset == index + 1
        val enabled = index != 0 || page.canSharpen
        DropdownMenuItem(text = { Text(name, color = if (enabled) Color.White else SessionColors.secondary) }, enabled = enabled,
            onClick = { page.chooseQuality(index + 1) }, modifier = Modifier.semantics { selected = active },
            trailingIcon = { if (active) Icon(Icons.Default.Check, null) })
    }
}

/** Same settings from the home form and the in-session sheet. The latter
 * lives above the stage, so opening it can't resize the decoder surface. */
@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun TrackpadPanel(host: HostPlatform?, value: TrackpadPreferences, guide: Boolean,
                           overview: ((PadShortcut) -> Unit)? = null,
                           onChange: (TrackpadPreferences) -> Unit) {
    val platform = host ?: HostPlatform.UNKNOWN
    val palette = MaterialTheme.colorScheme
    val style = MaterialTheme.typography
    val tablet = androidx.compose.ui.platform.LocalConfiguration.current.smallestScreenWidthDp >= 600
    Column(Modifier.fillMaxWidth().padding(vertical = 8.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        if (guide) {
            if (host == null) {
                Text("This host uses basic controls. Slide to move, tap to click, tap with two fingers to right-click and pinch to zoom this screen. Update the host for more gestures.",
                    color = palette.onSurfaceVariant)
            } else {
                Text(host.title, style = style.titleMedium, modifier = Modifier.semantics { heading() })
                value.guide(host).forEachIndexed { index, instruction ->
                    Column(Modifier.fillMaxWidth().semantics(mergeDescendants = true) {},
                        verticalArrangement = Arrangement.spacedBy(4.dp)) {
                        val title = if (index == 0) "1 finger" else "${index + 1} fingers"
                        Text(title, color = palette.primary, style = style.titleMedium)
                        Text(instruction, style = style.bodyLarge, color = palette.onSurfaceVariant)
                    }
                }
                Text("Some phones use three-finger swipes for screenshots or split screen. Try swiping down with four fingers instead.",
                    style = style.bodyMedium, color = palette.onSurfaceVariant)
                if (overview != null) {
                    FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        OutlinedButton({ overview(PadShortcut.ALL_WINDOWS) }, Modifier.heightIn(min = 48.dp)) {
                            Text(host.swipeUp)
                        }
                        OutlinedButton({ overview(PadShortcut.EXPOSE) }, Modifier.heightIn(min = 48.dp)) {
                            Text(host.swipeDown)
                        }
                    }
                }
                Text("If four fingers are reserved, hold three for half a second. Swipe sideways for desktops or lift for notifications. Spread three fingers to show the desktop.",
                    style = style.bodyMedium, color = palette.onSurfaceVariant)
            }
            HorizontalDivider()
        }
        Row(Modifier.fillMaxWidth().heightIn(min = 48.dp)
            .toggleable(value.natural, role = Role.Switch, onValueChange = { onChange(value.copy(natural = it)) }),
            verticalAlignment = Alignment.CenterVertically) {
            Text("Natural Scrolling", Modifier.weight(1f).padding(end = 8.dp))
            Switch(value.natural, onCheckedChange = null)
        }
        PadChoice("2-Finger Pinch", value.localPinch, listOf(false, true),
            { if (!it) "Zoom Remote App" else if (tablet) "Zoom Tablet Screen" else "Zoom Phone Screen" }) {
            onChange(value.copy(localPinch = it))
        }
        PadChoice("3-Finger Tap", value.tap, local.nearview.core.PadTap.entries, { it.title }) {
            onChange(value.copy(tap = it))
        }
        PadChoice("3-Finger Swipe Left/Right", value.swipe, SwipeChoice.entries, {
            when {
                it == SwipeChoice.AUTO -> "Automatic · " + TrackpadPreferences().horizontal(platform)
                it == SwipeChoice.SPACES && platform != HostPlatform.MACOS -> "Switch Desktops"
                else -> it.title
            }
        }) { onChange(value.copy(swipe = it)) }
        HorizontalDivider()
        Row(verticalAlignment = Alignment.CenterVertically) {
            Text("Trackpad Speed", Modifier.weight(1f))
            Text("${(value.speed * 100).roundToInt()}%", color = palette.onSurfaceVariant)
        }
        Slider(value.speed, { onChange(value.copy(speed = it)) },
            modifier = Modifier.fillMaxWidth().semantics { contentDescription = "Trackpad Speed" },
            valueRange = 0.5f..2f, steps = 14)
    }
}

@Composable
private fun <T> PadChoice(title: String, current: T, choices: List<T>, name: (T) -> String, choose: (T) -> Unit) {
    var open by remember { mutableStateOf(false) }
    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Text(title)
        Box {
            OutlinedButton({ open = true }, Modifier.fillMaxWidth().heightIn(min = 48.dp)
                .semantics { contentDescription = title; stateDescription = name(current) },
                shape = RoundedCornerShape(14.dp), contentPadding = PaddingValues(12.dp)) {
                Text(name(current), Modifier.weight(1f))
                Icon(Icons.Default.ArrowDropDown, null)
            }
            DropdownMenu(expanded = open, onDismissRequest = { open = false }) {
                choices.forEach { option ->
                    DropdownMenuItem(text = { Text(name(option)) },
                        modifier = Modifier.semantics { this.selected = current == option },
                        trailingIcon = { if (current == option) Icon(Icons.Default.Check, null) },
                        onClick = { open = false; choose(option) })
                }
            }
        }
    }
}

private val windowsModifiers = linkedMapOf("Win" to 227, "Alt" to 226, "Ctrl" to 224, "Shift" to 225)
private val windowsStickyNames = windowsModifiers.map { (name, code) -> Triple(name, name, code) }
private val stickyNames = listOf(Triple("⌘", "Command", 227), Triple("⌥", "Option", 226),
    Triple("⌃", "Control", 224), Triple("⇧", "Shift", 225))
private val keys = listOf("Esc" to 41, "Tab" to 43, "←" to 80, "↑" to 82, "↓" to 81, "→" to 79, "Del" to 76)
private val functions = (1..12).map { "F$it" to 57 + it } +
    listOf("Home" to 74, "End" to 77, "PgUp" to 75, "PgDn" to 78)
private fun keyName(symbol: String) = when (symbol) {
    "Esc" -> "Escape"
    "←" -> "Left arrow"
    "↑" -> "Up arrow"
    "↓" -> "Down arrow"
    "→" -> "Right arrow"
    "Del" -> "Forward delete"
    "PgUp" -> "Page up"
    "PgDn" -> "Page down"
    else -> symbol
}


@Composable
private fun KeyboardDock(page: SessionScreen, compact: Boolean, modifier: Modifier) {
    var fn by remember { mutableStateOf(false) }
    Surface(modifier.fillMaxWidth(), shape = RoundedCornerShape(topStart = 18.dp, topEnd = 18.dp),
        color = SessionColors.glass, contentColor = Color.White, border = hairline) {
        Column(Modifier.padding(horizontal = 2.dp)) {
            if (page.keyboard == KeyboardMode.COMPOSE) Draft(page, compact)
            else {
                AndroidView(factory = { page.liveEditor().apply { show() } }, modifier = Modifier.size(1.dp))
                if (page.composing.isNotEmpty()) {
                    Text(page.composing, Modifier.weight(1f, fill = false).padding(horizontal = 10.dp), maxLines = 1)
                }
                if (fn || page.shortcuts.isNotEmpty()) {
                    ScrollKeys(Modifier.padding(vertical = 2.dp), spacing = 4.dp) {
                        if (fn) RemoteKeys(page, functions)
                        else page.shortcuts.forEach { action ->
                            val spoken = if (action.name.startsWith("^")) "Control " + action.name.last() else action.name
                            Key(action.name, spoken, filled = true) { page.shortcut(action) }
                        }
                    }
                }
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    val large = LocalDensity.current.fontScale > 1.35f
                    TextButton(page::compose, Modifier.heightIn(min = 48.dp)
                        .semantics { contentDescription = "Type / Dictate" },
                        contentPadding = PaddingValues(horizontal = 8.dp, vertical = 4.dp)) {
                        if (!large) {
                            Icon(Icons.Default.Create, null, Modifier.size(18.dp))
                            Spacer(Modifier.width(6.dp))
                        }
                        Text("Type / Dictate", style = MaterialTheme.typography.labelMedium)
                    }
                    KeyStrip(Modifier.weight(1f)) { cell ->
                        for ((symbol, name, usage) in if (page.windows) windowsStickyNames else stickyNames) {
                            val state = when (page.sticky[usage]) {
                                true -> "locked. Tap to release"
                                false -> "latched for one key. Tap again to lock"
                                else -> "tap once for next key or twice to lock"
                            }
                            Key(symbol, "$name, $state", highlighted = usage in page.sticky,
                                locked = page.sticky[usage] == true, minWidth = cell) {
                                fn = false
                                page.latch(usage, SystemClock.uptimeMillis())
                            }
                        }
                        if (compact) NavigationKeys(page, cell, fn) { fn = !fn }
                    }
                    DismissKeyboard(page)
                }
                if (!compact) {
                    HorizontalDivider(color = SessionColors.edge)
                    KeyStrip(Modifier.fillMaxWidth()) { cell ->
                        NavigationKeys(page, cell, fn) { fn = !fn }
                    }
                }
            }
        }
    }
}

@Composable
private fun KeyStrip(modifier: Modifier, keys: @Composable (Dp) -> Unit) {
    BoxWithConstraints(modifier) {
        val min = (48 + 22 * (LocalDensity.current.fontScale - 1f)).dp.coerceAtLeast(48.dp)
        val cell = (maxWidth / (maxWidth / min).toInt().coerceAtLeast(1)).coerceAtLeast(min)
        Row(Modifier.horizontalScroll(rememberScrollState())) { keys(cell) }
    }
}

@Composable
private fun NavigationKeys(page: SessionScreen, cell: Dp, fn: Boolean, toggle: () -> Unit) {
    Key("Fn", "Function keys", highlighted = fn, minWidth = cell, action = toggle)
    RemoteKeys(page, keys, cell)
}
@Composable
private fun ColumnScope.Draft(page: SessionScreen, compact: Boolean) {
    val focus = remember { FocusRequester() }
    val keyboard = LocalSoftwareKeyboardController.current
    val draft = page.draft
    val valid = remember(draft) { validDraft(draft) }
    val warning = when {
        draft.isNotEmpty() && !valid -> "Check for control characters or shorten your draft."
        draft.any { it == '\r' || it == '\n' || it == '\t' } -> "Line breaks press Return. Tabs press Tab."
        else -> null
    }
    if (warning != null) {
        Text(warning, Modifier.weight(1f, fill = false).verticalScroll(rememberScrollState())
            .padding(horizontal = 12.dp, vertical = 4.dp).semantics { liveRegion = LiveRegionMode.Polite },
            style = MaterialTheme.typography.labelMedium, color = SessionColors.control)
    }
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
        ChromeButton(page::compose, Modifier.semantics { contentDescription = "Live typing" }) { StudioIcon(Glyph.KEYBOARD) }
        TextField(value = draft, onValueChange = page::changeDraft,
            modifier = Modifier.weight(1f).focusRequester(focus).semantics { contentDescription = "Type / Dictate" },
            placeholder = { Text("Type / Dictate", maxLines = 1) },
            maxLines = if (compact) 1 else 3,
            colors = TextFieldDefaults.colors(focusedContainerColor = SessionColors.key,
                unfocusedContainerColor = SessionColors.key, focusedTextColor = Color.White,
                unfocusedTextColor = Color.White, focusedPlaceholderColor = Color(0xFFC4D5EF)),
            keyboardOptions = KeyboardOptions(autoCorrectEnabled = true, capitalization = KeyboardCapitalization.Sentences))
        Spacer(Modifier.width(6.dp))
        Key("Send", filled = true, enabled = valid, action = page::sendDraft)
        DismissKeyboard(page)
    }
    LaunchedEffect(Unit) {
        focus.requestFocus()
        keyboard?.show()
    }
}

@Composable
private fun DismissKeyboard(page: SessionScreen) {
    ChromeButton(page::release) {
        Icon(Icons.Default.KeyboardArrowDown, "Dismiss keyboard", tint = SessionColors.action)
    }
}

@Composable
private fun RemoteKeys(page: SessionScreen, values: List<Pair<String, Int>>, cell: Dp = 48.dp) {
    for ((symbol, usage) in values) {
        Key(symbol, keyName(symbol), repeat = true, minWidth = cell) { page.softKey(usage) }
    }
}

@Composable
private fun Key(
    title: String, name: String = title, highlighted: Boolean = false, locked: Boolean = false,
    filled: Boolean = false, enabled: Boolean = true, repeat: Boolean = false, minWidth: Dp = 48.dp,
    action: () -> Unit,
) {
    val bg = when {
        highlighted -> SessionColors.active
        filled -> SessionColors.key
        else -> Color.Transparent
    }
    val symbol = when (title) {
        "⌘" -> Glyph.COMMAND
        "⌥" -> Glyph.OPTION
        "⌃" -> Glyph.CONTROL_KEY
        "⇧" -> Glyph.SHIFT
        "←" -> Glyph.LEFT
        "↑" -> Glyph.UP
        "↓" -> Glyph.DOWN
        "→" -> Glyph.RIGHT
        else -> null
    }
    val fg = if (highlighted || filled) Color.White else SessionColors.action
    val source = remember { MutableInteractionSource() }
    var repeated by remember { mutableStateOf(false) }
    val current by rememberUpdatedState(action)
    if (repeat) LaunchedEffect(source, name) {
        source.interactions.collectLatest { event ->
            if (event is PressInteraction.Cancel) repeated = false
            if (event is PressInteraction.Press) {
                repeated = false
                delay(420)
                while (true) {
                    repeated = true
                    current()
                    delay(72)
                }
            }
        }
    }
    TextButton(onClick = {
        if (!repeated) action()
        repeated = false
    }, enabled = enabled, interactionSource = source,
        modifier = Modifier.sizeIn(minWidth = minWidth, minHeight = 48.dp).semantics {
            contentDescription = name
            if (highlighted) selected = true
        },
        shape = RoundedCornerShape(20.dp),
        colors = ButtonDefaults.textButtonColors(containerColor = bg, contentColor = fg,
            disabledContentColor = Color(0xFFB4C2D8)),
        contentPadding = PaddingValues(horizontal = if (symbol != null) 4.dp else 10.dp, vertical = 4.dp)) {
        if (title == "Send") {
            Icon(Icons.AutoMirrored.Filled.Send, null, Modifier.size(16.dp))
            Spacer(Modifier.width(4.dp))
        }
        if (symbol == null) {
            Text(title, fontWeight = FontWeight.Medium,
                style = MaterialTheme.typography.labelLarge,
                textDecoration = if (highlighted) TextDecoration.Underline else TextDecoration.None)
        } else {
            val size = 22.dp * LocalDensity.current.fontScale.coerceIn(1f, 1.35f)
            StudioIcon(symbol, Modifier.size(size))
        }
        if (locked) Icon(Icons.Default.Lock, null, Modifier.size(14.dp))
    }
}
