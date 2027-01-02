package local.nearview.viewer

import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.os.Handler
import android.os.Looper
import android.view.View
import java.net.Inet4Address
import java.net.InetAddress

/** An optional hint, never a peer or an invitation. Reject conflicting ports,
 * unknown TXT fields, public routes, DNS names and mismatched addresses. */
internal data class NearbyComputer(val address: String, val platform: HostPlatform) {
    companion object {
        fun read(port: Int, hosts: List<InetAddress>, fields: Map<String, ByteArray>): NearbyComputer? {
            if (fields.keys.any { it != "v" && it != "ip" && it != "host_platform" }) return null
            if (fields["v"]?.decodeToString() != "1") return null
            val address = fields["ip"]?.decodeToString() ?: return null
            if (hosts.none { it is Inet4Address && it.isSiteLocalAddress && it.hostAddress == address }) return null
            val raw = fields["host_platform"]?.decodeToString()
            val platform = HostPlatform.from(raw)
            if (raw != null && raw != platform.field) return null
            // Windows uses a stable port outside its dynamic range. Keep
            // accepting the original v3 hint only for tagged Windows hosts.
            val pc = platform == HostPlatform.WINDOWS && (port == 48515 || port == 49515)
            if (port != 49514 && !pc) return null
            return NearbyComputer(address, platform)
        }
    }
}

/** Start only after an explicit search tap. Serialize resolution for older
 * Android releases. Stop after eight seconds, a choice, or leaving the form. */
@Suppress("DEPRECATION")
internal class NearbyComputers(private val ui: Ui, wide: Boolean = false, private val choose: (String) -> Unit) {
    private val main = Handler(Looper.getMainLooper())
    private val manager = ui.context.getSystemService(NsdManager::class.java)
    private val hints = sortedMapOf<String, HostPlatform>()
    private var active: Search? = null
    private val status = ui.label("", 15, color = ui.colors.quiet)
    private val results = ui.column()
    private val title = if (wide) "Search Wi-Fi" else "Nearby Computers"
    private val action = ui.button(title, if (wide) Style.SECONDARY else Style.PLAIN) {
        if (active == null) start() else stop()
    }
    val view = ui.column().apply {
        add(action)
        add(status.apply { visibility = View.GONE })
        add(results)
        addOnAttachStateChangeListener(object : View.OnAttachStateChangeListener {
            override fun onViewAttachedToWindow(v: View) = Unit
            override fun onViewDetachedFromWindow(v: View) = stop()
        })
    }

    private fun start() {
        results.removeAllViews()
        hints.clear()
        val search = Search()
        active = search
        showStatus("Cancel search", "Looking for nearby computers…")
        try {
            checkNotNull(manager).discoverServices("_nearview._udp.", NsdManager.PROTOCOL_DNS_SD, search)
            main.postDelayed(search.timeout, 8000)
        } catch (_: RuntimeException) { stop("Discovery unavailable. Enter the address manually.") }
    }

    private fun stop(note: String = "") {
        val search = active ?: return
        active = null
        main.removeCallbacks(search.timeout)
        runCatching { manager?.stopServiceDiscovery(search) }
        showStatus(title, note)
    }

    private fun showStatus(label: String, note: String) {
        action.text = label
        action.contentDescription = label
        status.text = note
        status.visibility = if (note.isEmpty()) View.GONE else View.VISIBLE
    }

    private inner class Search : NsdManager.DiscoveryListener, NsdManager.ResolveListener {
        private val pending = ArrayDeque<NsdServiceInfo>()
        private var resolving = false
        private var seen = 0
        val timeout = Runnable {
            if (active === this) stop(if (hints.isEmpty()) "No computers found. Check sharing or enter the address." else "")
        }

        private fun update(block: () -> Unit) {
            main.post { if (active === this) block() }
        }

        override fun onStartDiscoveryFailed(type: String, error: Int) = update {
            stop("Discovery unavailable. Enter the address manually.")
        }
        override fun onStopDiscoveryFailed(type: String, error: Int) = Unit
        override fun onDiscoveryStarted(type: String) = Unit
        override fun onDiscoveryStopped(type: String) = update { stop() }
        override fun onServiceLost(info: NsdServiceInfo) = Unit
        override fun onServiceFound(info: NsdServiceInfo) = update {
            if (info.serviceType.trim('.') == "_nearview._udp" && seen < 16) {
                seen++
                pending.addLast(info)
                resolve()
            }
        }
        private fun resolve() {
            if (resolving || pending.isEmpty() || hints.size == 8) return
            resolving = true
            try { checkNotNull(manager).resolveService(pending.removeFirst(), this) }
            catch (_: RuntimeException) { resolving = false; resolve() }
        }
        override fun onResolveFailed(info: NsdServiceInfo, error: Int) = update { resolving = false; resolve() }
        override fun onServiceResolved(info: NsdServiceInfo) = update {
            resolving = false
            val hosts = if (android.os.Build.VERSION.SDK_INT >= 34) info.hostAddresses else listOfNotNull(info.host)
            val hint = NearbyComputer.read(info.port, hosts, info.attributes)
            if (hint != null) {
                val previous = hints[hint.address]
                hints[hint.address] = if (previous == null || previous == hint.platform) hint.platform else HostPlatform.UNKNOWN
                results.removeAllViews()
                for ((address, platform) in hints) {
                    if (platform == HostPlatform.WINDOWS) {
                        // Never turn a native peer hint into a legacy socket connection.
                        results.add(ui.label("Windows PC · $address\nChoose Pair Device on the PC, then Scan QR or Paste Code.", 15), top = 6)
                        continue
                    }
                    results.add(ui.button(platform.title + " · " + address) {
                        stop()
                        choose(address)
                    }, top = 6)
                }
            }
            resolve()
        }
    }
}
