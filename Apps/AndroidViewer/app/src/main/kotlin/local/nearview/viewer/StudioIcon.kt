package local.nearview.viewer

import androidx.compose.material3.Icon
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.graphics.vector.PathParser
import androidx.compose.ui.unit.dp

/** Original line symbols on the Material 24 dp grid. The adjacent text
 * names the action for both touch and TalkBack. No assets are downloaded. */
internal enum class Glyph(private val path: String) {
    PC("M4 5 L20 3 V21 L4 19 Z M12 4 V20 M4 12 H20"),
    TERMINAL("M3 5 H21 V19 H3 Z M7 9 L10 12 L7 15 M13 15 H17"),
    COMPUTER("M4 5 H20 V17 H4 Z M2 20 H22"),
    MAC("M5 4 H19 Q22 4 22 7 V15 Q22 18 19 18 H5 Q2 18 2 15 V7 Q2 4 5 4 Z M8 21 H16 M12 18 V21"),
    SCAN("M3 8 V4 Q3 3 4 3 H8 M16 3 H20 Q21 3 21 4 V8 M21 16 V20 Q21 21 20 21 H16 M8 21 H4 Q3 21 3 20 V16" +
        "M7 7 H10 V10 H7 Z M14 7 H17 V10 H14 Z M7 14 H10 V17 H7 Z M14 14 H17 V17 M14 17 H14.1"),
    CLIPBOARD("M9 5 H6 Q4 5 4 7 V19 Q4 21 6 21 H18 Q20 21 20 19 V7 Q20 5 18 5 H15" +
        "M9 3 H15 V7 H9 Z M8 12 H16 M8 16 H13"),
    CONNECT("M4 4 H19 Q21 4 21 6 V16 Q21 18 19 18 H11 M17 21 H11 M14 18 V21 M2 16 L12 7 M5 7 H12 V14"),
    VERIFY("M12 2 L20 5 V11 Q20 18 12 22 Q4 18 4 11 V5 Z M8.5 11.5 L11 14 L16 9"),
    CONTROL("M4 3 L20 10 L13.5 12.5 L18.5 18.5 L15.5 21 L10.5 15 L7 21 Z"),
    VIEW("M2 12Q12 -2 22 12Q12 26 2 12ZM9 12A3 3 0 1 1 15 12A3 3 0 1 1 9 12"),
    TRACKPAD("M5 4 H19 Q22 4 22 7 V17 Q22 20 19 20 H5 Q2 20 2 17 V7 Q2 4 5 4 Z M2 15 H22 M12 15 V20 M9 12 L14 7 M10 7 H14 V11"),
    TOUCH("M6 12 A6 6 0 1 1 16 12 M9 10 V19 L6 17 Q3.5 15.5 3 18 L8 22 H18 L20 15 Q20 13 12.5 12 V10 Q10.8 6.5 9 10 Z"),
    KEYBOARD("M5 5 H19 Q22 5 22 8 V16 Q22 19 19 19 H5 Q2 19 2 16 V8 Q2 5 5 5 Z M6 9 H6.1 M10 9 H10.1 M14 9 H14.1 M18 9 H18.1" +
        "M6 12 H6.1 M10 12 H10.1 M14 12 H14.1 M18 12 H18.1 M8 15 H16"),
    ZOOM("M4 9 V4 H9 M15 4 H20 V9 M20 15 V20 H15 M9 20 H4 V15 M8 12 H16 M12 8 V16"),
    FIT("M4 9 V4 H9 M15 4 H20 V9 M20 15 V20 H15 M9 20 H4 V15 M8 10 H16 V14 H8 Z"),
    ROTATE("M3.5 9 Q2.5 8 3.5 7 L7 3.5 Q8 2.5 9 3.5 L20.5 15 Q21.5 16 20.5 17 L17 20.5 Q16 21.5 15 20.5 Z" +
        "M13.5 2 Q20 3 22 10 L18.5 8 M22 10 L23 6 M10.5 22 Q4 21 2 14 L5.5 16 M2 14 L1 18"),
    COMMAND("M9 9 V6 A3 3 0 1 0 6 9 H18 A3 3 0 1 0 15 6 V18 A3 3 0 1 0 18 15 H6 A3 3 0 1 0 9 18 Z"),
    OPTION("M2 5 H7 L16 19 H22 M14 5 H22"),
    CONTROL_KEY("M3 16 L12 7 L21 16"),
    SHIFT("M3 12 L12 3 L21 12 H16 V21 H8 V12 Z"),
    LEFT("M10 5 L3 12 L10 19 M3 12 H21"),
    UP("M5 10 L12 3 L19 10 M12 3 V21"),
    DOWN("M5 14 L12 21 L19 14 M12 21 V3"),
    RIGHT("M14 5 L21 12 L14 19 M21 12 H3"),
    MORE("M3 12 A1.5 1.5 0 1 1 6 12 A1.5 1.5 0 1 1 3 12 M10.5 12 A1.5 1.5 0 1 1 13.5 12 A1.5 1.5 0 1 1 10.5 12" +
        "M18 12 A1.5 1.5 0 1 1 21 12 A1.5 1.5 0 1 1 18 12"),
    QUALITY("M3 7 H10 M14 7 H21 M3 17 H6 M10 17 H21 M10 4 H14 V10 H10 Z M6 14 H10 V20 H6 Z"),
    AUDIO("M3 9 H7 L12 5 V19 L7 15 H3 Z M16 9 Q19 12 16 15 M19 6 Q25 12 19 18"),
    STATS("M3 20 H21 M6 16 V12 M12 16 V5 M18 16 V9"),
    REPORT("M5 3 H14 L19 8 V21 H5 Z M14 3 V8 H19 M9 12 H15 M9 16 H13"),
    KEYS("M7 6 L2 12 L7 18 M17 6 L22 12 L17 18 M14 4 L10 20"),
    DISCONNECT("M11 4 H5 Q3 4 3 6 V18 Q3 20 5 20 H11 M9 12 H21 M16 7 L21 12 L16 17");

    val vector: ImageVector by lazy {
        ImageVector.Builder(name, 24.dp, 24.dp, 24f, 24f)
            .addPath(pathData = PathParser().parsePathString(path).toNodes(),
                stroke = SolidColor(Color.Black), strokeLineWidth = 1.85f,
                strokeLineCap = StrokeCap.Round, strokeLineJoin = StrokeJoin.Round)
            .build()
    }
}

@Composable
internal fun StudioIcon(glyph: Glyph, modifier: Modifier = Modifier) {
    Icon(glyph.vector, null, modifier)
}
