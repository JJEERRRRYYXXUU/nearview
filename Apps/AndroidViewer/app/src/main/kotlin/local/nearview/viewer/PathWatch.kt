package local.nearview.viewer

import android.Manifest
import android.annotation.SuppressLint
import android.content.Context
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import java.net.NetworkInterface
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference
import kotlin.concurrent.thread
import local.nearview.core.Peer
import local.nearview.core.PeerKey
import local.nearview.core.PeerNode

internal val Peer.direct: Boolean
    get() = (address.startsWith("nv3.") || address.startsWith("nv4.")) && address.indexOf('.', 4) == -1

/** A stop during a blocking approval must also interrupt the native wait.
 * A generation check in the Activity fences the result before persistence. */
internal class DirectJoin {
    private val pending = AtomicReference<PeerNode?>()
    private val cancelled = AtomicBoolean(false)
    fun join(key: PeerKey, policy: String, code: String, pin: String, kind: String): Peer {
        check(!cancelled.get())
        return key.viewer(policy).use { node ->
            pending.set(node)
            try {
                check(!cancelled.get())
                node.enrollDevice(code, pin, kind).also { check(!cancelled.get() && it.direct && it.fingerprint == pin) }
            } finally {
                pending.set(null)
                node.shutdown()
            }
        }
    }
    fun cancel() {
        cancelled.set(true)
        pending.get()?.let { node ->
            thread(isDaemon = true, name = "nearview-cancel") { runCatching { node.shutdown() } }
        }
    }
}

/** Foreground only. No identifiers, addresses or network names reach the UI,
 * storage, logs, the remote peer or the network-change API. */
internal class PathWatch(context: Context, private val changed: () -> Unit) : AutoCloseable {
    private val manager = context.getSystemService(ConnectivityManager::class.java)
    private val closed = AtomicBoolean(false)
    private val callback = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) = refresh()
        override fun onLost(network: Network) = refresh()
        override fun onLinkPropertiesChanged(network: Network, properties: LinkProperties) = refresh()
    }
    private val registered = context.checkSelfPermission(Manifest.permission.ACCESS_NETWORK_STATE) ==
        PackageManager.PERMISSION_GRANTED && register()
    // Android requires ACCESS_NETWORK_STATE for registerDefaultNetworkCallback.
    // The two-permission APK compares a transient interface signature instead.
    private val monitor = if (registered) null else Executors.newSingleThreadScheduledExecutor { job ->
        Thread(job, "nearview-path").apply { isDaemon = true }
    }
    private var previous: Int? = null

    init {
        monitor?.scheduleWithFixedDelay({
            val current = runCatching {
                NetworkInterface.getNetworkInterfaces()?.asSequence()?.filter { it.isUp && !it.isLoopback }
                    ?.map { it.index to it.inetAddresses.asSequence().map { addr -> addr.hashCode() }.sorted().toList() }
                    ?.sortedBy { it.first }?.toList()?.hashCode()
            }.getOrNull()
            if (current != previous && previous != null) refresh()
            previous = current
        }, 0, 1, TimeUnit.SECONDS)
    }

    @SuppressLint("MissingPermission") // The caller checks the permission before registration.
    private fun register() = runCatching {
        checkNotNull(manager).registerDefaultNetworkCallback(callback)
        true
    }.getOrDefault(false)

    private fun refresh() {
        if (!closed.get()) runCatching { changed() }
    }

    override fun close() {
        if (!closed.compareAndSet(false, true)) return
        if (registered) runCatching { manager?.unregisterNetworkCallback(callback) }
        monitor?.shutdownNow()
    }
}
