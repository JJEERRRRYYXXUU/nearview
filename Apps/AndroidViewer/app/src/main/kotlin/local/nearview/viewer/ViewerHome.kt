package local.nearview.viewer

import android.view.View
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.ComposeView
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import local.nearview.core.Peer
import local.nearview.core.PeerRoute

/** Only the local display name and measured route class are saved with
 * the pin. Playback choices stay local to the current foreground viewer. */
internal class ViewerHome(
    private val ui: Ui,
    private val viewer: String,
    private val peer: Peer? = null,
    private val computer: SavedComputer = SavedComputer(),
    private val policy: String = "auto",
    private val message: String? = null,
    private val sound: Boolean = false,
    private val hevc: Boolean = true,
    private val scan: () -> Unit,
    private val paste: () -> Unit,
    private val manual: (String) -> Unit,
    private val connect: () -> Unit,
    private val forget: () -> Unit,
    private val relays: () -> Unit,
    private val save: (String, Boolean, Boolean) -> Unit,
    private val cameraSettings: (() -> Unit)? = null,
) {
    private val palette = ui.colors
    private val scheme = (if (palette.dark) darkColorScheme() else lightColorScheme()).copy(
        background = Color(palette.base), surface = Color(palette.panel),
        onSurface = Color(palette.ink), onBackground = Color(palette.ink),
        onSurfaceVariant = Color(palette.quiet), primary = Color(palette.action),
        outline = Color(palette.quiet), error = Color(palette.danger),
    )

    fun view(): View = ComposeView(ui.context).apply {
        isSaveFromParentEnabled = false
        setContent {
            MaterialTheme(colorScheme = scheme) {
                CompositionLocalProvider(LocalContentColor provides scheme.onBackground) { Home() }
            }
        }
    }

    @Composable
    private fun Home() {
        var options by remember { mutableStateOf(false) }
        var verifying by remember { mutableStateOf(false) }
        Box(Modifier.fillMaxSize().background(scheme.background), contentAlignment = Alignment.TopCenter) {
            Column(Modifier.widthIn(max = 568.dp).fillMaxWidth().verticalScroll(rememberScrollState())
                .padding(horizontal = 20.dp, vertical = 16.dp)) {
                BoxWithConstraints(Modifier.fillMaxWidth()) {
                    val large = LocalDensity.current.fontScale > 1.5f && maxWidth < 380.dp
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        AndroidView(factory = { Emblem(it) }, modifier = Modifier.size(38.dp))
                        if (!large) Text("Nearview", style = MaterialTheme.typography.titleLarge,
                            fontWeight = FontWeight.SemiBold, modifier = Modifier.padding(start = 12.dp))
                        Spacer(Modifier.weight(1f))
                        TextButton({ options = true }, Modifier.heightIn(min = 48.dp)
                            .semantics { contentDescription = "Settings and relays" }) {
                            Icon(Icons.Default.Settings, null, Modifier.size(20.dp))
                            Spacer(Modifier.width(8.dp))
                            Text("Settings")
                        }
                    }
                }
                Spacer(Modifier.height(28.dp))
                Text(if (peer == null) "Pair Computer" else "Saved Computers", style = MaterialTheme.typography.headlineLarge,
                    fontWeight = FontWeight.SemiBold, modifier = Modifier.semantics { heading() })
                if (message != null) Text(message, color = scheme.error, modifier = Modifier.padding(top = 12.dp)
                    .semantics { liveRegion = LiveRegionMode.Assertive })
                if (cameraSettings != null) TextButton(cameraSettings) { Text("Open Settings") }
                Spacer(Modifier.height(16.dp))
                if (peer != null) {
                    ComputerCard(peer) { verifying = true }
                    Spacer(Modifier.height(28.dp))
                    Text("Pair Computer", style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold,
                        modifier = Modifier.semantics { heading() })
                    Spacer(Modifier.height(12.dp))
                } else {
                    Text("Open Nearview Host on your Mac or PC and choose Pair Device.", color = scheme.onSurfaceVariant)
                    Spacer(Modifier.height(20.dp))
                }
                PairActions()
                AndroidView(factory = { NearbyComputers(ui, manual).view },
                    modifier = Modifier.fillMaxWidth().padding(top = 8.dp))
                if (peer == null) {
                    TextButton({ manual("") }, Modifier.padding(top = 8.dp).fillMaxWidth().heightIn(min = 48.dp)) {
                        Icon(Icons.Default.Edit, null, Modifier.size(18.dp))
                        Spacer(Modifier.width(8.dp))
                        Text("Enter Manually")
                    }
                }
            }
        }
        if (verifying && peer != null) Verify(peer) { verifying = false }
        if (options) Settings { options = false }
    }

    @Composable
    private fun PairActions() {
        BoxWithConstraints(Modifier.fillMaxWidth()) {
            val stack = maxWidth < (272 * LocalDensity.current.fontScale).dp
            if (stack) {
                Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                    Scan(Modifier.fillMaxWidth())
                    Paste(Modifier.fillMaxWidth())
                }
            } else {
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                    Scan(Modifier.weight(1f))
                    Paste(Modifier.weight(1f))
                }
            }
        }
    }

    @Composable
    private fun Scan(modifier: Modifier) {
        Button(scan, modifier.heightIn(min = 56.dp), shape = RoundedCornerShape(16.dp),
            contentPadding = PaddingValues(8.dp), colors = ButtonDefaults.buttonColors(
                containerColor = Color(palette.primary), contentColor = Color.White)) {
            StudioIcon(Glyph.SCAN, Modifier.size(21.dp))
            Spacer(Modifier.width(8.dp))
            Text("Scan QR", style = MaterialTheme.typography.titleMedium)
        }
    }

    @Composable
    private fun Paste(modifier: Modifier) {
        OutlinedButton(paste, modifier.heightIn(min = 56.dp), shape = RoundedCornerShape(16.dp),
            contentPadding = PaddingValues(8.dp), border = BorderStroke(1.dp, Color(palette.edge)),
            colors = ButtonDefaults.outlinedButtonColors(containerColor = scheme.surface)) {
            StudioIcon(Glyph.CLIPBOARD, Modifier.size(20.dp))
            Spacer(Modifier.width(8.dp))
            Text("Paste Code", style = MaterialTheme.typography.titleMedium)
        }
    }

    @Composable
    private fun ComputerCard(target: Peer, verify: () -> Unit) {
        val preferred = when {
            !target.direct -> PeerRoute.LAN
            policy.startsWith("https://") -> PeerRoute.CUSTOM_RELAY
            else -> PeerRoute.DIRECT
        }
        val route = computer.lastRoute ?: preferred
        val direct = route == PeerRoute.DIRECT
        val label = if (computer.lastRoute == null) "Preferred route" else "Last connection"
        ElevatedCard(Modifier.fillMaxWidth(), shape = RoundedCornerShape(24.dp),
            elevation = CardDefaults.elevatedCardElevation(2.dp),
            colors = CardDefaults.elevatedCardColors(containerColor = scheme.surface)) {
            Column(Modifier.fillMaxWidth().border(Dp.Hairline, Color(palette.edge), RoundedCornerShape(24.dp))
                .padding(start = 16.dp, top = 20.dp, end = 16.dp, bottom = 4.dp)) {
                Row(verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(14.dp)) {
                    if (LocalDensity.current.fontScale < 1.6f) {
                        Surface(Modifier.size(64.dp), shape = RoundedCornerShape(16.dp),
                            color = Color(palette.key), contentColor = scheme.primary) {
                            Box(contentAlignment = Alignment.Center) {
                                val symbol = when (computer.platform) {
                                    HostPlatform.MACOS -> Glyph.MAC
                                    HostPlatform.WINDOWS -> Glyph.PC
                                    HostPlatform.LINUX -> Glyph.TERMINAL
                                    HostPlatform.UNKNOWN -> Glyph.COMPUTER
                                }
                                StudioIcon(symbol, Modifier.size(38.dp))
                            }
                        }
                    }
                    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                        Text(computer.label, style = MaterialTheme.typography.headlineSmall, fontWeight = FontWeight.SemiBold,
                            modifier = Modifier.semantics { heading() })
                        if (computer.label != computer.platform.title) {
                            Text(computer.platform.title, style = MaterialTheme.typography.labelLarge,
                                color = scheme.onSurfaceVariant)
                        }
                        val relayAction = if (target.direct) Modifier.heightIn(min = 48.dp).clip(CircleShape)
                            .clickable(role = Role.Button, onClickLabel = "Relay Settings", onClick = relays) else Modifier
                        Box(relayAction.semantics(mergeDescendants = true) {
                            contentDescription = "$label, " + route.title()
                        }, contentAlignment = Alignment.Center) {
                            Surface(color = Color(if (direct) palette.liveSurface else palette.key),
                                contentColor = Color(if (direct) palette.live else palette.ink), shape = CircleShape) {
                                Row(Modifier.padding(horizontal = 12.dp, vertical = 5.dp),
                                    verticalAlignment = Alignment.CenterVertically) {
                                    Text(route.title(), style = MaterialTheme.typography.labelLarge)
                                    if (target.direct) Icon(Icons.Default.ArrowDropDown, null, Modifier.size(18.dp))
                                }
                            }
                        }
                    }
                }
                Spacer(Modifier.height(20.dp))
                Primary("Connect", glyph = Glyph.CONNECT, action = connect)
                TextButton(verify, Modifier.fillMaxWidth().heightIn(min = 48.dp)) {
                    StudioIcon(Glyph.VERIFY, Modifier.size(18.dp))
                    Spacer(Modifier.width(8.dp))
                    Text("Verify ID")
                }
            }
        }
    }

    @OptIn(ExperimentalMaterial3Api::class)
    @Composable
    private fun Verify(target: Peer, dismiss: () -> Unit) {
        ModalBottomSheet(dismiss, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
            containerColor = scheme.surface) {
            Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(20.dp),
                verticalArrangement = Arrangement.spacedBy(16.dp)) {
                Text("Verify ID", style = MaterialTheme.typography.headlineSmall,
                    modifier = Modifier.semantics { heading() })
                Text("Compare both codes with the ones on your computer.", color = scheme.onSurfaceVariant)
                AndroidView(factory = { ui.fingerprint(computer.platform.title, target.fingerprint) }, modifier = Modifier.fillMaxWidth())
                AndroidView(factory = { ui.fingerprint("This viewer", viewer) }, modifier = Modifier.fillMaxWidth())
                Primary("Done", action = dismiss)
            }
        }
    }

    @Composable
    private fun Primary(title: String, enabled: Boolean = true, glyph: Glyph? = null, action: () -> Unit) {
        Button(action, Modifier.fillMaxWidth().heightIn(min = 56.dp), enabled = enabled,
            shape = RoundedCornerShape(16.dp), colors = ButtonDefaults.buttonColors(
                containerColor = Color(palette.primary), contentColor = Color.White)) {
            if (glyph != null) {
                StudioIcon(glyph, Modifier.size(22.dp))
                Spacer(Modifier.width(10.dp))
            }
            Text(title, style = MaterialTheme.typography.titleMedium)
        }
    }

    @OptIn(ExperimentalMaterial3Api::class)
    @Composable
    private fun Settings(dismiss: () -> Unit) {
        var name by remember { mutableStateOf(computer.label) }
        var audio by remember { mutableStateOf(sound) }
        var video by remember { mutableStateOf(hevc) }
        val valid = SavedComputer.validLabel(name.trim())
        val changed = name.trim() != computer.label || audio != sound || video != hevc
        val relay = when (policy) {
            "auto" -> "Auto"
            "direct_only" -> "Direct only"
            else -> "Custom Relays"
        }
        ModalBottomSheet(dismiss, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
            containerColor = scheme.surface) {
            Column(Modifier.fillMaxWidth().imePadding().verticalScroll(rememberScrollState())
                .padding(horizontal = 22.dp, vertical = 10.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text("Settings", style = MaterialTheme.typography.headlineSmall, fontWeight = FontWeight.SemiBold,
                        modifier = Modifier.weight(1f).semantics { heading() })
                    IconButton(dismiss, Modifier.size(48.dp)) { Icon(Icons.Default.Close, "Close settings") }
                }
                if (peer != null) OutlinedTextField(value = name, onValueChange = { name = it },
                    label = { Text("Name on this phone") }, singleLine = true,
                    modifier = Modifier.fillMaxWidth(), isError = !valid)
                if (!valid) Text("Use 1–42 characters.", color = scheme.error)
                Preference("Play host audio", audio) { audio = it }
                Preference("Allow HEVC when available", video) { video = it }
                if (peer?.direct == true) {
                    TextButton({ dismiss(); relays() }, Modifier.fillMaxWidth().heightIn(min = 48.dp), enabled = !changed) {
                        Text("Relay Settings · $relay")
                    }
                    if (changed) Text("Save your changes before opening relay settings.", color = scheme.onSurfaceVariant)
                }
                Primary("Save", valid) { dismiss(); save(name.trim(), audio, video) }
                if (peer != null) {
                    TextButton({ dismiss(); forget() }, Modifier.fillMaxWidth().heightIn(min = 48.dp)) {
                        Text("Forget Computer", color = scheme.error)
                    }
                } else {
                    AndroidView(factory = { ui.fingerprint("This viewer", viewer) }, modifier = Modifier.fillMaxWidth())
                    Text("Use this code for manual LAN pairing. A QR code shows its own fingerprint during review.",
                        color = scheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium)
                }
            }
        }
    }

    @Composable
    private fun Preference(label: String, checked: Boolean, change: (Boolean) -> Unit) {
        Row(Modifier.fillMaxWidth().heightIn(min = 48.dp).toggleable(checked, role = Role.Switch, onValueChange = change),
            verticalAlignment = Alignment.CenterVertically) {
            Text(label, Modifier.weight(1f).padding(end = 10.dp))
            Switch(checked, onCheckedChange = null)
        }
    }
}
