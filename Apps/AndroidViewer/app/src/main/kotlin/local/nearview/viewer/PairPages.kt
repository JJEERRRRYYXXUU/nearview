package local.nearview.viewer

import android.content.res.ColorStateList
import android.graphics.Typeface
import android.text.InputType
import android.view.View
import android.view.inputmethod.EditorInfo
import android.widget.RadioButton
import android.widget.RadioGroup
import local.nearview.core.InvitationPreview
import local.nearview.core.Peer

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

    fun welcome(
        viewer: String, message: String?, scan: () -> Unit, paste: () -> Unit, manual: () -> Unit,
    ): View = ui.page(heading("Pair a Mac",
        "Open Nearview Host on your Mac. Choose Pair, then scan its QR code on this phone.").apply {
        message?.let { add(notice(it), top = 16) }
        add(ui.button("Scan QR code", Style.PRIMARY, action = scan), top = 26)
        add(ui.button("Enter pairing code", action = paste), top = 10)
        add(ui.button("Enter host details", Style.PLAIN, action = manual), top = 4)
        add(ui.separator(), height = ui.dp(1), top = 24)
        add(ui.fingerprint("This viewer", viewer), top = 24)
        add(ui.label("Compare this fingerprint on the Mac before approving the pairing.", 15, color = c.quiet), top = 10)
    })

    fun entry(manual: Boolean, back: () -> Unit, submit: (String, String, String) -> Boolean): View {
        val address = ui.field("Mac address", "Private IP or hostname", 253)
        val port = ui.field("Port", "49514", 5).apply {
            inputType = InputType.TYPE_CLASS_NUMBER
            setText("49514")
            setSelectAllOnFocus(true)
        }
        val code = if (manual) ui.field("Mac fingerprint", "Eight groups of four characters", 96)
            else ui.field("Pairing code", "nearview://pair/…", 2800, true)
        val title = if (manual) "Enter host details" else "Enter pairing code"
        val help = if (manual) "Use the address and fingerprint shown by Nearview Host. Add this viewer’s fingerprint on the Mac."
            else "Paste the one-time code shown by Nearview Host. A code expires after two minutes."
        val error = notice("").apply { visibility = View.GONE }
        val send = {
            if (!submit(address.text.toString().trim(), port.text.toString().trim(), code.text.toString().trim())) {
                error.text = if (manual) "Check the private address, port and Mac fingerprint."
                    else "This code is invalid or expired. Request a new code on the Mac."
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
                ui.labeled(this, "Mac address", address)
                ui.labeled(this, "Port", port)
                code.typeface = Typeface.MONOSPACE
            }
            ui.labeled(this, if (manual) "Mac fingerprint" else "Pairing code", code)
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
            "Check both codes on the Mac. Only continue if every group matches.", cancel).apply {
            if (addresses.size > 1) ui.labeled(this, "Mac address", target)
            else add(ui.label(addresses.first(), 17, true), top = 18)
            add(ui.label("UDP port " + offer.port, 15, color = c.quiet), top = 4)
            add(ui.fingerprint("Mac", offer.fingerprint), top = 16)
            add(ui.fingerprint("This viewer", viewer), top = 12)
            add(ui.button(if (scanned) "Codes match · Request pairing" else "Codes match · Save Mac",
                Style.PRIMARY) { approve(selected) }, top = 22)
            add(ui.button("Cancel", Style.PLAIN, action = cancel), top = 6)
        })
    }

    fun paired(
        peer: Peer, message: String?, sound: Boolean, allowHevc: Boolean,
        connect: (Boolean, Boolean) -> Unit, forget: () -> Unit,
    ): View {
        val soundCheck = ui.check("Play Mac audio", sound)
        val hevcCheck = ui.check("Allow HEVC when available", allowHevc)
        return ui.page(heading("Paired Mac", "Choose Start Sharing on the Mac. You’ll connect in View Only.").apply {
            message?.let { add(notice(it), top = 12) }
            add(ui.label(peer.address, 21, true), top = 20)
            add(ui.label("Private connection · Port " + peer.port, 15, color = c.quiet), top = 2)
            add(ui.fingerprint("Mac fingerprint", peer.fingerprint), top = 16)
            add(soundCheck, top = 14)
            add(hevcCheck, top = 2)
            add(ui.button("Connect in View Only", Style.PRIMARY) {
                connect(soundCheck.isChecked, hevcCheck.isChecked)
            }, top = 18)
            add(ui.label("Control requires a separate approval on the Mac.", 15, color = c.quiet), top = 12)
            add(ui.button("Forget Mac", Style.PLAIN, action = forget), top = 16)
        })
    }

    fun waitForApproval(viewer: String, cancel: () -> Unit): View =
        ui.page(heading("Approve on your Mac", "Compare this fingerprint with the viewer shown on the Mac.").apply {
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
