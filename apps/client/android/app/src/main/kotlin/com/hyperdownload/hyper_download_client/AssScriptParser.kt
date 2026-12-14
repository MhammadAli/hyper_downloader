package com.hyperdownload.hyper_download_client

import java.io.File
import kotlin.math.roundToLong

data class AssStyleSpec(
    val fontName: String = "sans-serif",
    val fontSize: Float = 48f,
    val bold: Boolean = true,
    val outlineWidth: Float = 3.0f,
    val shadowDepth: Float = 1.8f,
    val marginL: Int = 60,
    val marginR: Int = 60,
    val marginV: Int = 54,
)

data class AssDialogueCue(
    val startUs: Long,
    val endUs: Long,
    val text: String,
)

data class ParsedAssScript(
    val playResX: Int,
    val playResY: Int,
    val style: AssStyleSpec,
    val cues: List<AssDialogueCue>,
)

/**
 * Lightweight parser for `.ass` scripts emitted by pure-Dart `AssSubtitleRenderer`.
 */
object AssScriptParser {
    private val overrideTagRegex = Regex("""\{[^}]*\}""")
    private val timestampRegex = Regex("""^(\d+):(\d{1,2}):(\d{1,2})[.:](\d{1,3})$""")

    fun parseFile(file: File): ParsedAssScript {
        val raw = file.readText(Charsets.UTF_8)
        return parse(raw)
    }

    fun parse(rawContent: String): ParsedAssScript {
        val content = rawContent.removePrefix("\uFEFF")
        var playResX = 1920
        var playResY = 1080
        var style = AssStyleSpec()
        val cues = mutableListOf<AssDialogueCue>()

        var section = ""
        for (rawLine in content.lineSequence()) {
            val line = rawLine.trim()
            if (line.isEmpty() || line.startsWith(";")) continue
            if (line.startsWith("[") && line.endsWith("]")) {
                section = line.lowercase()
                continue
            }

            when (section) {
                "[script info]" -> {
                    when {
                        line.startsWith("PlayResX:", ignoreCase = true) -> {
                            line.substringAfter(':').trim().toIntOrNull()
                                ?.takeIf { it > 0 }?.let { playResX = it }
                        }

                        line.startsWith("PlayResY:", ignoreCase = true) -> {
                            line.substringAfter(':').trim().toIntOrNull()
                                ?.takeIf { it > 0 }?.let { playResY = it }
                        }
                    }
                }

                "[v4+ styles]", "[v4 styles]" -> {
                    if (line.startsWith("Style:", ignoreCase = true)) {
                        parseStyleLine(line.substringAfter(':').trim())?.let { parsedStyle ->
                            style = parsedStyle
                        }
                    }
                }

                "[events]" -> {
                    if (line.startsWith("Dialogue:", ignoreCase = true)) {
                        parseDialogueLine(line.substringAfter(':').trim())?.let { cue ->
                            cues.add(cue)
                        }
                    }
                }
            }
        }

        cues.sortBy { it.startUs }
        return ParsedAssScript(
            playResX = playResX,
            playResY = playResY,
            style = style,
            cues = cues,
        )
    }

    private fun parseStyleLine(raw: String): AssStyleSpec? {
        val parts = raw.split(',').map { it.trim() }
        if (parts.size < 22) return null
        val fontName = parts[1].ifBlank { "sans-serif" }
        val fontSize = parts[2].toFloatOrNull()?.takeIf { it > 0f } ?: 48f
        val boldVal = parts[7].toIntOrNull() ?: -1
        val outline = parts[16].toFloatOrNull()?.coerceAtLeast(0f) ?: 3.0f
        val shadow = parts[17].toFloatOrNull()?.coerceAtLeast(0f) ?: 1.8f
        val marginL = parts[19].toIntOrNull()?.coerceAtLeast(0) ?: 60
        val marginR = parts[20].toIntOrNull()?.coerceAtLeast(0) ?: 60
        val marginV = parts[21].toIntOrNull()?.coerceAtLeast(0) ?: 54
        return AssStyleSpec(
            fontName = fontName,
            fontSize = fontSize,
            bold = boldVal != 0,
            outlineWidth = outline,
            shadowDepth = shadow,
            marginL = marginL,
            marginR = marginR,
            marginV = marginV,
        )
    }

    private fun parseDialogueLine(raw: String): AssDialogueCue? {
        // Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        val parts = raw.split(',', limit = 10)
        if (parts.size < 10) return null
        val startUs = parseTimestampUs(parts[1].trim()) ?: return null
        val endUs = parseTimestampUs(parts[2].trim()) ?: return null
        val safeEndUs = if (endUs > startUs) endUs else startUs + 100_000L
        val decodedText = decodeAssText(parts[9])
        if (decodedText.isBlank()) return null
        return AssDialogueCue(
            startUs = startUs,
            endUs = safeEndUs,
            text = decodedText,
        )
    }

    fun parseTimestampUs(raw: String): Long? {
        val match = timestampRegex.matchEntire(raw.trim()) ?: return null
        val hours = match.groupValues[1].toLongOrNull() ?: return null
        val mins = match.groupValues[2].toLongOrNull() ?: return null
        val secs = match.groupValues[3].toLongOrNull() ?: return null
        val fracRaw = match.groupValues[4]
        val millis = when (fracRaw.length) {
            1 -> fracRaw.toLong() * 100L
            2 -> fracRaw.toLong() * 10L
            else -> fracRaw.substring(0, 3).toLong()
        }
        val totalMs = (((hours * 60L + mins) * 60L) + secs) * 1000L + millis
        return (totalMs.toDouble() * 1000.0).roundToLong()
    }

    fun decodeAssText(raw: String): String {
        val braceOpenMarker = "\u0000OB\u0000"
        val braceCloseMarker = "\u0000CB\u0000"
        val slashMarker = "\u0000SL\u0000"

        var s = raw
            .replace("\\\\", slashMarker)
            .replace("\\{", braceOpenMarker)
            .replace("\\}", braceCloseMarker)
        s = overrideTagRegex.replace(s, "")
        s = s
            .replace("\\N", "\n")
            .replace("\\n", "\n")
            .replace("\\h", "\u00A0")
            .replace(braceOpenMarker, "{")
            .replace(braceCloseMarker, "}")
            .replace(slashMarker, "\\")
        return s.trim()
    }
}
