package local.nearview.viewer

import android.os.SystemClock
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.PressInteraction
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.rotate
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.collectLatest

/** Single dark palette over unpredictable video, independent of the system
 * appearance. Text and icons have opaque foregrounds even when disabled. */
internal object SessionColors {
    val glass = Color(0xF0141A24)
    val key = Color(0xFF293447)
    val action = Color(0xFFA1C5FF)
    val warning = Color(0xFFFFCB79)
    val stop = Color(0xFFFFADAA)
    val active = Color(0xFF1257C9)
    val healthy = Color(0xFF73DFAD)
    val theme = darkColorScheme(primary = action, onPrimary = Color.Black, primaryContainer = active,
        onPrimaryContainer = Color.White, surface = Color(0xFF141A24), onSurface = Color.White,
        onSurfaceVariant = Color.White, surfaceVariant = key, error = stop)
}

@Composable
internal fun SessionChrome(page: SessionScreen) {
    MaterialTheme(colorScheme = SessionColors.theme) {
        val density = LocalDensity.current
        val ime = maxOf(WindowInsets.ime.getBottom(density), page.numericIme)
        val bottom = with(density) { maxOf(ime, page.bottomBar).toDp() }
        BoxWithConstraints(Modifier.fillMaxSize().padding(bottom = bottom)) {
            val compact = maxHeight < 182.dp || density.fontScale >= 1.6f && maxHeight < 224.dp
            var dockHeight by remember { mutableIntStateOf(0) }
            val stacked = page.approved && (maxWidth < 384.dp ||
                density.fontScale > 1.08f && maxWidth < 510.dp)
            val aboveDock = maxHeight - with(density) { dockHeight.toDp() }
            val hudSpace = if (page.keyboardOpen) aboveDock - 78.dp
                else maxHeight - 150.dp - (if (page.expanded) 60.dp else 0.dp) - (if (stacked) 48.dp else 0.dp)
            val fitsStatus = !page.keyboardOpen || aboveDock >= (if (compact) 56.dp else 72.dp)
            if ((!page.collapsed || !page.connected) && fitsStatus) {
                Column(Modifier.align(Alignment.TopCenter).padding(horizontal = 8.dp, vertical = if (compact) 0.dp else 8.dp)) {
                    Status(page, compact, hudSpace >= 80.dp)
                    if (page.hud && hudSpace >= 80.dp) {
                        SessionDetails(page, Modifier.heightIn(max = hudSpace))
                    }
                }
            }
            when {
                !page.connected -> Unit
                page.keyboardOpen -> key(page.keyboardToken) {
                    LaunchedEffect(ime, dockHeight) {
                        if (dockHeight > 0) page.keyboardInsets(ime, dockHeight)
                    }
                    KeyboardDock(page, compact, Modifier.align(Alignment.BottomCenter)
                        .onSizeChanged { dockHeight = it.height })
                }
                page.collapsed -> Surface(Modifier.align(Alignment.BottomEnd).padding(8.dp),
                    color = SessionColors.glass, shape = CircleShape) {
                    ChromeButton(page::collapse) { Icon(Icons.Default.KeyboardArrowUp, "Show controls") }
                }
                else -> Toolbar(page, Modifier.align(Alignment.BottomCenter).padding(8.dp),
                    wide = maxWidth >= 710.dp && density.fontScale <= 1.2f,
                    stacked = stacked)
            }
        }
    }
}

@Composable
private fun ChromeButton(
    action: () -> Unit,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    content: @Composable () -> Unit,
) {
    IconButton(action, modifier.size(48.dp), enabled,
        colors = IconButtonDefaults.iconButtonColors(contentColor = SessionColors.action,
            disabledContentColor = SessionColors.warning), content = content)
}

@Composable
private fun Status(page: SessionScreen, compact: Boolean, canShowDetails: Boolean) {
    val locked = !page.authorized
    val name = if (page.approved) "Interactive" else "View Only"
    val role = if (locked) "View Only. Approve on Mac" else name
    val dot = when {
        !page.connected || page.highDelay -> SessionColors.warning
        else -> SessionColors.healthy
    }
    val label = when {
        !page.connected -> page.route
        page.hud -> "Hide session details"
        else -> "Show session details"
    }
    Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.fillMaxWidth(),
        horizontalArrangement = Arrangement.SpaceBetween) {
        Surface(Modifier.weight(1f, false), shape = RoundedCornerShape(28.dp), color = SessionColors.glass) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                ChromeButton(page::toggleHud, enabled = page.connected && canShowDetails, modifier = Modifier.semantics {
                    contentDescription = label
                    stateDescription = page.routeDescription
                }) {
                    Box(Modifier.size(10.dp).background(dot, CircleShape))
                }
                val color = when {
                    page.approved -> SessionColors.active
                    else -> SessionColors.key
                }
                val foreground = if (locked) SessionColors.warning else Color.White
                Button(page::toggleInput,
                    Modifier.padding(end = 4.dp).heightIn(min = 48.dp).semantics {
                        contentDescription = role
                        liveRegion = LiveRegionMode.Polite
                    },
                    enabled = page.canToggle,
                    colors = ButtonDefaults.buttonColors(containerColor = color, contentColor = foreground,
                        disabledContainerColor = color, disabledContentColor = foreground),
                    contentPadding = PaddingValues(horizontal = 12.dp, vertical = 4.dp)) {
                    if (locked && !compact && LocalDensity.current.fontScale < 1.6f) {
                        Icon(Icons.Default.Lock, null, Modifier.size(16.dp))
                        Spacer(Modifier.width(6.dp))
                    }
                    Text(name)
                }
            }
        }
        Spacer(Modifier.width(6.dp))
        Surface(shape = CircleShape, color = SessionColors.glass) {
            ChromeButton(page.disconnect) { Icon(Icons.Default.Close, "Disconnect", tint = SessionColors.stop) }
        }
    }
}

@Composable
private fun SessionDetails(page: SessionScreen, modifier: Modifier) {
    Surface(modifier.padding(top = 6.dp).widthIn(max = 380.dp), shape = RoundedCornerShape(18.dp),
        color = SessionColors.glass) {
        Column(Modifier.verticalScroll(rememberScrollState()).padding(horizontal = 14.dp, vertical = 8.dp),
            verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Text(page.route, color = if (page.highDelay) SessionColors.warning else SessionColors.healthy,
                style = MaterialTheme.typography.titleSmall, modifier = Modifier.semantics {
                    contentDescription = page.routeDescription
                })
            if (!page.approved) Text(if (page.authorized) "Control paused" else "Approve on Mac",
                color = SessionColors.warning, style = MaterialTheme.typography.labelLarge)
            if (page.telemetry.isNotEmpty()) Text(page.telemetry, style = MaterialTheme.typography.bodySmall)
            Row(Modifier.horizontalScroll(rememberScrollState())) {
                Key("Session Report", action = page::showReport)
                Key(page.sound, name = "Sound controls. " + page.sound, action = page::audio)
                if (page.rotationLocked) Key("Use device rotation", action = page::unlockRotation)
            }
        }
    }
}

@Composable
private fun Toolbar(page: SessionScreen, modifier: Modifier, wide: Boolean, stacked: Boolean) {
    Column(modifier.widthIn(max = 780.dp), horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(4.dp)) {
        if (page.expanded && page.approved) {
            Surface(shape = RoundedCornerShape(20.dp), color = SessionColors.glass) {
                Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.padding(4.dp)) {
                    Row(Modifier.weight(1f).horizontalScroll(rememberScrollState())) {
                        for ((name, usage) in modifiers) {
                            val held = usage in page.held
                            Key(name, if (held) "$name held. Activate to release" else "Hold $name",
                                highlighted = held) { page.toggleKey(usage) }
                        }
                        for ((name, usage) in specialKeys) Key(name, keyName(name)) { page.tapKey(usage) }
                        for (macro in page.macros) Key(macro.label, "Run " + macro.label) { page.runMacro(macro) }
                    }
                    val held = modifiers.filterValues { it in page.held }.keys.joinToString(", ")
                    if (page.held.isEmpty()) Key("Edit", "Edit macros", action = page::editMacros)
                    else Key("Clear", "Release held keys, $held", highlighted = true, action = page::editMacros)
                    if (!wide) ChromeButton({ page.expand(false) }) {
                        Icon(Icons.Default.Close, "Hide developer keys")
                    }
                }
            }
        }
        Surface(shape = RoundedCornerShape(28.dp), color = SessionColors.glass) {
            Column(Modifier.padding(4.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                if (stacked) Row(Modifier.horizontalScroll(rememberScrollState())) {
                    Zoom(page)
                    InputMode(page)
                }
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.Center) {
                    if (page.approved) {
                        ChromeButton(page::openKeyboard, Modifier.semantics { contentDescription = "Keyboard" }) {
                            KeyboardIcon()
                        }
                    }
                    if (!stacked) Zoom(page)
                    ChromeButton(page::rotate, Modifier.semantics {
                        contentDescription = if (page.landscape) "Rotate to portrait" else "Rotate to landscape"
                    }) { RotateIcon() }
                    if (!stacked && page.approved) InputMode(page)
                    if (wide) {
                        Row(Modifier.weight(1f, fill = false).horizontalScroll(rememberScrollState()),
                            verticalAlignment = Alignment.CenterVertically) {
                            val active = page.inventory.firstOrNull { it.isActive }
                            if (active != null && page.inventory.size > 1) Box {
                                Key(active.label.substringBefore(" ("), "Switch display. ${active.label} active") {
                                    page.openMenu(SessionMenu.DISPLAY)
                                }
                                DropdownMenu(page.menu == SessionMenu.DISPLAY, { page.openMenu(null) }) {
                                    Displays(page)
                                }
                            }
                            page.quality?.let { quality ->
                                Box {
                                    Key("Quality", "Video quality. " + page.presets[quality.preset.toInt() - 1]) {
                                        page.openMenu(SessionMenu.QUALITY)
                                    }
                                    DropdownMenu(page.menu == SessionMenu.QUALITY, { page.openMenu(null) }) {
                                        Quality(page)
                                    }
                                }
                            }
                            Key(page.sound, name = "Sound controls. " + page.sound, filled = true, action = page::audio)
                            if (page.approved) Key(if (page.expanded) "Hide" else "Dev",
                                if (page.expanded) "Hide developer keys" else "Show developer keys") { page.expand(!page.expanded) }
                            if (page.rotationLocked) Key("Auto", "Use device rotation", action = page::unlockRotation)
                        }
                    } else MoreControls(page)
                    ChromeButton(page::collapse) { Icon(Icons.Default.KeyboardArrowDown, "Hide controls") }
                }
            }
        }
    }
}

@Composable
private fun Zoom(page: SessionScreen) {
    Key(page.zoom, "Zoom mode. " + page.zoom, filled = true, action = page::cycleZoom)
}

@Composable
private fun InputMode(page: SessionScreen) {
    val title = if (page.trackpad) "Trackpad" else "Touch"
    Key(title, if (page.trackpad) "Trackpad. Switch to Touch" else "Touch. Switch to Trackpad",
        action = page::toggleMode)
}

@Composable
private fun MoreControls(page: SessionScreen) {
    Box {
        ChromeButton({ page.openMenu(SessionMenu.MORE) }) { Icon(Icons.Default.MoreVert, "More controls") }
        DropdownMenu(page.menu != null, { page.openMenu(null) }) {
            when (page.menu) {
                SessionMenu.DISPLAY -> Displays(page)
                SessionMenu.QUALITY -> Quality(page)
                else -> {
                    val active = page.inventory.firstOrNull { it.isActive }
                    if (active != null && page.inventory.size > 1) {
                        DropdownMenuItem(text = { Text(active.label.substringBefore(" (")) },
                            modifier = Modifier.semantics { contentDescription = "Switch display. ${active.label} active" },
                            onClick = { page.openMenu(SessionMenu.DISPLAY) })
                    }
                    page.quality?.let { quality ->
                        DropdownMenuItem(text = { Text("Quality") },
                            modifier = Modifier.semantics {
                                contentDescription = "Video quality. " + page.presets[quality.preset.toInt() - 1]
                            }, onClick = { page.openMenu(SessionMenu.QUALITY) })
                    }
                    DropdownMenuItem(text = { Text(page.sound) },
                        modifier = Modifier.semantics { contentDescription = "Sound controls. " + page.sound },
                        onClick = { page.openMenu(null); page.audio() })
                    if (page.approved) DropdownMenuItem(text = { Text(if (page.expanded) "Hide developer keys" else "Developer keys") },
                        onClick = { page.openMenu(null); page.expand(!page.expanded) })
                    if (page.rotationLocked) DropdownMenuItem(text = { Text("Use device rotation") },
                        onClick = { page.openMenu(null); page.unlockRotation() })
                    DropdownMenuItem(text = { Text("Session Report") }, onClick = page::showReport)
                }
            }
        }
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
        DropdownMenuItem(text = { Text(name) }, enabled = index != 0 || page.canSharpen,
            onClick = { page.chooseQuality(index + 1) }, modifier = Modifier.semantics { selected = active },
            trailingIcon = { if (active) Icon(Icons.Default.Check, null) })
    }
    DropdownMenuItem(text = { Text("Session Report") }, onClick = page::showReport)
}

@Composable
private fun RotateIcon() {
    Canvas(Modifier.size(24.dp)) {
        val color = SessionColors.action
        val line = 1.8.dp.toPx()
        fun point(x: Float, y: Float) = Offset(x * size.width / 24, y * size.height / 24)
        rotate(-42f) {
            drawRoundRect(color, point(7f, 3f), androidx.compose.ui.geometry.Size(10.dp.toPx(), 18.dp.toPx()),
                CornerRadius(2.dp.toPx()), style = Stroke(line))
            drawLine(color, point(11f, 18f), point(13f, 18f), line, StrokeCap.Round)
        }
        for (angle in listOf(0f, 180f)) rotate(angle) {
            drawArc(color, -86f, 76f, false, point(2f, 2f),
                androidx.compose.ui.geometry.Size(20.dp.toPx(), 20.dp.toPx()), style = Stroke(line))
            drawLine(color, point(18.5f, 8f), point(22f, 10.5f), line, StrokeCap.Round)
            drawLine(color, point(22f, 10.5f), point(23f, 6.5f), line, StrokeCap.Round)
        }
    }
}

@Composable
private fun KeyboardIcon() {
    Canvas(Modifier.size(width = 24.dp, height = 18.dp)) {
        val line = 1.8.dp.toPx()
        val radius = 3.dp.toPx()
        drawRoundRect(SessionColors.action, cornerRadius = CornerRadius(radius), style = Stroke(line))
        for (y in 0..1) for (x in 1..5) {
            drawCircle(SessionColors.action, line * .62f, Offset(size.width * x / 6, size.height * (y + 1) / 4))
        }
        drawLine(SessionColors.action, Offset(size.width * .3f, size.height * .75f),
            Offset(size.width * .7f, size.height * .75f), line, StrokeCap.Round)
    }
}

private val stickyNames = listOf(Triple("⌘", "Command", 227), Triple("⌥", "Option", 226),
    Triple("⌃", "Control", 224), Triple("⇧", "Shift", 225))
private val keys = listOf("Esc" to 41, "Tab" to 43, "←" to 80, "↑" to 82, "↓" to 81, "→" to 79, "Fwd Del" to 76)
private val functions = (1..12).map { "F$it" to 57 + it } +
    listOf("Home" to 74, "End" to 77, "PgUp" to 75, "PgDn" to 78)
private fun keyName(symbol: String) = when (symbol) {
    "Esc" -> "Escape"
    "←" -> "Left arrow"
    "↑" -> "Up arrow"
    "↓" -> "Down arrow"
    "→" -> "Right arrow"
    "Fwd Del" -> "Forward delete"
    "PgUp" -> "Page up"
    "PgDn" -> "Page down"
    else -> symbol
}

@Composable
private fun KeyboardDock(page: SessionScreen, compact: Boolean, modifier: Modifier) {
    var fn by remember { mutableStateOf(false) }
    val compose = page.keyboard == KeyboardMode.COMPOSE
    Surface(modifier.fillMaxWidth(),
        shape = RoundedCornerShape(topStart = 16.dp, topEnd = 16.dp),
        color = SessionColors.glass) {
        Column(Modifier.padding(horizontal = 4.dp)) {
            if (compose) Draft(page, compact)
            else {
                AndroidView(factory = { page.liveEditor().apply { show() } },
                    modifier = Modifier.size(1.dp))
                if (page.composing.isNotEmpty()) {
                    Text(page.composing, Modifier.weight(1f, fill = false).padding(horizontal = 10.dp), maxLines = 1)
                }
                if (fn || page.shortcuts.isNotEmpty()) {
                    Row(Modifier.horizontalScroll(rememberScrollState()).padding(vertical = 2.dp),
                        horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                        if (fn) RemoteKeys(page, functions)
                        else page.shortcuts.forEach { action ->
                            Key(action.name, filled = true) { page.shortcut(action) }
                        }
                    }
                }
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    ChromeButton(page::compose) { Icon(Icons.Default.Create, "Compose or dictate", tint = SessionColors.action) }
                    BoxWithConstraints(Modifier.weight(1f)) {
                        // Show a whole number of keys between the pinned edit
                        // and dismiss actions, even at larger font scales.
                        val min = (48 + 22 * (LocalDensity.current.fontScale - 1f)).dp.coerceAtLeast(48.dp)
                        val cell = (maxWidth / (maxWidth / min).toInt().coerceAtLeast(1)).coerceAtLeast(min)
                        Row(Modifier.horizontalScroll(rememberScrollState())) {
                            for ((symbol, name, usage) in stickyNames) {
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
                            Key("Fn", "Function keys", highlighted = fn, minWidth = cell) { fn = !fn }
                            RemoteKeys(page, keys, cell)
                        }
                    }
                    DismissKeyboard(page)
                }
            }
        }
    }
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
            style = MaterialTheme.typography.labelMedium, color = SessionColors.warning)
    }
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
        ChromeButton(page::compose, Modifier.semantics { contentDescription = "Live typing" }) { KeyboardIcon() }
        TextField(value = draft, onValueChange = page::changeDraft,
            modifier = Modifier.weight(1f).focusRequester(focus).semantics { contentDescription = "Compose or dictate" },
            placeholder = { Text(if (compact) "Compose" else "Compose or dictate", maxLines = 1) },
            maxLines = if (compact) 1 else 3,
            colors = TextFieldDefaults.colors(focusedContainerColor = SessionColors.key,
                unfocusedContainerColor = SessionColors.key, focusedTextColor = Color.White,
                unfocusedTextColor = Color.White, focusedPlaceholderColor = Color(0xFFC4D5EF)),
            keyboardOptions = KeyboardOptions(autoCorrectEnabled = true, capitalization = KeyboardCapitalization.Sentences))
        Key("Send", enabled = valid, action = page::sendDraft)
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
    val isSymbol = title.length == 1 && title.first() in "⌘⌥⌃⇧←↑↓→"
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
        contentPadding = PaddingValues(horizontal = if (isSymbol) 4.dp else 10.dp, vertical = 4.dp)) {
        Text(title, fontWeight = FontWeight.Medium,
            style = if (isSymbol) MaterialTheme.typography.titleLarge else MaterialTheme.typography.labelLarge,
            textDecoration = if (highlighted) TextDecoration.Underline else TextDecoration.None)
        if (locked) Icon(Icons.Default.Lock, null, Modifier.size(14.dp))
    }
}
