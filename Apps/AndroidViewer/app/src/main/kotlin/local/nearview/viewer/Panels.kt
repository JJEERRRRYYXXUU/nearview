package local.nearview.viewer

import android.graphics.Typeface
import android.view.View
import android.view.ViewGroup
import android.view.inputmethod.EditorInfo
import android.widget.ArrayAdapter
import android.widget.SeekBar
import android.widget.Spinner

internal class Panels(
    private val screen: SessionScreen,
    private val current: () -> List<Macro>,
    private val persist: (List<Macro>, (Boolean) -> Unit) -> Unit,
) {
    private val ui = screen.ui
    private val c = ui.colors
    private val context = ui.context
    private var back: (() -> Unit)? = null

    private var showingAudio = false

    fun audioOff() {
        if (showingAudio && screen.editing) audio(false, true, 0) { _, _ -> }
    }

    fun back() {
        showingAudio = false
        val action = back
        if (action != null) action() else screen.dismiss()
    }

    fun audio(available: Boolean, mute: Boolean, level: Int, change: (Boolean, Int) -> Unit) {
        showingAudio = true
        back = screen::dismiss
        val body = ui.body()
        if (available) {
            var muted = mute
            var volume = level
            body.add(ui.check("Mute host audio", muted) {
                muted = it
                change(muted, volume)
            })
            fun volumeLabel() = "Volume · $volume%"
            val status = ui.label(volumeLabel(), 17, true)
            val bar = SeekBar(context).apply {
                id = View.generateViewId()
                max = 100
                progress = volume
                minimumHeight = ui.dp(48)
                contentDescription = "Host audio volume, $volume percent"
                setOnSeekBarChangeListener(object : SeekBar.OnSeekBarChangeListener {
                    override fun onProgressChanged(slider: SeekBar, value: Int, fromUser: Boolean) {
                        if (!fromUser) return
                        volume = value
                        status.text = volumeLabel()
                        contentDescription = "Host audio volume, $value percent"
                        change(muted, volume)
                    }
                    override fun onStartTrackingTouch(slider: SeekBar) = Unit
                    override fun onStopTrackingTouch(slider: SeekBar) = Unit
                })
            }
            status.labelFor = bar.id
            body.add(status, top = 24)
            body.add(bar, height = ui.dp(56))
            body.add(ui.label("Volume changes apply only to this device.", 15, color = c.quiet), top = 8)
        } else {
            body.add(ui.label("No host audio", 22, true))
            body.add(ui.label("Enable audio on both devices before connecting. Video can continue without sound.",
                16, color = c.quiet), top = 12)
        }
        screen.sheet("Sound", ui.page(body), ::back)
    }

    fun list() {
        back = screen::dismiss
        val values = current()
        val body = ui.body()
        body.add(ui.label("Shortcuts and snippets", 23, true))
        body.add(ui.label("Saved only on this device. Running a macro requires host approval.", 16, color = c.quiet), top = 6)
        for ((index, value) in values.withIndex()) {
            val kind = if (value.snippet) "Snippet" else "Shortcut"
            body.add(ui.button(value.label, hint = "Edit $kind, " + value.label) { editor(index) }, top = 12)
        }
        if (values.size < Macro.LIMIT) {
            body.add(ui.button("Add macro", Style.PRIMARY) { editor(null) }, top = 20)
        }
        screen.sheet("Macros", ui.page(body), ::back)
    }

    private fun editor(index: Int?) {
        back = ::list
        val values = current().toMutableList()
        val old = index?.let { values[it] }
        val name = ui.field("Macro name", "Name", 56).apply { setText(old?.label.orEmpty()) }
        val text = ui.field("Snippet", "Text to type", 512).apply {
            typeface = Typeface.MONOSPACE
            setText(old?.text.orEmpty())
            imeOptions = EditorInfo.IME_ACTION_DONE or EditorInfo.IME_FLAG_NO_EXTRACT_UI or
                EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING
        }
        val keys = shortcutKeys.toList()
        val key = Spinner(context).apply {
            id = View.generateViewId()
            minimumHeight = ui.dp(52)
            setPopupBackgroundDrawable(android.graphics.drawable.ColorDrawable(c.panel))
            backgroundTintList = android.content.res.ColorStateList.valueOf(c.quiet)
            adapter = object : ArrayAdapter<String>(
                context, android.R.layout.simple_spinner_dropdown_item, keys.map { it.first },
            ) {
                private fun option(position: Int) = ui.label(keys[position].first, 17, true).apply {
                    minimumHeight = ui.dp(48)
                    gravity = android.view.Gravity.CENTER_VERTICAL
                    setPadding(ui.dp(10), ui.dp(6), ui.dp(10), ui.dp(6))
                }
                override fun getView(position: Int, recycled: View?, parent: ViewGroup): View = option(position)
                override fun getDropDownView(position: Int, recycled: View?, parent: ViewGroup): View = option(position)
            }
            setSelection(keys.indexOfFirst { it.second == old?.key }.coerceAtLeast(0))
            contentDescription = "Shortcut key"
            isSaveEnabled = false
        }
        val controls = modifiers.map { (title, code) ->
            code to ui.check(title, old?.mods?.contains(code) == true)
        }
        val shortcut = ui.column().apply {
            ui.labeled(this, "Shortcut key", key)
            add(ui.label("Modifiers", 15, true), top = 14)
            val row = ui.row()
            controls.forEach { (_, box) -> row.add(box, WRAP, start = 6) }
            add(ui.horizontal(row), top = 4)
        }
        val snippet = ui.column().apply {
            ui.labeled(this, "Snippet", text)
            add(ui.label("One line, up to 512 UTF-8 bytes. Enter is never appended.", 15, color = c.quiet), top = 6)
        }
        fun select(useText: Boolean) {
            snippet.visibility = if (useText) View.VISIBLE else View.GONE
            shortcut.visibility = if (useText) View.GONE else View.VISIBLE
        }
        select(old?.snippet != false)
        val toggle = ui.check("Type a text snippet", old?.snippet != false, ::select)
        val notice = ui.label("", 15, color = c.danger).apply {
            visibility = View.GONE
            accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_ASSERTIVE
        }
        var saving = false
        fun error(message: String) {
            notice.visibility = View.VISIBLE
            notice.text = message
        }
        fun update(next: List<Macro>) {
            if (saving) return
            saving = true
            persist(next) { ok ->
                saving = false
                if (ok) list() else error("Couldn’t save. Check device storage.")
            }
        }
        fun save() {
            val label = name.text.toString().trim()
            val macro = try {
                if (toggle.isChecked) Macro(label, text = text.text.toString()) else {
                    val mods = controls.filter { it.second.isChecked }.map { it.first }
                    Macro(label, key = keys[key.selectedItemPosition].second, mods = mods)
                }
            } catch (_: IllegalArgumentException) {
                error("Use a name of 1–28 characters and a valid shortcut or a short, single-line snippet.")
                return
            }
            val next = values.toMutableList()
            if (index == null) next.add(macro) else next[index] = macro
            update(next)
        }
        val body = ui.body().apply {
            ui.labeled(this, "Macro name", name)
            add(toggle, top = 12)
            add(snippet)
            add(shortcut)
            add(notice, top = 10)
            add(ui.button("Save macro", Style.PRIMARY, action = ::save), top = 24)
            if (old != null) {
                val remove = ui.button("Delete macro", Style.DANGER) {}
                remove.setOnClickListener {
                    val confirmation = "Confirm deletion"
                    remove.text = confirmation
                    remove.contentDescription = confirmation
                    remove.setOnClickListener { update(values.filterIndexed { i, _ -> i != index }) }
                }
                add(remove, top = 12)
            }
        }
        screen.sheet(if (old == null) "New macro" else "Edit macro", ui.page(body), ::back)
    }
}
