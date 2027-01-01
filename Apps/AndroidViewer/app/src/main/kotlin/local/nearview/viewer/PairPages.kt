package local.nearview.viewer

import android.content.res.ColorStateList
import android.graphics.Typeface
import android.text.InputType
import android.view.View
import android.view.inputmethod.EditorInfo
import android.widget.RadioButton
import android.widget.RadioGroup
import local.nearview.core.InvitationPreview
import local.nearview.core.validPeerPolicy
import local.nearview.core.probeRelays
import kotlin.concurrent.thread

internal class PairPages(private val ui: Ui) {
    private val c = ui.colors
    private val context = ui.context
    private fun heading(title: String, message: String, back: (() -> Unit)? = null) = ui.body().apply {
        if (back == null) add(ui.brand()) else add(ui.button("‹  Back", Style.PLAIN, "Back", back), WRAP)
        add(ui.label(title, 32, true), top = if (back == null) 36 else 12)
        add(ui.label(message, 17, color = c.quiet), top = 8)
    }

    private fun notice(message: String) = ui.label(message, 15, true, c.danger).apply {
        accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_ASSERTIVE
    }

    fun entry(
        manual: Boolean, back: () -> Unit, viewer: String? = null, suggestion: String = "",
        submit: (String, String, String) -> Boolean,
    ): View {
        val address = ui.field("Computer address", "Private IP or hostname", 253)
        if (manual && suggestion.isNotEmpty()) address.setText(suggestion)
        val defaultPort = "49514"
        val port = ui.field("Port", defaultPort, 5).apply {
            inputType = InputType.TYPE_CLASS_NUMBER
            setText(defaultPort)
            setSelectAllOnFocus(true)
        }
        val code = if (manual) ui.field("Host fingerprint", "Eight groups of four characters", 96)
            else ui.field("Pairing code", "One-time code", 2800, true)
        val title = if (manual) "Enter host details" else "Enter pairing code"
        val help = if (manual) "Use the address and fingerprint shown by Nearview Host. Add this viewer’s fingerprint on the host."
            else "Paste the one-time code shown by Nearview Host. A code expires after two minutes."
        val error = notice("").apply { visibility = View.GONE }
        val send = {
            if (!submit(address.text.toString().trim(), port.text.toString().trim(), code.text.toString().trim())) {
                error.text = if (manual) "Check the private address, port and host fingerprint."
                    else "This code is invalid or expired. Request a new code on the host."
                error.visibility = View.VISIBLE
            }
        }
        code.imeOptions = EditorInfo.IME_ACTION_DONE or EditorInfo.IME_FLAG_NO_EXTRACT_UI or
            EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING
        code.setOnEditorActionListener { _, action, _ ->
            if (action == EditorInfo.IME_ACTION_DONE) { send(); true } else false
        }
        return ui.page(heading(title, help, back).apply {
            if (manual) {
                if (viewer != null) add(ui.fingerprint("This viewer", viewer), top = 16)
                add(NearbyComputers(ui) { selected ->
                    address.setText(selected)
                    port.setText(defaultPort)
                    code.requestFocus()
                }.view)
                ui.labeled(this, "Computer address", address)
                ui.labeled(this, "Port", port)
                code.typeface = Typeface.MONOSPACE
            }
            ui.labeled(this, if (manual) "Host fingerprint" else "Pairing code", code)
            add(error, top = 12)
            add(ui.button("Review pairing", Style.PRIMARY, action = send), top = 22)
        })
    }

    fun review(
        offer: InvitationPreview, viewer: String, scanned: Boolean, cancel: () -> Unit,
        approve: (String) -> Unit,
    ): View {
        val addresses = offer.addresses
        var selected = addresses.first()
        val target = RadioGroup(context).apply {
            id = View.generateViewId()
            orientation = RadioGroup.VERTICAL
            isSaveEnabled = false
            addresses.forEachIndexed { index, address ->
                addView(RadioButton(context).apply {
                    id = View.generateViewId()
                    text = address
                    textDirection = View.TEXT_DIRECTION_LTR
                    setTextColor(c.ink)
                    textSize = 17f
                    buttonTintList = ColorStateList.valueOf(c.action)
                    setPadding(ui.dp(8), ui.dp(6), ui.dp(6), ui.dp(6))
                    minimumHeight = ui.dp(48)
                    isChecked = index == 0
                    isSaveEnabled = false
                    setOnCheckedChangeListener { _, checked -> if (checked) selected = address }
                }, RadioGroup.LayoutParams(MATCH, WRAP))
            }
        }
        return ui.page(heading("Compare fingerprints",
            "Check both codes on the host. Only continue if every group matches.", cancel).apply {
            if (addresses.size > 1) ui.labeled(this, "Computer address", target)
            else add(ui.label(addresses.first(), 17, true), top = 18)
            add(ui.label("UDP port " + offer.port, 15, color = c.quiet), top = 4)
            add(ui.fingerprint(HostPlatform.from(offer.hostPlatform).title, offer.fingerprint), top = 16)
            add(ui.fingerprint("This viewer", viewer), top = 12)
            add(ui.button(if (scanned) "Codes match · Request pairing" else "Codes match · Save Computer",
                Style.PRIMARY) { approve(selected) }, top = 22)
            add(ui.button("Cancel", Style.PLAIN, action = cancel), top = 6)
        })
    }

    private fun relayName(value: String) = when (value) {
        "auto" -> "Auto"
        "direct_only" -> "Direct only"
        else -> "Custom Relays"
    }

    private fun relayForm(
        body: android.widget.LinearLayout, current: String, button: String, action: (String) -> Unit,
    ): View {
        val choices = listOf("Auto", "Direct only", "Custom Relays")
        val input = ui.field("HTTPS relay origins, one per line", "https://…", 1024).apply {
            isSingleLine = false
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS or
                InputType.TYPE_TEXT_FLAG_MULTI_LINE or InputType.TYPE_TEXT_VARIATION_URI
            imeOptions = EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING or EditorInfo.IME_FLAG_NO_EXTRACT_UI
            textDirection = View.TEXT_DIRECTION_LTR
            minLines = 2
            maxLines = 10
        }
        fun origins() = input.text.toString().trim().lines().joinToString("\n") { it.trim() }
        fun valid(value: String) = value.startsWith("https://") && validPeerPolicy(value)
        val description = ui.label("", 15, color = c.quiet)
        val error = notice("Enter distinct HTTPS origins without credentials, paths or queries. Shorten the list if needed.")
            .apply { visibility = View.GONE }
        val result = ui.label("", 15, color = c.ink).apply {
            visibility = View.GONE
            accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
        }
        var selected = 0
        var testing = false
        lateinit var test: android.widget.Button
        fun updateTest() {
            test.isEnabled = !testing && valid(origins())
            test.setTextColor(if (test.isEnabled) c.action else c.quiet)
        }
        test = ui.button("Test Relays") {
            val list = origins()
            if (selected == 2 && !testing && valid(list)) {
                testing = true
                updateTest()
                val targets = list.lines()
                result.text = targets.indices.joinToString("\n") { "Relay " + (it + 1) + " · Testing…" }
                result.visibility = View.VISIBLE
                thread(name = "relay-probe", isDaemon = true) {
                    val rows = runCatching { probeRelays(targets) }.getOrNull()
                    result.post {
                        testing = false
                        updateTest()
                        if (selected == 2 && origins() == list && result.isAttachedToWindow) {
                            result.text = rows?.mapIndexed { i, reply ->
                                val status = reply.rttMs?.let { "Reachable · $it ms" } ?: "Unreachable"
                                "Relay " + (i + 1) + " · " + status
                            }?.joinToString("\n") ?: "Test failed. Check the connection and try again."
                            result.visibility = View.VISIBLE
                        }
                    }
                }
            }
        }
        input.addTextChangedListener(object : android.text.TextWatcher {
            override fun beforeTextChanged(s: CharSequence?, start: Int, count: Int, after: Int) = Unit
            override fun onTextChanged(s: CharSequence?, start: Int, before: Int, count: Int) = Unit
            override fun afterTextChanged(s: android.text.Editable?) {
                result.visibility = View.GONE
                error.visibility = View.GONE
                updateTest()
            }
        })
        updateTest()
        val group = RadioGroup(context).apply {
            id = View.generateViewId()
            orientation = RadioGroup.VERTICAL
            isSaveEnabled = false
        }
        choices.forEachIndexed { index, name ->
            group.addView(RadioButton(context).apply {
                id = View.generateViewId()
                isSaveEnabled = false
                text = name
                textSize = 17f
                setTextColor(c.ink)
                buttonTintList = ColorStateList.valueOf(c.action)
                setPadding(ui.dp(8), ui.dp(6), ui.dp(6), ui.dp(6))
                minimumHeight = ui.dp(48)
            }, RadioGroup.LayoutParams(MATCH, WRAP))
        }
        group.setOnCheckedChangeListener { _, id ->
            selected = group.indexOfChild(group.findViewById(id))
            input.visibility = if (selected == 2) View.VISIBLE else View.GONE
            test.visibility = input.visibility
            result.visibility = View.GONE
            error.visibility = View.GONE
            description.text = when (selected) {
                0 -> "Try a direct connection first. Public discovery shares a device ID and relay address. Your session stays encrypted."
                1 -> "Connect privately on the same network without public discovery or a relay."
                else -> "Check each relay before pairing. Enter up to eight trusted HTTPS origins, one per line. Testing contacts them."
            }
        }
        if (current.startsWith("https://")) input.setText(current)
        group.check(group.getChildAt(choices.indexOf(relayName(current))).id)
        ui.labeled(body, "Connection", group)
        body.add(input, top = 6)
        body.add(description, top = 8)
        body.add(test, top = 8)
        body.add(result, top = 8)
        body.add(error, top = 8)
        body.add(ui.button(button, Style.PRIMARY) {
            val value = when (selected) {
                0 -> "auto"
                1 -> "direct_only"
                else -> origins()
            }
            if ((selected != 2 || value.startsWith("https://")) && validPeerPolicy(value)) action(value)
            else {
                error.visibility = View.VISIBLE
                input.requestFocus()
            }
        }, top = 18)
        return ui.page(body)
    }

    fun reviewDirect(
        host: String, viewer: String, cancel: () -> Unit, relays: List<String> = emptyList(),
        platform: HostPlatform = HostPlatform.MACOS, request: (String) -> Unit,
    ): View {
        val page = heading("Compare fingerprints",
            "Check the host fingerprint first. After you send the request, compare the viewer fingerprint on your computer.", cancel)
        page.add(ui.fingerprint(platform.title, host), top = 18)
        page.add(ui.fingerprint("This viewer", viewer), top = 12)
        return relayForm(page, relays.joinToString("\n").ifEmpty { "auto" }, "Codes match · Request pairing", request)
    }

    fun relay(current: String, cancel: () -> Unit, save: (String) -> Unit): View {
        val page = heading("Relay Settings", "Choose how to reach your saved computer.", cancel)
        return relayForm(page, current, "Save", save)
    }

    fun waitForApproval(viewer: String, cancel: () -> Unit): View =
        ui.page(heading("Approve on Host", "Compare this fingerprint with the viewer shown on the host.").apply {
            add(ui.fingerprint("This viewer", viewer), top = 24)
            add(ui.button("Cancel", Style.PLAIN, action = cancel), top = 24)
        })

    fun confirm(
        title: String, detail: String, destructive: String, dismiss: () -> Unit,
        cancel: String = "Cancel", action: () -> Unit,
    ): View = ui.page(heading(title, detail).apply {
        add(ui.button(cancel, Style.PRIMARY, action = dismiss), top = 24)
        add(ui.button(destructive, Style.DANGER, action = action), top = 10)
    })

    fun message(title: String, detail: String, button: String? = null, action: () -> Unit = {}): View =
        ui.page(heading(title, detail).apply {
            if (button != null) add(ui.button(button, action = action), top = 24)
        })
}
