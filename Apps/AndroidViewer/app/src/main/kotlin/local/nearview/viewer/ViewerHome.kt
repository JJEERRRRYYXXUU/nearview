package local.nearview.viewer

import android.view.View
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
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
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.ComposeView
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
    private val mac: SavedMac = SavedMac(),
    private val policy: String = "auto",
    private val message: String? = null,
    private val sound: Boolean = false,
    private val hevc: Boolean = true,
    private val scan: () -> Unit,
    private val paste: () -> Unit,
    private val manual: () -> Unit,
    private val connect: () -> Unit,
    private val forget: () -> Unit,
    private val relays: () -> Unit,
    private val save: (String, Boolean, Boolean) -> Unit,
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
        Box(Modifier.fillMaxSize().background(scheme.background), contentAlignment = Alignment.TopCenter) {
            Column(Modifier.widthIn(max = 568.dp).fillMaxWidth().verticalScroll(rememberScrollState())
                .padding(horizontal = 22.dp, vertical = 18.dp)) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    AndroidView(factory = { Emblem(it) }, modifier = Modifier.size(38.dp))
                    Text("Nearview", style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.SemiBold,
                        modifier = Modifier.weight(1f).padding(start = 12.dp))
                    IconButton({ options = true }, Modifier.size(48.dp)) { Icon(Icons.Default.Settings, "Settings and relays", tint = scheme.primary) }
                }
                Spacer(Modifier.height(32.dp))
                Text(if (peer == null) "Pair a Mac" else "Saved Macs", style = MaterialTheme.typography.headlineLarge,
                    fontWeight = FontWeight.SemiBold, modifier = Modifier.semantics { heading() })
                if (message != null) Text(message, color = scheme.error, modifier = Modifier.padding(top = 12.dp)
                    .semantics { liveRegion = LiveRegionMode.Assertive })
                Spacer(Modifier.height(20.dp))
                if (peer == null) Empty() else MacCard(peer)
                Spacer(Modifier.height(16.dp))
            }
        }
        if (options) Settings { options = false }
    }

    @Composable
    private fun Empty() {
        val steps = listOf("Open Nearview Host on your Mac and create a pairing code.",
            "Scan the code and compare the fingerprints on both devices.",
            "Start sharing on the Mac, then tap Connect on this phone.")
        for ((index, text) in steps.withIndex()) {
            Row(Modifier.padding(bottom = 16.dp)) {
                Box(Modifier.background(Color(palette.key), CircleShape).sizeIn(minWidth = 30.dp, minHeight = 30.dp),
                    contentAlignment = Alignment.Center) {
                    Text((index + 1).toString(), color = scheme.primary, style = MaterialTheme.typography.titleSmall)
                }
                Text(text, Modifier.padding(start = 12.dp), color = scheme.onSurfaceVariant)
            }
        }
        Spacer(Modifier.height(10.dp))
        Primary("Scan QR to Pair", action = scan)
        OutlinedButton(paste, Modifier.padding(top = 10.dp).fillMaxWidth().heightIn(min = 52.dp),
            shape = RoundedCornerShape(16.dp), border = BorderStroke(1.dp, Color(palette.edge))) {
            Text("Paste pairing URI", style = MaterialTheme.typography.titleMedium)
        }
        TextButton(manual, Modifier.padding(top = 4.dp).fillMaxWidth().heightIn(min = 48.dp)) {
            Text("Enter host details")
        }
    }

    @Composable
    private fun MacCard(target: Peer) {
        val preferred = when {
            !target.direct -> PeerRoute.LAN
            policy.startsWith("https://") -> PeerRoute.CUSTOM_RELAY
            else -> PeerRoute.DIRECT
        }
        val route = (mac.lastRoute ?: preferred).title()
        val label = if (mac.lastRoute == null) "Connection" else "Last connection"
        OutlinedCard(Modifier.fillMaxWidth(), shape = RoundedCornerShape(20.dp),
            border = BorderStroke(1.dp, Color(palette.edge)),
            colors = CardDefaults.outlinedCardColors(containerColor = scheme.surface)) {
            Column(Modifier.fillMaxWidth().padding(18.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                Text(mac.label, style = MaterialTheme.typography.headlineSmall, fontWeight = FontWeight.SemiBold,
                    modifier = Modifier.semantics { heading() })
                Surface(color = Color(palette.key), shape = RoundedCornerShape(16.dp)) {
                    Text("$label · $route", Modifier.padding(horizontal = 12.dp, vertical = 6.dp),
                        color = scheme.primary, style = MaterialTheme.typography.labelLarge)
                }
                Primary("Connect", action = connect)
            }
        }
        Text("New shares start in View Only. Approve Interactive on your Mac to use the keyboard and pointer.",
            modifier = Modifier.padding(top = 16.dp), style = MaterialTheme.typography.bodyMedium, color = scheme.onSurfaceVariant)
        var reveal by remember { mutableStateOf(false) }
        TextButton({ reveal = !reveal }, Modifier.fillMaxWidth().heightIn(min = 48.dp)) {
            Text(if (reveal) "Hide pairing details" else "Show pairing details")
        }
        if (reveal) AndroidView(factory = { ui.fingerprint("Mac fingerprint", target.fingerprint) },
            modifier = Modifier.fillMaxWidth())
    }

    @Composable
    private fun Primary(title: String, enabled: Boolean = true, action: () -> Unit) {
        Button(action, Modifier.fillMaxWidth().heightIn(min = 56.dp), enabled = enabled,
            shape = RoundedCornerShape(16.dp), colors = ButtonDefaults.buttonColors(
                containerColor = Color(palette.primary), contentColor = Color.White)) {
            Text(title, style = MaterialTheme.typography.titleMedium)
        }
    }

    @OptIn(ExperimentalMaterial3Api::class)
    @Composable
    private fun Settings(dismiss: () -> Unit) {
        var name by remember { mutableStateOf(mac.label) }
        var audio by remember { mutableStateOf(sound) }
        var video by remember { mutableStateOf(hevc) }
        val valid = SavedMac.validLabel(name.trim())
        val changed = name.trim() != mac.label || audio != sound || video != hevc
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
                Preference("Play Mac audio", audio) { audio = it }
                Preference("Allow HEVC when available", video) { video = it }
                if (peer?.direct == true) {
                    TextButton({ dismiss(); relays() }, Modifier.fillMaxWidth().heightIn(min = 48.dp), enabled = !changed) {
                        Text("Relay policy · $relay")
                    }
                    if (changed) Text("Save your changes before opening relay settings.", color = scheme.onSurfaceVariant)
                }
                Primary("Save", valid) { dismiss(); save(name.trim(), audio, video) }
                if (peer != null) {
                    TextButton({ dismiss(); forget() }, Modifier.fillMaxWidth().heightIn(min = 48.dp)) {
                        Text("Forget Mac", color = scheme.error)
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
