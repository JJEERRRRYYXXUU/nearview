package local.nearview.viewer

import android.content.Context
import local.nearview.core.PadSettings
import local.nearview.core.PadTap

internal val HostPlatform.swipeUp: String get() = when (this) {
    HostPlatform.MACOS -> "Mission Control"
    HostPlatform.WINDOWS -> "Task View"
    else -> "All windows"
}
internal val HostPlatform.swipeDown get() = if (this == HostPlatform.MACOS) "App Exposé" else "Show desktop"

internal enum class SwipeChoice(val title: String) {
    AUTO("Automatic"), SPACES("Switch Spaces"), WINDOWS("Switch Windows")
}

internal val PadTap.title: String get() = when (this) {
    PadTap.MIDDLE -> "Middle Click"
    PadTap.KEYBOARD -> "Keyboard"
    PadTap.SEARCH -> "Search"
}

/** These are local device preferences, never peer trust or input authority. */
internal data class TrackpadPreferences(
    val natural: Boolean = true,
    val localPinch: Boolean = false,
    val tap: PadTap = PadTap.MIDDLE,
    val swipe: SwipeChoice = SwipeChoice.AUTO,
    val speed: Float = 1f,
) {
    fun options(host: HostPlatform, reduced: Boolean) = PadSettings(
        natural, localPinch, swipe == SwipeChoice.WINDOWS ||
            (swipe == SwipeChoice.AUTO && host == HostPlatform.WINDOWS), tap, reduced,
    )

    fun horizontal(host: HostPlatform): String = when {
        options(host, false).switchWindows -> "Switch Windows"
        host == HostPlatform.MACOS -> "Switch Spaces"
        else -> "Switch Desktops"
    }

    fun guide(host: HostPlatform): List<String> {
        val spaces = if (host == HostPlatform.MACOS) "Spaces" else "virtual desktops"
        val zoom = if (localPinch) "this screen" else "the remote app"
        val step = if (options(host, false).switchWindows)
            "Swipe sideways to switch windows. Lift to select."
        else "Swipe sideways to switch $spaces."
        val action = when (tap) {
            PadTap.MIDDLE -> "Tap to middle-click."
            PadTap.KEYBOARD -> "Tap to toggle the keyboard."
            PadTap.SEARCH -> "Tap to open search."
        }
        return listOf(
            "Slide to move. Tap once or twice to click or double-click. To drag, tap and quickly press again. Lift to drop.",
            "Tap to right-click. Slide in any direction to scroll. Pinch to zoom $zoom.",
            "$action $step Swipe up for ${host.swipeUp} or down for ${host.swipeDown}.",
            "Swipe sideways to switch $spaces, up for ${host.swipeUp} or down for ${host.swipeDown}. Tap for notifications. Spread or pinch to show the desktop.",
        )
    }

    fun save(context: Context) {
        storage(context).edit().putBoolean("natural", natural).putBoolean("localPinch", localPinch)
            .putString("tap", tap.name).putString("swipe", swipe.name).putFloat("speed", speed).apply()
    }

    companion object {
        private fun storage(context: Context) = context.getSharedPreferences("trackpad-v1", Context.MODE_PRIVATE)
        fun read(context: Context) = with(storage(context)) {
            TrackpadPreferences(
                getBoolean("natural", true), getBoolean("localPinch", false),
                PadTap.entries.firstOrNull { it.name == getString("tap", null) } ?: PadTap.MIDDLE,
                SwipeChoice.entries.firstOrNull { it.name == getString("swipe", null) } ?: SwipeChoice.AUTO,
                getFloat("speed", 1f).takeIf { it in 0.5f..2f } ?: 1f,
            )
        }
    }
}
