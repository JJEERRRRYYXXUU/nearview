package local.nearview.viewer

import android.app.Activity
import android.content.Context
import android.content.res.ColorStateList
import android.content.res.Configuration
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Rect
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.graphics.drawable.RippleDrawable
import android.text.InputFilter
import android.text.InputType
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.view.inputmethod.EditorInfo
import android.widget.Button
import android.widget.CheckBox
import android.widget.EditText
import android.widget.FrameLayout
import android.widget.HorizontalScrollView
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import kotlin.math.roundToInt

internal const val MATCH = ViewGroup.LayoutParams.MATCH_PARENT
internal const val WRAP = ViewGroup.LayoutParams.WRAP_CONTENT
internal fun Context.dp(d: Int) = (resources.displayMetrics.density * d).roundToInt()

// The window width determines the grid. A tablet in a narrow split still
// defaults to Fit and advertises its own form, never its display identity.
internal fun Context.tabletDisplay(): Boolean {
    if (resources.configuration.smallestScreenWidthDp >= 600) return true
    if (this !is Activity || android.os.Build.VERSION.SDK_INT < 30) return false
    val bounds = windowManager.maximumWindowMetrics.bounds
    return minOf(bounds.width(), bounds.height()) >= dp(600)
}

internal class Palette(context: Context) {
    val dark = context.resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK == Configuration.UI_MODE_NIGHT_YES
    private fun tone(light: String, night: String) = Color.parseColor(if (dark) night else light)
    val canvas = Color.rgb(14, 17, 23)
    val base = tone("#F7F9FC", "#0E1117")
    val panel = tone("#FFFFFF", "#161B24")
    val ink = tone("#111C30", "#F2F6FC")
    val quiet = tone("#495972", "#B4C2D8")
    val edge = tone("#CAD4E3", "#3A4656")
    val key = tone("#E9EFF8", "#273447")
    val action = tone("#064FB9", "#A1C5FF")
    val primary = Color.rgb(18, 87, 201)
    val live = tone("#09623D", "#73DFAD")
    val liveSurface = tone("#E1F5EC", "#123B30")
    val danger = tone("#AC1F2B", "#FFB0AB")
    val dangerSurface = tone("#FCE8E8", "#492326")
    val warning = tone("#8D4800", "#FFCB79")
    val ripple = tone("#21004190", "#30FFFFFF")
}

internal enum class Style { PRIMARY, SECONDARY, PLAIN, DANGER, KEY }

internal class Ui(val context: Context) {
    val colors = Palette(context)
    fun dp(n: Int) = context.dp(n)
    fun shape(color: Int, radius: Int = 12, stroke: Int? = null) = GradientDrawable().apply {
        cornerRadius = dp(radius).toFloat()
        setColor(color)
        if (stroke != null) setStroke(dp(1), stroke)
    }

    fun column() = LinearLayout(context).apply { orientation = LinearLayout.VERTICAL }
    fun row() = LinearLayout(context).apply {
        orientation = LinearLayout.HORIZONTAL
        gravity = Gravity.CENTER_VERTICAL
    }

    fun label(value: String, sp: Int = 16, bold: Boolean = false, color: Int = colors.ink) = TextView(context).apply {
        text = value
        textSize = sp.toFloat()
        setTextColor(color)
        if (bold) typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
        setLineSpacing(0f, 1.07f)
        includeFontPadding = true
        if (bold && sp >= 20) isAccessibilityHeading = true
    }

    fun style(view: Button, style: Style, selected: Boolean = false) {
        val background = when {
            selected || style == Style.PRIMARY -> colors.primary
            style == Style.SECONDARY -> colors.panel
            style == Style.DANGER -> colors.dangerSurface
            style == Style.KEY -> colors.key
            else -> Color.TRANSPARENT
        }
        val foreground = when {
            selected || style == Style.PRIMARY -> Color.WHITE
            style == Style.DANGER -> colors.danger
            style == Style.KEY -> colors.ink
            else -> colors.action
        }
        val border = if (!selected && style == Style.SECONDARY) colors.edge else null
        view.background = RippleDrawable(ColorStateList.valueOf(colors.ripple), shape(background, 12, border), shape(Color.WHITE))
        view.setTextColor(foreground)
        view.isSelected = selected
        view.paintFlags = if (selected) view.paintFlags or Paint.UNDERLINE_TEXT_FLAG
            else view.paintFlags and Paint.UNDERLINE_TEXT_FLAG.inv()
    }

    fun button(value: String, kind: Style = Style.SECONDARY, hint: String = value, action: () -> Unit) =
        Button(context).apply {
            isAllCaps = false
            text = value
            contentDescription = hint
            textSize = if (kind == Style.KEY || kind == Style.PLAIN) 15f else 16f
            typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
            letterSpacing = 0f
            stateListAnimator = null
            elevation = 0f
            setMinWidth(dp(48))
            minimumWidth = dp(48)
            setMinHeight(dp(if (kind == Style.PRIMARY) 56 else 48))
            minimumHeight = dp(if (kind == Style.PRIMARY) 56 else 48)
            val horizontal = if (kind == Style.KEY || kind == Style.PLAIN) 10 else 16
            setPadding(dp(horizontal), dp(8), dp(horizontal), dp(8))
            style(this, kind)
            setOnClickListener { action() }
        }

    fun field(title: String, placeholder: String, limit: Int, masked: Boolean = false) = EditText(context).apply {
        id = View.generateViewId()
        hint = placeholder
        contentDescription = title
        isSingleLine = true
        inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS or
            if (masked) InputType.TYPE_TEXT_VARIATION_PASSWORD else InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD
        imeOptions = EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING or EditorInfo.IME_FLAG_NO_EXTRACT_UI or EditorInfo.IME_ACTION_NEXT
        importantForAutofill = View.IMPORTANT_FOR_AUTOFILL_NO
        isSaveEnabled = false
        setTextColor(colors.ink)
        setHintTextColor(colors.quiet)
        setPadding(dp(14), dp(12), dp(14), dp(12))
        textSize = 16f
        minimumHeight = dp(54)
        filters = arrayOf(InputFilter.LengthFilter(limit))
        fun restyle(focused: Boolean) {
            background = shape(colors.panel, 12, if (focused) colors.action else colors.edge)
        }
        restyle(false)
        setOnFocusChangeListener { _, focused -> restyle(focused) }
    }

    fun labeled(parent: LinearLayout, title: String, field: View) {
        parent.add(label(title, 15, true).apply { labelFor = field.id }, top = 18)
        parent.add(field, top = 6)
    }

    fun check(value: String, selected: Boolean, changed: (Boolean) -> Unit = {}) = CheckBox(context).apply {
        text = value
        textSize = 16f
        minimumHeight = dp(48)
        setTextColor(colors.ink)
        buttonTintList = ColorStateList.valueOf(colors.action)
        setPadding(dp(6), dp(4), dp(4), dp(4))
        isChecked = selected
        setOnCheckedChangeListener { _, enabled -> changed(enabled) }
    }

    fun scanner(content: View): View = object : FrameLayout(context) {
        init {
            addView(content, LayoutParams(MATCH, MATCH, Gravity.CENTER))
            clipToOutline = true
        }
        override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
            val width = MeasureSpec.getSize(widthMeasureSpec)
            val height = MeasureSpec.getSize(heightMeasureSpec)
            val expanded = width >= dp(600)
            content.layoutParams.width = if (expanded) minOf(width - dp(40), dp(552)) else MATCH
            content.layoutParams.height = if (expanded && height >= dp(420)) minOf(height - dp(40), dp(720)) else MATCH
            super.onMeasure(widthMeasureSpec, heightMeasureSpec)
        }
    }

    fun page(content: LinearLayout): View {
        val center = object : FrameLayout(context) {
            override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
                val available = MeasureSpec.getSize(widthMeasureSpec)
                val wide = available >= dp(600)
                (content.layoutParams as FrameLayout.LayoutParams).apply {
                    width = minOf(available, dp(568))
                    gravity = if (wide) Gravity.CENTER else Gravity.TOP or Gravity.CENTER_HORIZONTAL
                }
                super.onMeasure(widthMeasureSpec, heightMeasureSpec)
            }
        }.apply {
            addView(content, FrameLayout.LayoutParams(MATCH, WRAP, Gravity.TOP or Gravity.CENTER_HORIZONTAL))
        }
        return object : ScrollView(context) {
            private val focusBounds = Rect()
            override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) {
                // ScrollView normally starts a delayed scroll to the caret.
                // On an IME resize that would override the whole-field
                // correction below on the very next draw.
                val smooth = isSmoothScrollingEnabled
                if (h < oldh && findFocus() is EditText) isSmoothScrollingEnabled = false
                try {
                    super.onSizeChanged(w, h, oldw, oldh)
                } finally {
                    isSmoothScrollingEnabled = smooth
                }
            }
            override fun onLayout(changed: Boolean, left: Int, top: Int, right: Int, bottom: Int) {
                super.onLayout(changed, left, top, right, bottom)
                // The keyboard can resize a landscape editor without moving
                // focus. Keep the whole field below the fixed panel header.
                val field = findFocus() as? EditText ?: return
                if (field.height in 1..height) {
                    field.getDrawingRect(focusBounds)
                    offsetDescendantRectToMyCoords(field, focusBounds)
                    val gap = minOf(dp(4), (height - field.height) / 2)
                    val lower = focusBounds.bottom - height + gap
                    val upper = focusBounds.top - gap
                    if (lower <= upper) scrollTo(0, scrollY.coerceIn(lower, upper))
                }
            }
        }.apply {
            isFillViewport = true
            setBackgroundColor(colors.base)
            addView(center, FrameLayout.LayoutParams(MATCH, WRAP))
        }
    }

    fun body() = column().apply { setPadding(dp(22), dp(18), dp(22), dp(28)) }
    fun separator() = View(context).apply { setBackgroundColor(colors.edge) }
    fun horizontal(content: View) = HorizontalScrollView(context).apply {
        isHorizontalScrollBarEnabled = true
        isFillViewport = true
        addView(content, FrameLayout.LayoutParams(WRAP, WRAP))
    }

    fun brand(): View = row().apply {
        add(Emblem(context), dp(38), dp(38))
        add(label("Nearview", 21, true), width = WRAP, start = 12)
    }

    fun fingerprint(title: String, code: String): View = column().apply {
        background = shape(colors.panel, 16, colors.edge)
        setPadding(dp(16), dp(14), dp(16), dp(14))
        add(label(title, 14, true, colors.quiet))
        val value = label(code.split(" ").chunked(4).joinToString("\n") { it.joinToString(" ") }, 18).apply {
            typeface = Typeface.MONOSPACE
            layoutDirection = View.LAYOUT_DIRECTION_LTR
            textDirection = View.TEXT_DIRECTION_LTR
            contentDescription = "$title, " + code.replace(" ", "").toList().joinToString(" ")
            setTextIsSelectable(false)
            isSaveEnabled = false
        }
        add(value, top = 6)
    }
}

internal fun LinearLayout.add(
    view: View, width: Int = MATCH, height: Int = WRAP, weight: Float = 0f, top: Int = 0, start: Int = 0,
) {
    addView(view, LinearLayout.LayoutParams(width, height, weight).apply {
        topMargin = context.dp(top)
        marginStart = context.dp(start)
    })
}

internal class Emblem(context: Context) : View(context) {
    private val pen = Paint(Paint.ANTI_ALIAS_FLAG)
    init { importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO }
    override fun onDraw(canvas: Canvas) {
        canvas.save()
        canvas.scale(width / 48f, height / 48f)
        pen.style = Paint.Style.FILL
        pen.color = Color.rgb(18, 90, 218)
        canvas.drawRoundRect(0f, 0f, 48f, 48f, 12f, 12f, pen)
        pen.style = Paint.Style.STROKE
        pen.color = Color.WHITE
        pen.strokeWidth = 2.6f
        pen.strokeCap = Paint.Cap.ROUND
        canvas.drawRoundRect(7f, 10f, 35f, 30f, 3f, 3f, pen)
        canvas.drawLine(20f, 30f, 20f, 35f, pen)
        canvas.drawLine(14f, 35f, 24f, 35f, pen)
        pen.style = Paint.Style.FILL
        pen.color = Color.rgb(18, 90, 218)
        canvas.drawRoundRect(25f, 17f, 44f, 43f, 7f, 7f, pen)
        pen.style = Paint.Style.STROKE
        pen.color = Color.WHITE
        canvas.drawRoundRect(29f, 21f, 40f, 39f, 2f, 2f, pen)
        canvas.drawLine(34f, 35f, 35f, 35f, pen)
        canvas.restore()
    }
}
