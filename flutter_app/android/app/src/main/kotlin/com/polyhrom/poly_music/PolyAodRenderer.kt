package com.polyhrom.poly_music

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.BitmapShader
import android.graphics.BlurMaskFilter
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.LinearGradient
import android.graphics.Matrix
import android.graphics.Paint
import android.graphics.Path
import android.graphics.PorterDuff
import android.graphics.PorterDuffXfermode
import android.graphics.RadialGradient
import android.graphics.Rect
import android.graphics.RectF
import android.graphics.Shader
import android.graphics.Typeface
import android.os.SystemClock
import android.text.TextPaint
import android.text.TextUtils
import io.flutter.FlutterInjector
import org.json.JSONObject
import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.atan2
import kotlin.math.cos
import kotlin.math.floor
import kotlin.math.hypot
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow
import kotlin.math.roundToInt
import kotlin.math.sin
import kotlin.math.sqrt

data class AodSnapshot(
    val mode: String = "dotMatrix",
    val logoVariant: String = "classic",
    val tint: String = "theme",
    val smartPixels: String = "balanced50",
    val accentColor: Int = 0xFFCBBEFF.toInt(),
    val showClock: Boolean = true,
    val showLyrics: Boolean = true,
    val showControls: Boolean = false,
    val vinylCoverInTrack: Boolean = false,
    val brightness: Float = 0.12f,
    val iconStyle: String = "d",
    val iconColor: String = "violet",
    val playing: Boolean = false,
    val title: String = "",
    val artist: String = "",
    val durationSec: Int = 0,
    val positionSec: Int = 0,
    val positionUpdatedAtMs: Long = 0L,
    val liked: Boolean = false,
    val lyricLine1: String = "",
    val lyricLine2: String = "",
    val displayName: String = "Poly Music",
    val username: String = "",
    val statusBadge: String = "",
    val tester: Boolean = false,
    val streak: Int = 0,
    val hours: String = "0",
    val coverPath: String = "",
    val avatarPath: String = "",
    val lang: String = "ru",
) {
    fun livePositionSec(nowMs: Long = System.currentTimeMillis()): Int {
        if (!playing || positionUpdatedAtMs <= 0L) return max(0, positionSec)
        val elapsed = ((nowMs - positionUpdatedAtMs) / 1000L).toInt().coerceAtLeast(0)
        val raw = positionSec + elapsed
        return if (durationSec > 0) raw.coerceIn(0, durationSec) else max(0, raw)
    }
}

data class DreamHitRegions(
    val prevRect: RectF? = null,
    val playRect: RectF? = null,
    val nextRect: RectF? = null,
    val likeRect: RectF? = null,
)

object PolyAodRenderer {
    const val PREFS_NAME = "poly_aod_state"
    const val KEY_STATE_JSON = "state_json"

    @Volatile
    private var cachedTypeface: Typeface? = null

    @Volatile
    private var cachedCoverPath: String = ""
    @Volatile
    private var cachedCoverMtime: Long = -1L
    @Volatile
    private var cachedCoverBitmap: Bitmap? = null

    @Volatile
    private var cachedAvatarPath: String = ""
    @Volatile
    private var cachedAvatarMtime: Long = -1L
    @Volatile
    private var cachedAvatarBitmap: Bitmap? = null

    @Volatile
    private var cachedIconKey: String = ""
    @Volatile
    private var cachedIconBitmap: Bitmap? = null

    private val rainbowColors = intArrayOf(
        0xFFFF5C9A.toInt(),
        0xFFFF983D.toInt(),
        0xFFFFE066.toInt(),
        0xFF4BE3A2.toInt(),
        0xFF54C7FF.toInt(),
        0xFF9C7BFF.toInt(),
        0xFFFF5C9A.toInt(),
    )

    private val starPoints = floatArrayOf(
        80.9f, 54.2f,
        66.7f, 59.5f,
        85.1f, 70.8f,
        63.3f, 69.8f,
        66.1f, 84.6f,
        55.9f, 71.1f,
        54.3f, 84.9f,
        48.5f, 74.0f,
        25.8f, 94.1f,
        40.5f, 66.0f,
        16.8f, 78.6f,
        34.3f, 59.7f,
        23.6f, 53.4f,
        35.4f, 51.1f,
        25.4f, 40.6f,
        41.4f, 45.6f,
        32.6f, 12.4f,
        48.1f, 40.8f,
        56.0f, 15.7f,
        58.3f, 39.1f,
        70.4f, 24.3f,
        63.8f, 44.8f,
        79.9f, 36.7f,
        66.4f, 53.3f,
    )

    private val canonicalLogoPath: Path by lazy { buildCanonicalLogoPath() }

    private fun buildCanonicalLogoPath(): Path {
        val star = Path()
        star.moveTo(starPoints[0], starPoints[1])
        var i = 2
        while (i < starPoints.size) {
            star.lineTo(starPoints[i], starPoints[i + 1])
            i += 2
        }
        star.close()

        val circle = Path().apply {
            addCircle(52f, 56f, 17f, Path.Direction.CW)
        }
        val body = Path()
        body.op(star, circle, Path.Op.UNION)

        val eye = Path().apply {
            moveTo(38f, 58f)
            quadTo(52f, 40f, 66f, 56f)
            quadTo(52f, 50f, 38f, 58f)
            close()
        }
        val withCutout = Path()
        withCutout.op(body, eye, Path.Op.DIFFERENCE)

        val pupil = Path().apply {
            addCircle(54f, 53f, 3.2f, Path.Direction.CW)
        }
        val result = Path()
        result.op(withCutout, pupil, Path.Op.UNION)
        result.offset(-9f, -11f)
        return result
    }

    // ═══════════════════════════════════════════════════════════════════════════
    // HARDWARE PRESETS ENGINE:
    //   1) "dotMatrix"     — 79×147 Addressable Micro-LED Matrix (2-pass eyelid-safe Poly Star)
    //   2) "zoetropeVinyl" — 1536×1536 Cached Static Lithography Plate + 34.8 RPM / 20Hz Strobe
    // ═══════════════════════════════════════════════════════════════════════════

    private const val ICON_CX = 52.0f
    private const val ICON_CY = 55.5f
    private const val POLY_VERTEX_COUNT = 24
    private val polyPolarA = FloatArray(POLY_VERTEX_COUNT)
    private val polyPolarR = FloatArray(POLY_VERTEX_COUNT)

    private const val DM_COLS = 79
    private const val DM_ROWS = 147
    private const val STAR_GRID = 65
    private const val MINI_STAR_GRID = 27
    private val dotMatrixLock = Any()
    private val dmGrid = FloatArray(DM_COLS * DM_ROWS)
    private val dmWhiteMask = BooleanArray(DM_COLS * DM_ROWS)
    private val starBitmap: Bitmap = Bitmap.createBitmap(STAR_GRID, STAR_GRID, Bitmap.Config.ARGB_8888)
    private val starCanvas: Canvas = Canvas(starBitmap)
    private val starPixels = IntArray(STAR_GRID * STAR_GRID)
    private val starAlpha = FloatArray(STAR_GRID * STAR_GRID)
    private val dmStarWorkPath = Path()
    private val dmStarEyePath = Path()
    private val dmStarFillPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.FILL }
    private val dmUnlitPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.FILL
        color = 0xFF0C0C12.toInt()
    }
    private val dmActivePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.FILL
    }
    private val dstOutPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.FILL
        color = Color.BLACK
        xfermode = PorterDuffXfermode(PorterDuff.Mode.DST_OUT)
    }

    private var dmAnimSec: Float = 0f
    private var dmLastFrameNs: Long = 0L
    private var cachedTickerKey: String = ""
    private var cachedTickerCols: ByteArray = ByteArray(0)
    private var cachedClockMinute: Long = -1L
    private var cachedClockHhMm: String = "00:00"

    @Volatile
    private var cachedZoetropePlate: Bitmap? = null
    @Volatile
    private var cachedSideALabel: Bitmap? = null
    @Volatile
    private var cachedZoetropeAccent: Int = 0
    private val zoetropeLock = Any()

    @Volatile
    private var currentRpm: Float = 0f
    private var platterAngleRad: Double = 0.0
    private var strobeAngleRad: Double = 0.0
    private var strobeAccumSec: Float = 0f
    private var lastFrameNs: Long = 0L

    // Preallocated zero-GC drawing primitives for 60fps zoetrope disc composite
    private var cachedDiscRadius: Float = -1f
    private var cachedDiscAccent: Int = 0
    private val discBasePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.FILL }
    private val discSheenPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.FILL }
    private val plateBmpPaint = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG)
    private val coverBmpPaint = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG)
    private val discSpindlePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.FILL
        color = Color.BLACK
    }
    private val discSpindleRimPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        color = Color.argb(89, 255, 255, 255)
    }
    private val discRimPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE }
    private val discLblCollarPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE }
    private val zoetropeClockPaint = TextPaint(Paint.ANTI_ALIAS_FLAG).apply {
        typeface = Typeface.create("sans-serif-light", Typeface.NORMAL)
        color = Color.argb(235, 246, 245, 255)
        textAlign = Paint.Align.CENTER
    }
    private val zoetropeStatusPaint = TextPaint(Paint.ANTI_ALIAS_FLAG).apply {
        typeface = Typeface.create(Typeface.MONOSPACE, Typeface.BOLD)
        textAlign = Paint.Align.CENTER
        letterSpacing = 0.06f
    }
    private val discClipPath = Path()
    private val lblClipPath = Path()
    private val plateDstRect = RectF()
    private val lblDstRect = RectF()
    private val coverSrcRect = Rect()

    init {
        for (i in 0 until POLY_VERTEX_COUNT) {
            val dx = starPoints[i * 2] - ICON_CX
            val dy = starPoints[i * 2 + 1] - ICON_CY
            polyPolarA[i] = atan2(dy, dx)
            polyPolarR[i] = hypot(dx, dy) / 42.0f
        }
    }

    fun isZoetropeSpinning(): Boolean = currentRpm > 0.02f

    private fun currentHhMm(): String {
        val minuteBucket = System.currentTimeMillis() / 15_000L
        if (minuteBucket != cachedClockMinute) {
            cachedClockMinute = minuteBucket
            cachedClockHhMm = SimpleDateFormat("HH:mm", Locale.getDefault()).format(Date())
        }
        return cachedClockHhMm
    }

    private class MicroGlyph5(val width: Int, val rows: IntArray)

    private val font4x7: Map<Char, IntArray> = mapOf(
        '0' to intArrayOf(6, 9, 9, 9, 9, 9, 6),
        '1' to intArrayOf(2, 6, 2, 2, 2, 2, 7),
        '2' to intArrayOf(6, 9, 1, 2, 4, 8, 15),
        '3' to intArrayOf(14, 1, 2, 6, 1, 9, 6),
        '4' to intArrayOf(2, 6, 10, 9, 15, 1, 1),
        '5' to intArrayOf(15, 8, 14, 1, 1, 9, 6),
        '6' to intArrayOf(6, 8, 14, 9, 9, 9, 6),
        '7' to intArrayOf(15, 1, 2, 4, 4, 4, 4),
        '8' to intArrayOf(6, 9, 9, 6, 9, 9, 6),
        '9' to intArrayOf(6, 9, 9, 7, 1, 2, 12),
        ':' to intArrayOf(0, 2, 0, 0, 0, 2, 0),
        ' ' to intArrayOf(0, 0, 0, 0, 0, 0, 0),
    )

    private val glyphSpace5 = MicroGlyph5(4, intArrayOf(0, 0, 0, 0, 0))

    private val font5h: Map<Char, MicroGlyph5> by lazy {
        fun g4(r0: Int, r1: Int, r2: Int, r3: Int, r4: Int) =
            MicroGlyph5(4, intArrayOf(r0, r1, r2, r3, r4))
        fun g5(r0: Int, r1: Int, r2: Int, r3: Int, r4: Int) =
            MicroGlyph5(5, intArrayOf(r0, r1, r2, r3, r4))
        fun g3(r0: Int, r1: Int, r2: Int, r3: Int, r4: Int) =
            MicroGlyph5(3, intArrayOf(r0, r1, r2, r3, r4))
        fun g2(r0: Int, r1: Int, r2: Int, r3: Int, r4: Int) =
            MicroGlyph5(2, intArrayOf(r0, r1, r2, r3, r4))

        mapOf(
            // Latin A-Z (1-to-1 from poly_aod_showcase.html FONT_4X5)
            'A' to g4(6, 9, 15, 9, 9),
            'B' to g4(14, 9, 14, 9, 14),
            'C' to g4(7, 8, 8, 8, 7),
            'D' to g4(14, 9, 9, 9, 14),
            'E' to g4(15, 8, 14, 8, 15),
            'F' to g4(15, 8, 14, 8, 8),
            'G' to g4(7, 8, 11, 9, 7),
            'H' to g4(9, 9, 15, 9, 9),
            'I' to g4(7, 2, 2, 2, 7),
            'J' to g4(3, 1, 1, 9, 6),
            'K' to g4(9, 10, 12, 10, 9),
            'L' to g4(8, 8, 8, 8, 15),
            'M' to g4(9, 15, 15, 9, 9),
            'N' to g4(9, 13, 11, 9, 9),
            'O' to g4(6, 9, 9, 9, 6),
            'P' to g4(14, 9, 14, 8, 8),
            'Q' to g4(6, 9, 9, 11, 7),
            'R' to g4(14, 9, 14, 10, 9),
            'S' to g4(7, 8, 6, 1, 14),
            'T' to g4(15, 4, 4, 4, 4),
            'U' to g4(9, 9, 9, 9, 6),
            'V' to g4(9, 9, 9, 6, 6),
            'W' to g4(9, 9, 15, 15, 9),
            'X' to g4(9, 6, 6, 9, 9),
            'Y' to g4(9, 9, 6, 4, 4),
            'Z' to g4(15, 2, 4, 8, 15),
            // Digits 0-9
            '0' to g4(6, 9, 9, 9, 6),
            '1' to g4(2, 6, 2, 2, 7),
            '2' to g4(14, 1, 6, 8, 15),
            '3' to g4(14, 1, 6, 1, 14),
            '4' to g4(9, 9, 15, 1, 1),
            '5' to g4(15, 8, 14, 1, 14),
            '6' to g4(7, 8, 14, 9, 6),
            '7' to g4(15, 1, 2, 4, 4),
            '8' to g4(6, 9, 6, 9, 6),
            '9' to g4(6, 9, 7, 1, 14),
            // Full Russian Cyrillic А-Я + Ё (4x5 + 5x5 wide letters, strictly 5 diodes tall)
            'А' to g4(6, 9, 15, 9, 9),
            'Б' to g4(15, 8, 14, 9, 14),
            'В' to g4(14, 9, 14, 9, 14),
            'Г' to g4(15, 8, 8, 8, 8),
            'Д' to g5(14, 10, 10, 31, 17),
            'Е' to g4(15, 8, 14, 8, 15),
            'Ё' to g4(10, 15, 8, 14, 15),
            'Ж' to g5(21, 14, 31, 14, 21),
            'З' to g4(14, 1, 6, 1, 14),
            'И' to g5(17, 19, 21, 25, 17),
            'Й' to g5(21, 19, 21, 25, 17),
            'К' to g4(9, 10, 12, 10, 9),
            'Л' to g4(7, 5, 5, 5, 9),
            'М' to g5(17, 27, 21, 17, 17),
            'Н' to g4(9, 9, 15, 9, 9),
            'О' to g4(6, 9, 9, 9, 6),
            'П' to g4(15, 9, 9, 9, 9),
            'Р' to g4(14, 9, 14, 8, 8),
            'С' to g4(7, 8, 8, 8, 7),
            'Т' to g5(31, 4, 4, 4, 4),
            'У' to g4(9, 9, 7, 1, 14),
            'Ф' to g5(14, 21, 21, 14, 4),
            'Х' to g5(17, 10, 4, 10, 17),
            'Ц' to g5(18, 18, 18, 31, 1),
            'Ч' to g4(9, 9, 7, 1, 1),
            'Ш' to g5(21, 21, 21, 21, 31),
            'Щ' to g5(21, 21, 21, 31, 1),
            'Ъ' to g5(24, 8, 14, 9, 14),
            'Ы' to g5(17, 17, 29, 21, 29),
            'Ь' to g4(8, 8, 14, 9, 14),
            'Э' to g4(14, 1, 7, 1, 14),
            'Ю' to g5(22, 21, 29, 21, 22),
            'Я' to g4(7, 9, 7, 5, 9),
            // Punctuation & symbols
            ' ' to glyphSpace5,
            '-' to g4(0, 0, 6, 0, 0),
            '—' to g4(0, 0, 15, 0, 0),
            '–' to g4(0, 0, 6, 0, 0),
            '_' to g4(0, 0, 0, 0, 15),
            '·' to g4(0, 0, 2, 0, 0),
            '•' to g3(0, 2, 7, 2, 0),
            '.' to g2(0, 0, 0, 0, 2),
            ',' to g2(0, 0, 0, 1, 2),
            ':' to g2(0, 2, 0, 2, 0),
            ';' to g2(0, 2, 0, 1, 2),
            '!' to g2(2, 2, 2, 0, 2),
            '?' to g4(6, 9, 2, 0, 2),
            '/' to g4(1, 2, 4, 8, 8),
            '\\' to g4(8, 4, 2, 1, 1),
            '(' to g3(2, 4, 4, 4, 2),
            ')' to g3(4, 2, 2, 2, 4),
            '[' to g3(6, 4, 4, 4, 6),
            ']' to g3(6, 2, 2, 2, 6),
            '&' to g4(6, 9, 6, 10, 7),
            '+' to g3(0, 2, 7, 2, 0),
            '#' to g5(10, 31, 10, 31, 10),
            '%' to g5(25, 2, 4, 8, 19),
            '*' to g3(5, 2, 7, 2, 5),
            '\'' to g2(2, 2, 0, 0, 0),
            '’' to g2(2, 2, 0, 0, 0),
            '"' to g3(5, 5, 0, 0, 0),
            '«' to g3(2, 4, 2, 0, 0),
            '»' to g3(4, 2, 4, 0, 0),
            '♪' to g4(3, 2, 2, 6, 6),
            '♫' to g5(15, 9, 9, 27, 27),
        )
    }

    private fun ensureTickerColumns(rawTicker: String): ByteArray {
        val upper = rawTicker.uppercase(Locale.ROOT)
        if (upper == cachedTickerKey && cachedTickerCols.isNotEmpty()) {
            return cachedTickerCols
        }
        var totalCols = 0
        for (i in 0 until upper.length) {
            val g = font5h[upper[i]] ?: glyphSpace5
            totalCols += g.width + 1
        }
        val cols = ByteArray(max(1, totalCols))
        var cursor = 0
        for (i in 0 until upper.length) {
            val g = font5h[upper[i]] ?: glyphSpace5
            for (rx in 0 until g.width) {
                var colMask = 0
                val shift = g.width - 1 - rx
                for (ry in 0 until 5) {
                    if (((g.rows[ry] shr shift) and 1) != 0) {
                        colMask = colMask or (1 shl ry)
                    }
                }
                cols[cursor++] = colMask.toByte()
            }
            cols[cursor++] = 0
        }
        cachedTickerKey = upper
        cachedTickerCols = cols
        return cols
    }

    private fun drawAuthenticPolyStar(
        canvas: Canvas,
        radius: Float,
        wavePhase: Float = 0f,
        waveAmp: Float = 0f,
        eyeOpen: Float = 1.0f,
        pupilShift: Float = 0.0f,
        inkColor: Int = 0xFFF7F6FF.toInt(),
        cutoutEye: Boolean = true,
        eyeFillColor: Int = 0xFF070612.toInt(),
        includePupil: Boolean = true,
        eyeScaleY: Float = 1.0f,
        roughSeed: Float = 1.0f,
        workPath: Path,
        eyePath: Path,
        fillPaint: Paint,
    ) {
        val twoPi = (2.0 * PI).toFloat()
        workPath.reset()
        val sub = 4
        for (i in 0 until POLY_VERTEX_COUNT) {
            val i1 = (i + 1) % POLY_VERTEX_COUNT
            val a0 = polyPolarA[i]
            val r0 = polyPolarR[i]
            val a1 = polyPolarA[i1]
            val r1 = polyPolarR[i1]

            val m0 = if (i % 2 == 0) {
                1.0f + waveAmp * sin(wavePhase * twoPi - i * 0.52f)
            } else {
                1.0f - waveAmp * 0.35f * cos(wavePhase * twoPi - i * 0.52f)
            }
            val m1 = if ((i + 1) % 2 == 0) {
                1.0f + waveAmp * sin(wavePhase * twoPi - (i + 1) * 0.52f)
            } else {
                1.0f - waveAmp * 0.35f * cos(wavePhase * twoPi - (i + 1) * 0.52f)
            }

            val x0 = cos(a0) * radius * r0 * m0
            val y0 = sin(a0) * radius * r0 * m0
            val x1 = cos(a1) * radius * r1 * m1
            val y1 = sin(a1) * radius * r1 * m1

            for (s in 0 until sub) {
                val t = s / sub.toFloat()
                var px = x0 + (x1 - x0) * t
                var py = y0 + (y1 - y0) * t
                if (s > 0) {
                    val grain = sin((i * sub + s) * 3.7f + roughSeed) * radius * 0.014f
                    px += -py * 0.02f + grain
                    py += px * 0.02f - grain * 0.7f
                }
                if (i == 0 && s == 0) workPath.moveTo(px, py) else workPath.lineTo(px, py)
            }
        }
        workPath.close()

        fillPaint.style = Paint.Style.FILL
        fillPaint.color = inkColor
        canvas.drawPath(workPath, fillPaint)
        canvas.drawCircle(0f, radius * 0.012f, radius * 0.405f, fillPaint)

        if (eyeOpen > 0.06f) {
            val lx = -0.335f * radius
            val ly = 0.060f * radius
            val rx = 0.335f * radius
            val ry = 0.012f * radius
            val midY = 0.036f * radius
            val topCtrlY = midY + (-0.395f * eyeScaleY * radius - midY) * eyeOpen
            val botCtrlY = midY + (-0.105f * (2.0f - eyeScaleY) * radius - midY) * (0.35f + 0.65f * eyeOpen)

            eyePath.reset()
            eyePath.moveTo(lx, ly)
            eyePath.quadTo(0f, topCtrlY, rx, ry)
            eyePath.quadTo(0f, botCtrlY, lx, ly)
            eyePath.close()

            if (cutoutEye) {
                canvas.drawPath(eyePath, dstOutPaint)
            } else {
                fillPaint.color = eyeFillColor
                canvas.drawPath(eyePath, fillPaint)
            }

            if (includePupil && eyeOpen > 0.38f) {
                canvas.save()
                eyePath.reset()
                eyePath.moveTo(lx * 0.90f, ly)
                eyePath.quadTo(0f, topCtrlY + radius * 0.028f, rx * 0.90f, ry)
                eyePath.quadTo(0f, botCtrlY - radius * 0.024f, lx * 0.90f, ly)
                eyePath.close()
                canvas.clipPath(eyePath)

                val px = (0.045f + pupilShift * 0.10f) * radius
                val py = (-0.072f - 0.018f * eyeOpen) * radius
                val rPupil = radius * 0.068f * min(1.0f, eyeOpen * 1.15f)
                fillPaint.color = inkColor
                canvas.drawCircle(px, py, rPupil, fillPaint)
                canvas.restore()
            }
        }
    }

    private fun setDmDot(x: Int, y: Int, value: Float, isWhite: Boolean) {
        if (x < 0 || x >= DM_COLS || y < 0 || y >= DM_ROWS) return
        val idx = y * DM_COLS + x
        if (value > dmGrid[idx]) dmGrid[idx] = value
        if (isWhite) dmWhiteMask[idx] = true
    }

    private fun renderDotMatrixDream(
        canvas: Canvas,
        width: Int,
        height: Int,
        snap: AodSnapshot,
        dp: (Float) -> Float,
        tf: Typeface,
        accent: Int,
        shiftX: Float,
        shiftY: Float,
    ): DreamHitRegions {
        val nowNs = SystemClock.elapsedRealtimeNanos()
        if (snap.playing) {
            val dt = if (dmLastFrameNs == 0L || (nowNs - dmLastFrameNs) > 250_000_000L) {
                0.033f
            } else {
                ((nowNs - dmLastFrameNs) * 1e-9f).coerceIn(0.001f, 0.08f)
            }
            dmLastFrameNs = nowNs
            dmAnimSec = (dmAnimSec + dt) % 86400f
        } else {
            dmLastFrameNs = 0L
        }
        val timeSec = dmAnimSec

        val eyeSize = min(width * 0.44f, dp(164f)).coerceAtLeast(dp(116f))
        val cx = width * 0.5f + shiftX
        val cy = height * 0.46f + shiftY
        val originX = cx - eyeSize * 0.5f
        val originY = cy - eyeSize * 0.5f
        val step = eyeSize / STAR_GRID.toFloat()

        synchronized(dotMatrixLock) {
            val blinkCycle = timeSec % 6.8f
            val blink = if (!snap.playing) 1.0f else if (blinkCycle > 6.52f) 0.08f else 1.0f
            val pupil = sin(timeSec * 0.85f)
            val wobble = sin(timeSec * 0.45f) * (if (snap.playing) 0.042f else 0.018f)

            starBitmap.eraseColor(Color.TRANSPARENT)
            starCanvas.save()
            starCanvas.translate(32.5f, 32.5f)
            starCanvas.rotate(Math.toDegrees(wobble.toDouble()).toFloat())
            drawAuthenticPolyStar(
                canvas = starCanvas,
                radius = 27.8f,
                wavePhase = timeSec * 0.12f,
                waveAmp = if (snap.playing) 0.085f else 0.035f,
                eyeOpen = blink,
                pupilShift = pupil,
                inkColor = Color.WHITE,
                cutoutEye = true,
                includePupil = false,
                eyeScaleY = 1.22f,
                roughSeed = 2.0f,
                workPath = dmStarWorkPath,
                eyePath = dmStarEyePath,
                fillPaint = dmStarFillPaint,
            )
            starCanvas.restore()

            starBitmap.getPixels(starPixels, 0, STAR_GRID, 0, 0, STAR_GRID, STAR_GRID)
            for (i in 0 until (STAR_GRID * STAR_GRID)) {
                starAlpha[i] = (starPixels[i] ushr 24) / 255f
            }

            // Pass A: ONLY active Poly star diodes on pure #000000 (ZERO background dot grid!).
            for (y in 0 until STAR_GRID) {
                val rowOff = y * STAR_GRID
                val py = originY + (y + 0.5f) * step
                for (x in 0 until STAR_GRID) {
                    val a = starAlpha[rowOff + x]
                    if (a > 0.34f) {
                        val v = min(1.0f, a * 1.22f)
                        val px = originX + (x + 0.5f) * step
                        val rDot = step * (0.28f + 0.11f * v)
                        val alphaInt = ((0.55f + 0.45f * v) * 255f).roundToInt().coerceIn(0, 255)
                        dmActivePaint.color = withAlpha(accent, alphaInt)
                        canvas.drawCircle(px, py, rDot, dmActivePaint)
                    }
                }
            }

            // Pass B: Eyelid-safe white pupil strictly inside dark eye crescent.
            if (blink > 0.5f) {
                val localPx = 1.1f + pupil * 2.4f
                val localPy = -2.8f
                val cosW = cos(wobble)
                val sinW = sin(wobble)
                val rotPx = 32.5f + (localPx * cosW - localPy * sinW)
                val rotPy = 32.5f + (localPx * sinW + localPy * cosW)

                dmActivePaint.color = withAlpha(Color.WHITE, 245)
                for (y in 2 until (STAR_GRID - 2)) {
                    val py = originY + (y + 0.5f) * step
                    for (x in 2 until (STAR_GRID - 2)) {
                        val d = hypot((x + 0.5f) - rotPx, (y + 0.5f) - rotPy)
                        if (d <= 1.65f) {
                            val aCenter = starAlpha[y * STAR_GRID + x]
                            val aUp = starAlpha[(y - 1) * STAR_GRID + x]
                            val aDown = starAlpha[(y + 1) * STAR_GRID + x]
                            if (aCenter < 0.14f && aUp < 0.50f && aDown < 0.50f) {
                                val px = originX + (x + 0.5f) * step
                                canvas.drawCircle(px, py, step * 0.39f, dmActivePaint)
                            }
                        }
                    }
                }
            }
        }

        // Clean minimalist Onest inscription underneath (no pixel clock, no spectrum)
        val contentW = min(width.toFloat() - dp(48f), dp(320f)).coerceAtLeast(dp(180f))
        val capY = originY + eyeSize + dp(34f)
        if (snap.title.isNotBlank()) {
            drawSingleLine(
                canvas = canvas,
                text = snap.title,
                x = cx,
                baselineY = capY,
                maxWidth = contentW,
                tf = tf,
                sizePx = dp(15f),
                weightBold = false,
                color = withAlpha(Color.WHITE, 220),
                alignCenter = true,
            )
            if (snap.artist.isNotBlank()) {
                drawSingleLine(
                    canvas = canvas,
                    text = snap.artist,
                    x = cx,
                    baselineY = capY + dp(20f),
                    maxWidth = contentW,
                    tf = tf,
                    sizePx = dp(12.5f),
                    weightBold = false,
                    color = withAlpha(Color.WHITE, 98),
                    alignCenter = true,
                )
            }
        } else {
            drawSingleLine(
                canvas = canvas,
                text = "Poly Music",
                x = cx,
                baselineY = capY,
                maxWidth = contentW,
                tf = tf,
                sizePx = dp(13.5f),
                weightBold = false,
                color = withAlpha(Color.WHITE, 112),
                alignCenter = true,
            )
        }

        return DreamHitRegions()
    }

    private fun drawMiniDotMatrixWidgetTile(canvas: Canvas, rect: RectF, accent: Int, u: Float) {
        synchronized(dotMatrixLock) {
            val n = MINI_STAR_GRID
            val half = n * 0.5f
            starBitmap.eraseColor(Color.TRANSPARENT)
            starCanvas.save()
            starCanvas.translate(half, half)
            drawAuthenticPolyStar(
                canvas = starCanvas,
                radius = 11.4f,
                wavePhase = 0.08f,
                waveAmp = 0.05f,
                eyeOpen = 1.0f,
                pupilShift = 0.14f,
                inkColor = Color.WHITE,
                cutoutEye = true,
                includePupil = false,
                eyeScaleY = 1.24f,
                roughSeed = 2.0f,
                workPath = dmStarWorkPath,
                eyePath = dmStarEyePath,
                fillPaint = dmStarFillPaint,
            )
            starCanvas.restore()
            starBitmap.getPixels(starPixels, 0, STAR_GRID, 0, 0, n, n)

            val padIn = rect.width() * 0.08f
            val step = (rect.width() - padIn * 2f) / (n - 1f)
            val scale = step / 3.5f
            val pupilX = half + 0.55f
            val pupilY = half - 1.15f

            for (y in 0 until n) {
                val py = rect.top + padIn + y * step
                for (x in 0 until n) {
                    val a = (starPixels[y * STAR_GRID + x] ushr 24) / 255f
                    val aUp = if (y > 0) (starPixels[(y - 1) * STAR_GRID + x] ushr 24) / 255f else 0f
                    val aDn = if (y < n - 1) (starPixels[(y + 1) * STAR_GRID + x] ushr 24) / 255f else 0f
                    val px = rect.left + padIn + x * step
                    val dPupil = hypot((x + 0.5f) - pupilX, (y + 0.5f) - pupilY)
                    if (dPupil <= 1.05f && a < 0.14f && aUp < 0.50f && aDn < 0.50f) {
                        dmActivePaint.color = Color.WHITE
                        canvas.drawCircle(px, py, max(0.95f, 1.32f * scale), dmActivePaint)
                    } else if (a > 0.34f) {
                        val v = min(1.0f, a * 1.22f)
                        val alphaInt = ((0.55f + 0.45f * v) * 255f).roundToInt().coerceIn(0, 255)
                        dmActivePaint.color = withAlpha(accent, alphaInt)
                        canvas.drawCircle(px, py, max(0.85f, (1.05f + v * 0.30f) * scale), dmActivePaint)
                    }
                }
            }
        }
    }

    private fun drawMinimalFallbackSeal(canvas: Canvas, lblR: Float, accent: Int) {
        val sealBg = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = 0xFF0E0D14.toInt()
            style = Paint.Style.FILL
        }
        canvas.drawCircle(0f, 0f, lblR, sealBg)
        val starPath = scaledLogoPath(0f, 0f, lblR * 1.15f)
        val starPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = withAlpha(accent, 220)
            style = Paint.Style.FILL
        }
        canvas.drawPath(starPath, starPaint)
    }

    private fun stepZoetropePhysics(playing: Boolean) {
        val nowNs = SystemClock.elapsedRealtimeNanos()
        val dt = if (lastFrameNs == 0L || (nowNs - lastFrameNs) > 250_000_000L) {
            0.016f
        } else {
            ((nowNs - lastFrameNs) * 1e-9f).coerceIn(0.001f, 0.08f)
        }
        lastFrameNs = nowNs

        val goalRpm = if (playing) 34.8f else 0.0f
        val rate = if (goalRpm > currentRpm) 15.8f else 16.0f
        val diff = goalRpm - currentRpm
        currentRpm = if (abs(diff) <= rate * dt) {
            goalRpm
        } else {
            (currentRpm + if (diff > 0f) rate * dt else -rate * dt).coerceAtLeast(0f)
        }

        val omega = (currentRpm / 60.0) * (2.0 * PI)
        if (currentRpm > 0.0001f) {
            platterAngleRad += omega * dt
            strobeAccumSec += dt
            if (strobeAccumSec >= 0.05f) {
                strobeAccumSec %= 0.05f
                strobeAngleRad = platterAngleRad - omega * strobeAccumSec
            }
        } else {
            strobeAccumSec = 0f
            strobeAngleRad = platterAngleRad
        }
    }

    private fun drawZoetropeVinylDisc(
        canvas: Canvas,
        cx: Float,
        cy: Float,
        rDisc: Float,
        accent: Int,
        coverBmp: Bitmap?,
        platterDeg: Float,
        strobeDeg: Float,
        strobeMix: Float,
    ) {
        if (rDisc <= 4f) return

        synchronized(zoetropeLock) {
            if (abs(cachedDiscRadius - rDisc) > 0.25f || cachedDiscAccent != accent) {
                cachedDiscRadius = rDisc
                cachedDiscAccent = accent
                discBasePaint.shader = null
                discBasePaint.color = 0xFF060609.toInt()
                discSheenPaint.shader = LinearGradient(
                    -rDisc,
                    0f,
                    rDisc,
                    0f,
                    intArrayOf(
                        Color.TRANSPARENT,
                        Color.TRANSPARENT,
                        Color.argb(14, 255, 255, 255),
                        Color.TRANSPARENT,
                        Color.TRANSPARENT,
                    ),
                    floatArrayOf(0f, 0.43f, 0.50f, 0.57f, 1.0f),
                    Shader.TileMode.CLAMP,
                )
                discClipPath.reset()
                discClipPath.addCircle(0f, 0f, rDisc, Path.Direction.CW)
                val lblR = rDisc * 0.45f
                lblClipPath.reset()
                lblClipPath.addCircle(0f, 0f, lblR, Path.Direction.CW)
            }

            val lblR = rDisc * 0.45f

            canvas.save()
            canvas.translate(cx, cy)

            // Matte obsidian vinyl body (#060609)
            canvas.drawCircle(0f, 0f, rDisc, discBasePaint)

            canvas.save()
            canvas.clipPath(discClipPath)

            // Stationary subtle diagonal studio reflection
            canvas.save()
            canvas.rotate(-35.5f)
            lblDstRect.set(-rDisc, -rDisc, rDisc, rDisc)
            canvas.drawRect(lblDstRect, discSheenPaint)
            canvas.restore()

            // Whisper-thin concentric micro-groove hairlines
            discRimPaint.strokeWidth = max(0.85f, rDisc * 0.0045f)
            for (pair in arrayOf(0.92f to 15, 0.83f to 11, 0.74f to 15, 0.65f to 11, 0.56f to 18)) {
                discRimPaint.color = Color.argb(pair.second, 255, 255, 255)
                canvas.drawCircle(0f, 0f, rDisc * pair.first, discRimPaint)
            }

            // Rotating outer groove accent glint + center cover/label
            canvas.save()
            canvas.rotate(platterDeg)
            discRimPaint.strokeWidth = max(1.1f, rDisc * 0.006f)
            discRimPaint.color = withAlpha(accent, 88)
            val arcR = rDisc * 0.83f
            lblDstRect.set(-arcR, -arcR, arcR, arcR)
            canvas.drawArc(lblDstRect, -22f, 44f, false, discRimPaint)
            canvas.drawArc(lblDstRect, 158f, 44f, false, discRimPaint)

            if (coverBmp != null && coverBmp.width > 0 && coverBmp.height > 0) {
                canvas.save()
                canvas.clipPath(lblClipPath)
                val cw = coverBmp.width
                val ch = coverBmp.height
                if (cw > ch) {
                    val x0 = (cw - ch) / 2
                    coverSrcRect.set(x0, 0, x0 + ch, ch)
                } else {
                    val y0 = (ch - cw) / 2
                    coverSrcRect.set(0, y0, cw, y0 + cw)
                }
                lblDstRect.set(-lblR, -lblR, lblR, lblR)
                canvas.drawBitmap(coverBmp, coverSrcRect, lblDstRect, coverBmpPaint)
                canvas.restore()
            } else {
                drawMinimalFallbackSeal(canvas, lblR, accent)
            }
            canvas.restore()

            discLblCollarPaint.strokeWidth = max(0.9f, rDisc * 0.005f)
            discLblCollarPaint.color = Color.argb(30, 255, 255, 255)
            canvas.drawCircle(0f, 0f, lblR, discLblCollarPaint)

            // #000000 center spindle hole
            val spindleR = rDisc * 0.048f
            canvas.drawCircle(0f, 0f, spindleR, discSpindlePaint)
            discSpindleRimPaint.strokeWidth = max(0.8f, rDisc * 0.0045f)
            canvas.drawCircle(0f, 0f, spindleR, discSpindleRimPaint)

            canvas.restore() // end disc clip

            // Crisp 1px outer vinyl edge
            discRimPaint.strokeWidth = max(1.0f, rDisc * 0.005f)
            discRimPaint.color = Color.argb(28, 255, 255, 255)
            canvas.drawCircle(0f, 0f, rDisc, discRimPaint)

            canvas.restore()
        }
    }

    private fun renderZoetropeVinylDream(
        canvas: Canvas,
        width: Int,
        height: Int,
        snap: AodSnapshot,
        dp: (Float) -> Float,
        tf: Typeface,
        accent: Int,
        shiftX: Float,
        shiftY: Float,
    ): DreamHitRegions {
        stepZoetropePhysics(snap.playing)

        val platterDeg = (-Math.toDegrees(platterAngleRad) % 360.0).toFloat()
        val strobeDeg = (-Math.toDegrees(strobeAngleRad) % 360.0).toFloat()
        val strobeMix = ((currentRpm - 6.0f) / 14.0f).coerceIn(0.0f, 1.0f)

        val contentW = min(width.toFloat() - dp(48f), dp(332f)).coerceAtLeast(dp(200f))
        val cx = width * 0.5f + shiftX
        val hasTrack = snap.title.isNotBlank()
        val idleTitle = if (snap.lang == "en") "My Wave" else "Моя волна"
        val idleSub = "Poly Music"
        val hasLyric = snap.showLyrics && snap.lyricLine1.isNotBlank()

        val clockBlockH = if (snap.showClock) dp(64f) else 0f
        val captionBlockH = dp(56f) + (if (hasLyric) dp(22f) else 0f)
        val controlsBlockH = if (snap.showControls) dp(50f) else 0f

        val maxDiamW = width * 0.56f
        val maxDiamH = (height - clockBlockH - captionBlockH - controlsBlockH - dp(84f)).coerceAtLeast(dp(128f))
        val vinylDiam = min(maxDiamW, min(maxDiamH, dp(196f)))
        val rDisc = vinylDiam * 0.5f

        val totalStackH = clockBlockH + vinylDiam + dp(22f) + captionBlockH + controlsBlockH
        val minStartY = dp(28f)
        val maxStartY = max(minStartY, height - totalStackH - dp(24f))
        var cursorY = ((height - totalStackH) * 0.5f + shiftY).coerceIn(minStartY, maxStartY)

        if (snap.showClock) {
            zoetropeClockPaint.textSize = dp(40f)
            canvas.drawText(currentHhMm(), cx, cursorY + dp(40f), zoetropeClockPaint)
            cursorY += clockBlockH
        }

        val coverBmp = decodeCachedFile(snap.coverPath, 384, isAvatar = false)
        val discCy = cursorY + rDisc
        drawZoetropeVinylDisc(
            canvas = canvas,
            cx = cx,
            cy = discCy,
            rDisc = rDisc,
            accent = accent,
            coverBmp = coverBmp,
            platterDeg = platterDeg,
            strobeDeg = strobeDeg,
            strobeMix = strobeMix,
        )
        cursorY += vinylDiam + dp(22f)

        drawSingleLine(
            canvas = canvas,
            text = if (hasTrack) snap.title else idleTitle,
            x = cx,
            baselineY = cursorY + dp(18f),
            maxWidth = contentW,
            tf = tf,
            sizePx = dp(16f),
            weightBold = true,
            color = Color.argb(230, 255, 255, 255),
            alignCenter = true,
        )
        drawSingleLine(
            canvas = canvas,
            text = if (hasTrack) snap.artist.ifBlank { idleSub } else idleSub,
            x = cx,
            baselineY = cursorY + dp(38f),
            maxWidth = contentW,
            tf = tf,
            sizePx = dp(12.5f),
            weightBold = false,
            color = Color.argb(104, 255, 255, 255),
            alignCenter = true,
        )
        cursorY += dp(52f)

        if (hasLyric) {
            drawSingleLine(
                canvas = canvas,
                text = snap.lyricLine1,
                x = cx,
                baselineY = cursorY + dp(12f),
                maxWidth = contentW,
                tf = tf,
                sizePx = dp(12.5f),
                weightBold = false,
                color = withAlpha(accent, 210),
                alignCenter = true,
            )
            cursorY += dp(22f)
        }

        if (!snap.showControls) return DreamHitRegions()

        val btnSpacing = dp(56f)
        val prevCx = cx - btnSpacing * 1.5f
        val playCx = cx - btnSpacing * 0.5f
        val nextCx = cx + btnSpacing * 0.5f
        val likeCx = cx + btnSpacing * 1.5f
        val btnCy = min(cursorY + dp(22f), height - dp(40f))
        val rIcon = dp(10.5f)
        val hitHalf = dp(24f)

        drawTransportIcon(canvas, "prev", prevCx, btnCy, rIcon, withAlpha(Color.WHITE, 125))
        drawTransportIcon(canvas, if (snap.playing) "pause" else "play", playCx, btnCy, rIcon * 1.2f, withAlpha(Color.WHITE, 230))
        drawTransportIcon(canvas, "next", nextCx, btnCy, rIcon, withAlpha(Color.WHITE, 125))
        drawTransportIcon(
            canvas,
            "like",
            likeCx,
            btnCy,
            rIcon,
            if (snap.liked) accent else withAlpha(Color.WHITE, 120),
            filledHeart = snap.liked,
        )

        return DreamHitRegions(
            prevRect = RectF(prevCx - hitHalf, btnCy - hitHalf, prevCx + hitHalf, btnCy + hitHalf),
            playRect = RectF(playCx - hitHalf, btnCy - hitHalf, playCx + hitHalf, btnCy + hitHalf),
            nextRect = RectF(nextCx - hitHalf, btnCy - hitHalf, nextCx + hitHalf, btnCy + hitHalf),
            likeRect = RectF(likeCx - hitHalf, btnCy - hitHalf, likeCx + hitHalf, btnCy + hitHalf),
        )
    }

    fun loadSnapshot(context: Context): AodSnapshot {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val raw = prefs.getString(KEY_STATE_JSON, null) ?: return AodSnapshot()
        return try {
            val j = JSONObject(raw)
            AodSnapshot(
                mode = j.optString("mode", "dotMatrix"),
                logoVariant = j.optString("logoVariant", "classic"),
                tint = j.optString("tint", "theme"),
                smartPixels = j.optString("smartPixels", "balanced50"),
                accentColor = j.optLong("accentColor", 0xFFCBBEFFL).toInt(),
                showClock = j.optBoolean("showClock", true),
                showLyrics = j.optBoolean("showLyrics", true),
                showControls = j.optBoolean("showControls", false),
                vinylCoverInTrack = j.optBoolean("vinylCoverInTrack", false),
                brightness = j.optDouble("brightness", 0.12).toFloat().coerceIn(0.05f, 0.25f),
                iconStyle = j.optString("iconStyle", "d"),
                iconColor = j.optString("iconColor", "violet"),
                playing = j.optBoolean("playing", false),
                title = j.optString("title", ""),
                artist = j.optString("artist", ""),
                durationSec = j.optInt("durationSec", 0),
                positionSec = j.optInt("positionSec", 0),
                positionUpdatedAtMs = j.optLong("positionUpdatedAtMs", 0L),
                liked = j.optBoolean("liked", false),
                lyricLine1 = j.optString("lyricLine1", ""),
                lyricLine2 = j.optString("lyricLine2", ""),
                displayName = j.optString("displayName", "Poly Music"),
                username = j.optString("username", ""),
                statusBadge = j.optString("statusBadge", ""),
                tester = j.optBoolean("tester", false),
                streak = j.optInt("streak", 0),
                hours = j.optString("hours", "0"),
                coverPath = j.optString("coverPath", File(context.filesDir, "aod_cover.png").absolutePath),
                avatarPath = j.optString("avatarPath", File(context.filesDir, "aod_avatar.png").absolutePath),
                lang = j.optString("lang", "ru"),
            )
        } catch (_: Throwable) {
            AodSnapshot()
        }
    }

    private fun typeface(context: Context): Typeface {
        cachedTypeface?.let { return it }
        val tf = try {
            val appCtx = context.applicationContext
            val loader = FlutterInjector.instance().flutterLoader()
            loader.startInitialization(appCtx)
            loader.ensureInitializationComplete(appCtx, null)
            val key = loader.getLookupKeyForAsset("assets/fonts/Onest.ttf")
            Typeface.createFromAsset(appCtx.assets, key)
        } catch (_: Throwable) {
            Typeface.create("sans-serif", Typeface.NORMAL)
        }
        cachedTypeface = tf
        return tf
    }

    private fun loadIconAsset(context: Context, style: String, color: String): Bitmap? {
        val s = if (style in listOf("a", "b", "c", "d")) style else "d"
        val c = if (color in listOf("violet", "blue", "green", "pink", "orange")) color else "violet"
        val cacheKey = "${s}_$c"
        if (cachedIconKey == cacheKey && cachedIconBitmap != null) return cachedIconBitmap
        return try {
            val appCtx = context.applicationContext
            val loader = FlutterInjector.instance().flutterLoader()
            loader.startInitialization(appCtx)
            loader.ensureInitializationComplete(appCtx, null)
            val assetKey = loader.getLookupKeyForAsset("assets/icons/$cacheKey.png")
            appCtx.assets.open(assetKey).use { stream ->
                BitmapFactory.decodeStream(stream)?.also {
                    cachedIconKey = cacheKey
                    cachedIconBitmap = it
                }
            }
        } catch (_: Throwable) {
            null
        }
    }

    private fun decodeCachedFile(path: String, maxSide: Int, isAvatar: Boolean): Bitmap? {
        if (path.isBlank()) return null
        val file = File(path)
        if (!file.isFile) return null
        val mtime = file.lastModified()
        if (isAvatar) {
            if (cachedAvatarPath == path && cachedAvatarMtime == mtime && cachedAvatarBitmap != null) {
                return cachedAvatarBitmap
            }
        } else {
            if (cachedCoverPath == path && cachedCoverMtime == mtime && cachedCoverBitmap != null) {
                return cachedCoverBitmap
            }
        }
        return try {
            val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            BitmapFactory.decodeFile(path, bounds)
            var sample = 1
            val longest = max(bounds.outWidth, bounds.outHeight)
            while (longest / sample > maxSide * 2) {
                sample *= 2
            }
            val opts = BitmapFactory.Options().apply {
                inSampleSize = sample
                inPreferredConfig = Bitmap.Config.ARGB_8888
            }
            BitmapFactory.decodeFile(path, opts)?.also { bmp ->
                if (isAvatar) {
                    cachedAvatarPath = path
                    cachedAvatarMtime = mtime
                    cachedAvatarBitmap = bmp
                } else {
                    cachedCoverPath = path
                    cachedCoverMtime = mtime
                    cachedCoverBitmap = bmp
                }
            }
        } catch (_: Throwable) {
            null
        }
    }

    private fun withAlpha(color: Int, alpha: Int): Int =
        (color and 0x00FFFFFF) or ((alpha.coerceIn(0, 255)) shl 24)

    private fun formatSec(sec: Int): String {
        val s = max(0, sec)
        return "%d:%02d".format(Locale.US, s / 60, s % 60)
    }

    private val eyeFlameCutoutPath: Path by lazy {
        val outer = Path().apply {
            moveTo(11.4f, 1.5f)
            cubicTo(13.6f, 4.0f, 14.4f, 6.5f, 14.1f, 8.8f)
            cubicTo(15.2f, 7.8f, 16.5f, 6.5f, 17.3f, 5.2f)
            cubicTo(19.4f, 8.2f, 19.9f, 11.4f, 19.8f, 14.4f)
            cubicTo(19.6f, 19.3f, 16.2f, 22.5f, 12.0f, 22.5f)
            cubicTo(7.6f, 22.5f, 4.2f, 19.2f, 4.3f, 14.4f)
            cubicTo(4.3f, 11.7f, 4.6f, 9.3f, 5.0f, 7.2f)
            cubicTo(6.2f, 8.2f, 7.2f, 9.1f, 7.9f, 9.5f)
            cubicTo(8.2f, 6.8f, 9.4f, 4.0f, 11.4f, 1.5f)
            close()
        }
        val eye = Path().apply {
            moveTo(6.9f, 16.4f)
            quadTo(11.9f, 9.4f, 17.1f, 15.6f)
            quadTo(12.0f, 15.6f, 6.9f, 16.4f)
            close()
        }
        val pupil = Path().apply {
            addCircle(12.2f, 14.1f, 1.58f, Path.Direction.CW)
        }
        val diff = Path()
        diff.op(outer, eye, Path.Op.DIFFERENCE)
        diff.op(pupil, Path.Op.UNION)
        diff
    }

    private fun drawEyeFlameGlyph(canvas: Canvas, left: Float, top: Float, size: Float, color: Int) {
        val s = size / 24f
        val m = Matrix().apply {
            postScale(s, s)
            postTranslate(left, top)
        }
        val p = Path(eyeFlameCutoutPath).apply { transform(m) }
        val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            this.color = color
            style = Paint.Style.FILL
        }
        canvas.drawPath(p, paint)
    }

    private fun scaledLogoPath(cx: Float, cy: Float, size: Float): Path {
        val scale = size / 84f
        val m = Matrix().apply {
            postScale(scale, scale)
            postTranslate(cx - size / 2f, cy - size / 2f)
        }
        return Path(canonicalLogoPath).apply { transform(m) }
    }

    private fun drawLogo(
        context: Context,
        canvas: Canvas,
        cx: Float,
        cy: Float,
        size: Float,
        variant: String,
        accent: Int,
        playing: Boolean,
        phaseSec: Double,
    ) {
        when (variant) {
            "prism" -> {
                val p = scaledLogoPath(cx, cy, size)
                val ang = (phaseSec * 0.24 * 2.0 * PI)
                val dx = (cos(ang) * size * 0.45).toFloat()
                val dy = (sin(ang) * size * 0.45).toFloat()
                val midTint = Color.rgb(
                    min(255, (Color.red(accent) * 0.65f + 255f * 0.35f).roundToInt()),
                    min(255, (Color.green(accent) * 0.65f + 255f * 0.35f).roundToInt()),
                    min(255, (Color.blue(accent) * 0.65f + 255f * 0.35f).roundToInt()),
                )
                val shader = LinearGradient(
                    cx - dx,
                    cy - dy,
                    cx + dx,
                    cy + dy,
                    intArrayOf(withAlpha(Color.WHITE, 242), accent, midTint),
                    floatArrayOf(0f, 0.52f, 1f),
                    Shader.TileMode.CLAMP,
                )
                val fill = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                    style = Paint.Style.FILL
                    this.shader = shader
                }
                canvas.drawPath(p, fill)
            }
            "vinyl" -> {
                val deg = if (playing) ((phaseSec * 36.0) % 360.0).toFloat() else 0f
                drawZoetropeVinylDisc(
                    canvas = canvas,
                    cx = cx,
                    cy = cy,
                    rDisc = size * 0.49f,
                    accent = accent,
                    coverBmp = null,
                    platterDeg = -deg,
                    strobeDeg = 0f,
                    strobeMix = 0f,
                )
            }
            "pulse" -> {
                val logoSize = size * 0.78f
                val logoCy = cy - size * 0.07f
                val p = scaledLogoPath(cx, logoCy, logoSize)
                val fill = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                    color = accent
                    style = Paint.Style.FILL
                }
                canvas.drawPath(p, fill)
                val dotR = (size * 0.024f).coerceIn(1.6f, 3.0f)
                val gap = dotR * 3.6f
                val dotCy = cy + size * 0.40f
                val dotPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.FILL }
                for (i in 0..2) {
                    val alphaF = if (playing) {
                        (0.45 + 0.55 * (sin(phaseSec * 1.5 * 2.0 * PI + i * 1.1) * 0.5 + 0.5)).toFloat()
                    } else {
                        if (i == 1) 0.65f else 0.32f
                    }
                    val baseCol = if (i == 1) accent else Color.WHITE
                    dotPaint.color = withAlpha(baseCol, (alphaF * 255f).roundToInt().coerceIn(0, 255))
                    canvas.drawCircle(cx + (i - 1) * gap, dotCy, dotR, dotPaint)
                }
            }
            else -> { // "classic" -> Echo ripple rings around canonical Poly mark
                val base = size * 0.56f
                val ringPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                    style = Paint.Style.STROKE
                    strokeWidth = (size * 0.008f).coerceIn(0.9f, 1.6f)
                    strokeJoin = Paint.Join.ROUND
                }
                val echoPhase = if (playing) ((phaseSec / 4.2) % 1.0).toFloat() else 0.25f
                val rings = 3
                for (i in 0 until rings) {
                    val t = if (playing) ((i / rings.toFloat()) + echoPhase) % 1.0f else (i + 1) / (rings + 1).toFloat()
                    val s = 1.0f + 0.72f * t
                    val a = ((1.0f - t) * (if (playing) 0.55f else 0.38f) * 255f).roundToInt().coerceIn(0, 255)
                    if (a <= 2) continue
                    ringPaint.color = withAlpha(accent, a)
                    canvas.drawPath(scaledLogoPath(cx, cy, base * s), ringPaint)
                }
                val p = scaledLogoPath(cx, cy, base)
                val fill = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                    color = accent
                    style = Paint.Style.FILL
                }
                canvas.drawPath(p, fill)
            }
        }
    }

    private fun drawRoundedBitmap(canvas: Canvas, bmp: Bitmap, dst: RectF, radius: Float) {
        val layer = canvas.saveLayer(dst, null)
        val maskPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.WHITE
            style = Paint.Style.FILL
        }
        if (radius >= min(dst.width(), dst.height()) * 0.49f) {
            canvas.drawOval(dst, maskPaint)
        } else {
            canvas.drawRoundRect(dst, radius, radius, maskPaint)
        }
        val srcRatio = bmp.width.toFloat() / max(1, bmp.height).toFloat()
        val dstRatio = dst.width() / max(1f, dst.height())
        val srcRect = if (srcRatio > dstRatio) {
            val cropW = (bmp.height * dstRatio).roundToInt()
            val x0 = (bmp.width - cropW) / 2
            Rect(x0, 0, x0 + cropW, bmp.height)
        } else {
            val cropH = (bmp.width / dstRatio).roundToInt()
            val y0 = (bmp.height - cropH) / 2
            Rect(0, y0, bmp.width, y0 + cropH)
        }
        val bmpPaint = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG).apply {
            xfermode = PorterDuffXfermode(PorterDuff.Mode.SRC_IN)
        }
        canvas.drawBitmap(bmp, srcRect, dst, bmpPaint)
        canvas.restoreToCount(layer)
    }

    private fun drawSingleLine(
        canvas: Canvas,
        text: String,
        x: Float,
        baselineY: Float,
        maxWidth: Float,
        tf: Typeface,
        sizePx: Float,
        weightBold: Boolean,
        color: Int,
        alignCenter: Boolean = false,
    ) {
        if (text.isBlank() || maxWidth <= 8f) return
        val tp = TextPaint(Paint.ANTI_ALIAS_FLAG).apply {
            typeface = Typeface.create(tf, if (weightBold) Typeface.BOLD else Typeface.NORMAL)
            textSize = sizePx
            this.color = color
            textAlign = if (alignCenter) Paint.Align.CENTER else Paint.Align.LEFT
        }
        val ellipsized = TextUtils.ellipsize(text, tp, maxWidth, TextUtils.TruncateAt.END).toString()
        canvas.drawText(ellipsized, x, baselineY, tp)
    }

    private fun drawProgressWave(
        canvas: Canvas,
        left: Float,
        right: Float,
        cy: Float,
        frac: Float,
        accent: Int,
        playing: Boolean,
        phaseSec: Double,
        strokePx: Float,
    ) {
        val w = right - left
        if (w <= 8f) return
        val f = frac.coerceIn(0f, 1f)
        val x = left + w * f
        val lineW = max(1.4f, strokePx * 0.58f)
        val trackPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = withAlpha(Color.WHITE, 28)
            style = Paint.Style.STROKE
            strokeWidth = lineW
            strokeCap = Paint.Cap.ROUND
        }
        canvas.drawLine(left, cy, right, cy, trackPaint)
        if (x > left + 0.5f) {
            val activePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                color = withAlpha(accent, 230)
                style = Paint.Style.STROKE
                strokeWidth = lineW
                strokeCap = Paint.Cap.ROUND
            }
            canvas.drawLine(left, cy, x, cy, activePaint)
        }
        val dotR = max(2.2f, lineW * 1.45f)
        val dotPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = accent
            style = Paint.Style.FILL
        }
        canvas.drawCircle(x.coerceIn(left + dotR, max(left + dotR, right - dotR)), cy, dotR, dotPaint)
    }

    private fun drawTransportIcon(
        canvas: Canvas,
        kind: String,
        cx: Float,
        cy: Float,
        r: Float,
        color: Int,
        filledHeart: Boolean = false,
    ) {
        val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            this.color = color
            style = Paint.Style.FILL
        }
        when (kind) {
            "prev" -> {
                val barW = max(2f, r * 0.18f)
                canvas.drawRoundRect(RectF(cx - r * 0.56f, cy - r * 0.52f, cx - r * 0.56f + barW, cy + r * 0.52f), barW / 2f, barW / 2f, paint)
                val tri = Path().apply {
                    moveTo(cx - r * 0.28f, cy)
                    lineTo(cx + r * 0.54f, cy - r * 0.52f)
                    lineTo(cx + r * 0.54f, cy + r * 0.52f)
                    close()
                }
                canvas.drawPath(tri, paint)
            }
            "next" -> {
                val barW = max(2f, r * 0.18f)
                canvas.drawRoundRect(RectF(cx + r * 0.56f - barW, cy - r * 0.52f, cx + r * 0.56f, cy + r * 0.52f), barW / 2f, barW / 2f, paint)
                val tri = Path().apply {
                    moveTo(cx + r * 0.28f, cy)
                    lineTo(cx - r * 0.54f, cy - r * 0.52f)
                    lineTo(cx - r * 0.54f, cy + r * 0.52f)
                    close()
                }
                canvas.drawPath(tri, paint)
            }
            "play" -> {
                val tri = Path().apply {
                    moveTo(cx - r * 0.36f, cy - r * 0.56f)
                    lineTo(cx + r * 0.58f, cy)
                    lineTo(cx - r * 0.36f, cy + r * 0.56f)
                    close()
                }
                canvas.drawPath(tri, paint)
            }
            "pause" -> {
                val bw = max(2.4f, r * 0.28f)
                val gap = r * 0.22f
                canvas.drawRoundRect(RectF(cx - gap - bw, cy - r * 0.54f, cx - gap, cy + r * 0.54f), bw / 2f, bw / 2f, paint)
                canvas.drawRoundRect(RectF(cx + gap, cy - r * 0.54f, cx + gap + bw, cy + r * 0.54f), bw / 2f, bw / 2f, paint)
            }
            "like" -> {
                val hp = Path().apply {
                    moveTo(cx, cy + r * 0.56f)
                    cubicTo(cx - r * 0.88f, cy + r * 0.04f, cx - r * 0.72f, cy - r * 0.66f, cx, cy - r * 0.22f)
                    cubicTo(cx + r * 0.72f, cy - r * 0.66f, cx + r * 0.88f, cy + r * 0.04f, cx, cy + r * 0.56f)
                    close()
                }
                if (filledHeart) {
                    canvas.drawPath(hp, paint)
                } else {
                    val stroke = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                        this.color = color
                        style = Paint.Style.STROKE
                        strokeWidth = max(1.6f, r * 0.16f)
                        strokeJoin = Paint.Join.ROUND
                    }
                    canvas.drawPath(hp, stroke)
                }
            }
        }
    }

    /**
     * Renders crisp < 650 KB ARGB_8888 Bitmap for Lockscreen / Home / One UI AOD AppWidget.
     * Transport buttons sit in the bottom 34% horizontal strip (28% | 18% | 18% | 18% | 18%)
     * matching `res/layout/poly_aod_widget.xml` 1:1.
     */
    fun renderWidgetBitmap(context: Context, rawWidthPx: Int = 560, rawHeightPx: Int = 280): Bitmap {
        // Enforce strict Binder-safe ceiling (<= 156,800 pixels = 627,200 bytes ARGB_8888).
        var w = rawWidthPx.coerceIn(280, 640)
        var h = rawHeightPx.coerceIn(160, 380)
        val maxPixels = 560 * 280
        if (w * h > maxPixels) {
            val scale = kotlin.math.sqrt(maxPixels.toDouble() / (w * h).toDouble())
            w = max(240, (w * scale).roundToInt())
            h = max(140, (h * scale).roundToInt())
        }

        val bmp = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bmp)
        val snap = loadSnapshot(context)
        val tf = typeface(context)
        val accent = snap.accentColor
        val u = min(w / 560f, h / 280f)

        // Pure #000000 minimalist OLED rounded card + whisper-thin hairline border
        val cardRect = RectF(1.5f, 1.5f, w - 1.5f, h - 1.5f)
        val cornerR = 44f * u
        val bgPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.BLACK
            style = Paint.Style.FILL
        }
        canvas.drawRoundRect(cardRect, cornerR, cornerR, bgPaint)

        canvas.save()
        val clipPath = Path().apply { addRoundRect(cardRect, cornerR, cornerR, Path.Direction.CW) }
        canvas.clipPath(clipPath)

        val pad = 24f * u
        val topH = if (snap.showControls) h * 0.66f else h.toFloat()
        val hasTrack = snap.title.isNotBlank()
        val idleTitle = if (snap.lang == "en") "My Wave" else "Моя волна"
        val idleSub = "Poly Music"

        if (snap.showClock && snap.mode != "dotMatrix") {
            val nowStr = SimpleDateFormat("HH:mm", Locale.getDefault()).format(Date())
            drawSingleLine(
                canvas = canvas,
                text = nowStr,
                x = w - pad - 34f * u,
                baselineY = pad + 18f * u,
                maxWidth = 90f * u,
                tf = tf,
                sizePx = 19f * u,
                weightBold = false,
                color = withAlpha(Color.WHITE, 190),
                alignCenter = true,
            )
        }

        when (snap.mode) {
            "logo" -> {
                val logoSide = min(topH * 0.68f, w * 0.24f)
                val cx = if (hasTrack) pad + logoSide * 0.54f else w * 0.5f
                val cy = topH * 0.54f
                drawLogo(context, canvas, cx, cy, logoSide, snap.logoVariant, accent, snap.playing, 0.25)
                if (hasTrack) {
                    val tx = cx + logoSide * 0.68f
                    val availW = (w - pad - tx - (if (snap.showClock) 74f * u else 0f)).coerceAtLeast(40f)
                    drawSingleLine(canvas, snap.title, tx, cy - 4f * u, availW, tf, 22f * u, true, withAlpha(Color.WHITE, 235))
                    drawSingleLine(canvas, snap.artist, tx, cy + 21f * u, availW, tf, 16.5f * u, false, withAlpha(Color.WHITE, 115))
                }
            }
            "profile" -> {
                val avSide = min(topH * 0.60f, 88f * u)
                val avRect = RectF(pad, (topH - avSide) * 0.52f, pad + avSide, (topH + avSide) * 0.52f)
                val avatarBmp = decodeCachedFile(snap.avatarPath, 256, isAvatar = true)
                if (avatarBmp != null) {
                    drawRoundedBitmap(canvas, avatarBmp, avRect, avSide / 2f)
                } else {
                    val fb = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = 0xFF14131A.toInt() }
                    canvas.drawOval(avRect, fb)
                    val initial = snap.displayName.firstOrNull()?.uppercaseChar()?.toString() ?: "P"
                    drawSingleLine(canvas, initial, avRect.centerX(), avRect.centerY() + 9f * u, avSide, tf, 26f * u, true, accent, alignCenter = true)
                }
                val ring = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                    style = Paint.Style.STROKE
                    strokeWidth = max(1f, 1.2f * u)
                    color = withAlpha(Color.WHITE, 36)
                }
                canvas.drawOval(avRect, ring)

                val tx = avRect.right + 18f * u
                val availW = (w - pad - tx - (if (snap.showClock) 76f * u else 0f)).coerceAtLeast(40f)
                drawSingleLine(canvas, snap.displayName, tx, avRect.top + 25f * u, availW, tf, 21f * u, true, withAlpha(Color.WHITE, 235))

                val metaParts = mutableListOf<String>()
                if (snap.username.isNotBlank()) metaParts.add("@${snap.username}")
                if (snap.statusBadge.isNotBlank()) metaParts.add(snap.statusBadge)
                if (snap.hours.isNotBlank() && snap.hours != "0") {
                    metaParts.add(if (snap.lang == "en") "${snap.hours} h" else "${snap.hours} ч")
                }
                val metaLine = metaParts.joinToString("  ·  ").ifBlank { "Poly Music" }
                drawSingleLine(canvas, metaLine, tx, avRect.top + 49f * u, availW, tf, 15.5f * u, false, withAlpha(Color.WHITE, 105))

                val trackLine = if (hasTrack) "${snap.title}  ·  ${snap.artist}" else "$idleTitle  ·  $idleSub"
                drawSingleLine(canvas, trackLine, tx, avRect.top + 74f * u, availW, tf, 16f * u, false, withAlpha(Color.WHITE, 175))
            }
            "dotMatrix" -> {
                val artSide = min(topH * 0.72f, 108f * u)
                val artRect = RectF(pad, (topH - artSide) * 0.52f, pad + artSide, (topH + artSide) * 0.52f)
                drawMiniDotMatrixWidgetTile(canvas, artRect, accent, u)

                val tx = artRect.right + 18f * u
                val availW = (w - pad - tx).coerceAtLeast(40f)
                drawSingleLine(
                    canvas,
                    if (hasTrack) snap.title else (snap.statusBadge.ifBlank { "Poly Music" }),
                    tx,
                    artRect.top + 38f * u,
                    availW,
                    tf,
                    22f * u,
                    true,
                    withAlpha(Color.WHITE, 232),
                )
                drawSingleLine(
                    canvas,
                    if (hasTrack) snap.artist else idleTitle,
                    tx,
                    artRect.top + 64f * u,
                    availW,
                    tf,
                    16.5f * u,
                    false,
                    withAlpha(Color.WHITE, 112),
                )
            }
            "zoetropeVinyl" -> {
                val artSide = min(topH * 0.74f, 110f * u)
                val artRect = RectF(pad, (topH - artSide) * 0.54f, pad + artSide, (topH + artSide) * 0.54f)
                val coverBmp = decodeCachedFile(snap.coverPath, 320, isAvatar = false)
                drawZoetropeVinylDisc(
                    canvas = canvas,
                    cx = artRect.centerX(),
                    cy = artRect.centerY(),
                    rDisc = artSide * 0.49f,
                    accent = accent,
                    coverBmp = coverBmp,
                    platterDeg = if (snap.playing) -18f else 0f,
                    strobeDeg = 0f,
                    strobeMix = 0f,
                )

                val tx = artRect.right + 18f * u
                val availW = (w - pad - tx - (if (snap.showClock) 76f * u else 0f)).coerceAtLeast(40f)
                drawSingleLine(canvas, if (hasTrack) snap.title else idleTitle, tx, artRect.top + 30f * u, availW, tf, 22f * u, true, withAlpha(Color.WHITE, 235))
                drawSingleLine(canvas, if (hasTrack) snap.artist else idleSub, tx, artRect.top + 55f * u, availW, tf, 16.5f * u, false, withAlpha(Color.WHITE, 115))
                if (snap.durationSec > 0 && hasTrack) {
                    val pos = snap.livePositionSec()
                    val frac = (pos.toFloat() / snap.durationSec.toFloat()).coerceIn(0f, 1f)
                    drawProgressWave(canvas, tx, w - pad, artRect.top + 80f * u, frac, accent, snap.playing, 0.2, max(2f, 2.8f * u))
                }
            }
            else -> { // "track" or "combo"
                val artSide = min(topH * 0.68f, 104f * u)
                val artRect = RectF(pad, (topH - artSide) * 0.54f, pad + artSide, (topH + artSide) * 0.54f)
                val coverBmp = decodeCachedFile(snap.coverPath, 320, isAvatar = false)
                if (coverBmp != null && !(snap.mode == "track" && snap.vinylCoverInTrack)) {
                    drawRoundedBitmap(canvas, coverBmp, artRect, 20f * u)
                    val rim = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                        style = Paint.Style.STROKE
                        strokeWidth = max(1f, 1.2f * u)
                        color = withAlpha(Color.WHITE, 26)
                    }
                    canvas.drawRoundRect(artRect, 20f * u, 20f * u, rim)
                } else {
                    drawLogo(context, canvas, artRect.centerX(), artRect.centerY(), artSide * 0.92f, if (snap.vinylCoverInTrack) "vinyl" else snap.logoVariant, accent, snap.playing, 0.2)
                }

                val tx = artRect.right + 18f * u
                val availW = (w - pad - tx - (if (snap.showClock) 76f * u else 0f)).coerceAtLeast(40f)
                drawSingleLine(canvas, if (hasTrack) snap.title else idleTitle, tx, artRect.top + 30f * u, availW, tf, 22f * u, true, withAlpha(Color.WHITE, 235))
                drawSingleLine(canvas, if (hasTrack) snap.artist else idleSub, tx, artRect.top + 55f * u, availW, tf, 16.5f * u, false, withAlpha(Color.WHITE, 115))
                if (snap.showLyrics && snap.lyricLine1.isNotBlank()) {
                    drawSingleLine(canvas, snap.lyricLine1, tx, artRect.top + 82f * u, availW, tf, 15.5f * u, false, withAlpha(accent, 215))
                } else if (snap.durationSec > 0 && hasTrack) {
                    val pos = snap.livePositionSec()
                    val frac = (pos.toFloat() / snap.durationSec.toFloat()).coerceIn(0f, 1f)
                    drawProgressWave(canvas, tx, w - pad, artRect.top + 80f * u, frac, accent, snap.playing, 0.2, max(2f, 2.8f * u))
                }
            }
        }

        // Bottom 34% strip aligned with poly_aod_widget.xml weights: 28 | 18 | 18 | 18 | 18
        if (snap.showControls) {
            val stripTop = h * 0.66f
            val sepPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                color = withAlpha(Color.WHITE, 18)
                strokeWidth = 1f
            }
            canvas.drawLine(pad, stripTop, w - pad, stripTop, sepPaint)

            val stripCy = (stripTop + h) * 0.5f
            val leftLabel = if (snap.durationSec > 0 && hasTrack) {
                "${formatSec(snap.livePositionSec())} / ${formatSec(snap.durationSec)}"
            } else {
                "Poly Music"
            }
            drawSingleLine(
                canvas = canvas,
                text = leftLabel,
                x = pad,
                baselineY = stripCy + 6f * u,
                maxWidth = w * 0.28f - pad,
                tf = tf,
                sizePx = 15f * u,
                weightBold = false,
                color = withAlpha(Color.WHITE, 110),
            )

            val rBtn = min((h - stripTop) * 0.28f, 18f * u)
            val prevCx = w * (0.28f + 0.09f)
            val playCx = w * (0.46f + 0.09f)
            val nextCx = w * (0.64f + 0.09f)
            val likeCx = w * (0.82f + 0.09f)

            drawTransportIcon(canvas, "prev", prevCx, stripCy, rBtn * 0.85f, withAlpha(Color.WHITE, 145))
            drawTransportIcon(canvas, if (snap.playing) "pause" else "play", playCx, stripCy, rBtn * 1.05f, withAlpha(Color.WHITE, 235))
            drawTransportIcon(canvas, "next", nextCx, stripCy, rBtn * 0.85f, withAlpha(Color.WHITE, 145))
            drawTransportIcon(
                canvas,
                "like",
                likeCx,
                stripCy,
                rBtn * 0.85f,
                if (snap.liked) accent else withAlpha(Color.WHITE, 130),
                filledHeart = snap.liked,
            )
        }

        canvas.restore()
        val borderPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            strokeWidth = max(1f, 1.2f * u)
            color = withAlpha(Color.WHITE, 24)
        }
        canvas.drawRoundRect(cardRect, cornerR, cornerR, borderPaint)
        return bmp
    }

    @Volatile
    private var cachedSmartPixelKey: Int = -1
    @Volatile
    private var cachedSmartPixelPaint: Paint? = null

    private fun applySmartPixelsMask(canvas: Canvas, width: Int, height: Int, mode: String, phaseStep: Int) {
        if (mode == "off") return
        val modeIdx = when (mode) {
            "light25" -> 1
            "max75" -> 3
            else -> 2 // balanced50
        }
        val step = phaseStep and 3
        val key = (modeIdx shl 4) or step
        var paint = if (cachedSmartPixelKey == key) cachedSmartPixelPaint else null
        if (paint == null) {
            val side = 16
            val bmp = Bitmap.createBitmap(side, side, Bitmap.Config.ARGB_8888)
            val dx = if (step == 1 || step == 2) 1 else 0
            val dy = if (step == 2 || step == 3) 1 else 0
            for (y in 0 until side) {
                for (x in 0 until side) {
                    val maskOff = when (modeIdx) {
                        1 -> ((x + dx) and 1) == 0 && ((y + dy) and 1) == 0
                        3 -> !(((x + dx) and 1) == 0 && ((y + dy) and 1) == 0)
                        else -> ((x + y + (step and 1)) and 1) == 0
                    }
                    bmp.setPixel(x, y, if (maskOff) Color.BLACK else Color.TRANSPARENT)
                }
            }
            paint = Paint().apply {
                isAntiAlias = false
                isFilterBitmap = false
                shader = BitmapShader(bmp, Shader.TileMode.REPEAT, Shader.TileMode.REPEAT)
            }
            cachedSmartPixelKey = key
            cachedSmartPixelPaint = paint
        }
        canvas.drawRect(0f, 0f, width.toFloat(), height.toFloat(), paint)
    }

    /**
     * Renders full-screen pure `#000000` OLED Canvas for Layer B `PolyDreamService`
     * with crDroid-style Smart Pixels physical-pixel rotation and subtle micro-walk.
     */
    fun renderDream(
        context: Context,
        canvas: Canvas,
        width: Int,
        height: Int,
        snap: AodSnapshot,
        phaseSec: Double,
    ): DreamHitRegions {
        canvas.drawColor(Color.BLACK)
        if (width <= 0 || height <= 0) return DreamHitRegions()

        val density = context.resources.displayMetrics.density.coerceAtLeast(1f)
        val dp = { v: Float -> v * density }
        val tf = typeface(context)
        val accent = snap.accentColor

        val walkIdx = ((phaseSec / 45.0).toInt() and 7)
        val shiftX = when (walkIdx) { 1, 2 -> dp(1.5f); 4, 5, 6 -> -dp(1.5f); else -> 0f }
        val shiftY = when (walkIdx) { 2, 3, 4 -> dp(1.5f); 6, 7 -> -dp(1.5f); else -> 0f }
        val smartPhase = ((System.currentTimeMillis() / 30_000L) and 3L).toInt()

        if (snap.mode == "dotMatrix") {
            if (currentRpm > 0f) {
                currentRpm = 0f
                lastFrameNs = 0L
            }
            val hits = renderDotMatrixDream(canvas, width, height, snap, dp, tf, accent, shiftX, shiftY)
            applySmartPixelsMask(canvas, width, height, snap.smartPixels, smartPhase)
            return hits
        }
        if (snap.mode == "zoetropeVinyl") {
            val hits = renderZoetropeVinylDream(canvas, width, height, snap, dp, tf, accent, shiftX, shiftY)
            applySmartPixelsMask(canvas, width, height, snap.smartPixels, smartPhase)
            return hits
        }
        if (currentRpm > 0f) {
            currentRpm = 0f
            lastFrameNs = 0L
        }

        val contentW = min(width.toFloat() - dp(48f), dp(332f)).coerceAtLeast(dp(200f))
        val cx = width * 0.5f + shiftX
        var cursorY = height * 0.20f + shiftY

        val clockSizeDp = when (snap.mode) {
            "logo" -> 56f
            "combo" -> 52f
            "profile" -> 38f
            else -> 44f
        }
        if (snap.showClock) {
            val now = Date()
            val timeStr = SimpleDateFormat("HH:mm", Locale.getDefault()).format(now)
            val loc = if (snap.lang == "en") Locale.ENGLISH else Locale.forLanguageTag("ru")
            val dateBase = SimpleDateFormat("EEE, d MMM", loc).format(now)
            zoetropeClockPaint.textSize = dp(clockSizeDp)
            canvas.drawText(timeStr, cx, cursorY + dp(clockSizeDp), zoetropeClockPaint)
            val subY = cursorY + dp(clockSizeDp + 20f)
            val subColor = withAlpha(Color.WHITE, 96)
            if (snap.streak > 0) {
                val prefix = "$dateBase  ·  "
                val numStr = "${snap.streak}"
                val tp = TextPaint(Paint.ANTI_ALIAS_FLAG).apply {
                    typeface = tf
                    textSize = dp(12f)
                    color = subColor
                }
                val iconSize = dp(12f)
                val gap = dp(4f)
                val wPrefix = tp.measureText(prefix)
                val wNum = tp.measureText(numStr)
                val totalW = wPrefix + iconSize + gap + wNum
                val startX = cx - totalW * 0.5f
                canvas.drawText(prefix, startX, subY, tp)
                drawEyeFlameGlyph(canvas, startX + wPrefix, subY - iconSize * 0.85f, iconSize, subColor)
                canvas.drawText(numStr, startX + wPrefix + iconSize + gap, subY, tp)
            } else {
                drawSingleLine(canvas, dateBase, cx, subY, contentW, tf, dp(12f), false, subColor, alignCenter = true)
            }
            cursorY += dp(clockSizeDp + 44f)
        } else {
            cursorY += dp(28f)
        }

        val hasTrack = snap.title.isNotBlank()
        val idleTitle = if (snap.lang == "en") "My Wave" else "Моя волна"
        val idleSub = "Poly Music"

        when (snap.mode) {
            "logo" -> {
                val logoSize = dp(132f)
                drawLogo(context, canvas, cx, cursorY + logoSize * 0.5f, logoSize, snap.logoVariant, accent, snap.playing, phaseSec)
                cursorY += logoSize + dp(20f)
                if (hasTrack) {
                    val cap = if (snap.artist.isNotBlank()) "${snap.title}  ·  ${snap.artist}" else snap.title
                    drawSingleLine(canvas, cap, cx, cursorY + dp(14f), contentW, tf, dp(13f), false, withAlpha(Color.WHITE, 115), alignCenter = true)
                    cursorY += dp(28f)
                }
            }
            "profile" -> {
                val avSize = dp(54f)
                val avRect = RectF(cx - avSize / 2f, cursorY, cx + avSize / 2f, cursorY + avSize)
                val avatarBmp = decodeCachedFile(snap.avatarPath, 256, isAvatar = true)
                if (avatarBmp != null) {
                    drawRoundedBitmap(canvas, avatarBmp, avRect, avSize / 2f)
                } else {
                    val fb = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = 0xFF14131A.toInt() }
                    canvas.drawOval(avRect, fb)
                    val initial = snap.displayName.firstOrNull()?.uppercaseChar()?.toString() ?: "P"
                    drawSingleLine(canvas, initial, cx, avRect.centerY() + dp(7f), avSize, tf, dp(20f), true, accent, alignCenter = true)
                }
                val ring = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                    style = Paint.Style.STROKE
                    strokeWidth = dp(1f)
                    color = withAlpha(Color.WHITE, 36)
                }
                canvas.drawOval(avRect, ring)
                cursorY += avSize + dp(14f)

                drawSingleLine(canvas, snap.displayName, cx, cursorY + dp(12f), contentW, tf, dp(16f), true, withAlpha(Color.WHITE, 235), alignCenter = true)
                cursorY += dp(20f)

                val metaParts = mutableListOf<String>()
                if (snap.username.isNotBlank()) metaParts.add("@${snap.username}")
                if (snap.statusBadge.isNotBlank()) metaParts.add(snap.statusBadge)
                if (snap.hours.isNotBlank() && snap.hours != "0") {
                    metaParts.add(if (snap.lang == "en") "${snap.hours} h" else "${snap.hours} ч")
                }
                if (metaParts.isNotEmpty()) {
                    drawSingleLine(canvas, metaParts.joinToString("  ·  "), cx, cursorY + dp(10f), contentW, tf, dp(12f), false, withAlpha(Color.WHITE, 98), alignCenter = true)
                    cursorY += dp(24f)
                }

                val divPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                    color = withAlpha(Color.WHITE, 22)
                    strokeWidth = dp(1f)
                }
                canvas.drawLine(cx - dp(14f), cursorY, cx + dp(14f), cursorY, divPaint)
                cursorY += dp(16f)

                val rowW = min(contentW, dp(268f))
                val rowLeft = cx - rowW * 0.5f
                val thumbS = dp(40f)
                val thumbRect = RectF(rowLeft, cursorY, rowLeft + thumbS, cursorY + thumbS)
                val coverBmp = decodeCachedFile(snap.coverPath, 256, isAvatar = false)
                if (coverBmp != null) {
                    drawRoundedBitmap(canvas, coverBmp, thumbRect, dp(11f))
                } else {
                    drawLogo(context, canvas, thumbRect.centerX(), thumbRect.centerY(), thumbS * 0.78f, "classic", accent, snap.playing, phaseSec)
                }
                val textX = thumbRect.right + dp(12f)
                val textW = (rowLeft + rowW - textX).coerceAtLeast(dp(40f))
                drawSingleLine(canvas, if (hasTrack) snap.title else idleTitle, textX, thumbRect.top + dp(16f), textW, tf, dp(14f), true, withAlpha(Color.WHITE, 230))
                drawSingleLine(canvas, if (hasTrack) snap.artist else idleSub, textX, thumbRect.top + dp(34f), textW, tf, dp(12f), false, withAlpha(Color.WHITE, 102))
                cursorY += thumbS + dp(12f)
                if (snap.durationSec > 0 && hasTrack) {
                    val frac = (snap.livePositionSec().toFloat() / snap.durationSec.toFloat()).coerceIn(0f, 1f)
                    drawProgressWave(canvas, rowLeft, rowLeft + rowW, cursorY, frac, accent, snap.playing, phaseSec, dp(2.4f))
                    cursorY += dp(14f)
                }
            }
            "combo" -> {
                val rowW = min(contentW, dp(268f))
                val rowLeft = cx - rowW * 0.5f
                val thumbS = dp(42f)
                val thumbRect = RectF(rowLeft, cursorY, rowLeft + thumbS, cursorY + thumbS)
                val coverBmp = decodeCachedFile(snap.coverPath, 256, isAvatar = false)
                if (coverBmp != null) {
                    drawRoundedBitmap(canvas, coverBmp, thumbRect, dp(11f))
                } else {
                    drawLogo(context, canvas, thumbRect.centerX(), thumbRect.centerY(), thumbS * 0.78f, "classic", accent, snap.playing, phaseSec)
                }
                val textX = thumbRect.right + dp(12f)
                val textW = (rowLeft + rowW - textX).coerceAtLeast(dp(40f))
                drawSingleLine(canvas, if (hasTrack) snap.title else idleTitle, textX, thumbRect.top + dp(17f), textW, tf, dp(14.5f), true, withAlpha(Color.WHITE, 232))
                drawSingleLine(canvas, if (hasTrack) snap.artist else idleSub, textX, thumbRect.top + dp(35f), textW, tf, dp(12f), false, withAlpha(Color.WHITE, 104))
                cursorY += thumbS + dp(12f)
                if (snap.durationSec > 0 && hasTrack) {
                    val frac = (snap.livePositionSec().toFloat() / snap.durationSec.toFloat()).coerceIn(0f, 1f)
                    drawProgressWave(canvas, rowLeft, rowLeft + rowW, cursorY, frac, accent, snap.playing, phaseSec, dp(2.4f))
                    cursorY += dp(14f)
                }
            }
            else -> { // "track"
                val blockW = min(contentW, dp(212f))
                val blockLeft = cx - blockW * 0.5f
                val coverSide = min(blockW, dp(184f))
                val coverRect = RectF(cx - coverSide / 2f, cursorY, cx + coverSide / 2f, cursorY + coverSide)
                val coverBmp = decodeCachedFile(snap.coverPath, 384, isAvatar = false)
                if (coverBmp != null && !snap.vinylCoverInTrack) {
                    drawRoundedBitmap(canvas, coverBmp, coverRect, dp(22f))
                    val rim = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                        style = Paint.Style.STROKE
                        strokeWidth = dp(1f)
                        color = withAlpha(Color.WHITE, 22)
                    }
                    canvas.drawRoundRect(coverRect, dp(22f), dp(22f), rim)
                } else {
                    drawLogo(context, canvas, cx, coverRect.centerY(), coverSide, if (snap.vinylCoverInTrack) "vinyl" else snap.logoVariant, accent, snap.playing, phaseSec)
                }
                cursorY += coverSide + dp(20f)

                drawSingleLine(canvas, if (hasTrack) snap.title else idleTitle, blockLeft, cursorY + dp(14f), blockW, tf, dp(16.5f), true, withAlpha(Color.WHITE, 240))
                cursorY += dp(20f)
                drawSingleLine(canvas, if (hasTrack) snap.artist else idleSub, blockLeft, cursorY + dp(12f), blockW, tf, dp(13f), false, withAlpha(Color.WHITE, 112))
                cursorY += dp(24f)

                if (snap.durationSec > 0 && hasTrack) {
                    val pos = snap.livePositionSec()
                    val frac = (pos.toFloat() / snap.durationSec.toFloat()).coerceIn(0f, 1f)
                    drawProgressWave(canvas, blockLeft, blockLeft + blockW, cursorY, frac, accent, snap.playing, phaseSec, dp(2.6f))
                    cursorY += dp(16f)
                    drawSingleLine(canvas, formatSec(pos), blockLeft, cursorY, dp(64f), tf, dp(10.5f), false, withAlpha(Color.WHITE, 84))
                    val durTxt = formatSec(snap.durationSec)
                    val durPaint = TextPaint(Paint.ANTI_ALIAS_FLAG).apply {
                        typeface = tf
                        textSize = dp(10.5f)
                        color = withAlpha(Color.WHITE, 84)
                        textAlign = Paint.Align.RIGHT
                    }
                    canvas.drawText(durTxt, blockLeft + blockW, cursorY, durPaint)
                    cursorY += dp(12f)
                }
            }
        }

        // Optional 2-line synced OLED karaoke lyrics
        if (snap.showLyrics && (snap.lyricLine1.isNotBlank() || snap.lyricLine2.isNotBlank())) {
            cursorY += dp(6f)
            if (snap.lyricLine1.isNotBlank()) {
                drawSingleLine(canvas, snap.lyricLine1, cx, cursorY + dp(14f), contentW, tf, dp(15f), true, accent, alignCenter = true)
                cursorY += dp(22f)
            }
            if (snap.lyricLine2.isNotBlank()) {
                drawSingleLine(canvas, snap.lyricLine2, cx, cursorY + dp(14f), contentW, tf, dp(13.5f), false, withAlpha(Color.WHITE, 110), alignCenter = true)
                cursorY += dp(22f)
            }
        }

        // Optional minimal OLED transport (always on for "combo": prev / play-stop / next, no like)
        if (!snap.showControls && snap.mode != "combo") {
            applySmartPixelsMask(canvas, width, height, snap.smartPixels, smartPhase)
            return DreamHitRegions()
        }

        cursorY += dp(14f)
        val btnSpacing = dp(64f)
        val prevCx = cx - btnSpacing
        val playCx = cx
        val nextCx = cx + btnSpacing
        val btnCy = min(cursorY + dp(20f), height - dp(56f))
        val rIcon = dp(10.5f)
        val hitHalf = dp(26f)

        drawTransportIcon(canvas, "prev", prevCx, btnCy, rIcon, withAlpha(Color.WHITE, 125))
        drawTransportIcon(canvas, if (snap.playing) "pause" else "play", playCx, btnCy, rIcon * 1.2f, withAlpha(Color.WHITE, 230))
        drawTransportIcon(canvas, "next", nextCx, btnCy, rIcon, withAlpha(Color.WHITE, 125))

        applySmartPixelsMask(canvas, width, height, snap.smartPixels, smartPhase)
        return DreamHitRegions(
            prevRect = RectF(prevCx - hitHalf, btnCy - hitHalf, prevCx + hitHalf, btnCy + hitHalf),
            playRect = RectF(playCx - hitHalf, btnCy - hitHalf, playCx + hitHalf, btnCy + hitHalf),
            nextRect = RectF(nextCx - hitHalf, btnCy - hitHalf, nextCx + hitHalf, btnCy + hitHalf),
        )
    }
}
