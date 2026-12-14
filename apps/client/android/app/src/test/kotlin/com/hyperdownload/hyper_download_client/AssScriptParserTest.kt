package com.hyperdownload.hyper_download_client

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class AssScriptParserTest {
    @Test
    fun parsesScriptInfoStyleAndEscapedArabicDialogues() {
        val ass = "\uFEFF" + """
            [Script Info]
            Title: HyperDownload Subtitles
            ScriptType: v4.00+
            PlayResX: 1080
            PlayResY: 1920

            [V4+ Styles]
            Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
            Style: Default,sans-serif,52,&H00FFFFFF,&H000000FF,&H00000000,&H80000000,-1,0,0,0,100,100,0,0,1,3.2,2.0,2,65,65,106,1

            [Events]
            Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
            Dialogue: 0,0:00:00.50,0:00:03.75,Default,,0,0,0,,{"\pos(0,0)"}\u202Bمرحباً بكم في Flutter\Nواجهة API نظيفة\u202C
            Dialogue: 0,0:00:04.00,0:00:06.25,Default,,0,0,0,,Testing \{braces\} and \\New, with comma!
        """.trimIndent().replace("\\u202B", "\u202B").replace("\\u202C", "\u202C")

        val parsed = AssScriptParser.parse(ass)
        assertEquals(1080, parsed.playResX)
        assertEquals(1920, parsed.playResY)
        assertEquals("sans-serif", parsed.style.fontName)
        assertEquals(52f, parsed.style.fontSize, 0.01f)
        assertTrue(parsed.style.bold)
        assertEquals(3.2f, parsed.style.outlineWidth, 0.01f)
        assertEquals(2.0f, parsed.style.shadowDepth, 0.01f)
        assertEquals(65, parsed.style.marginL)
        assertEquals(106, parsed.style.marginV)

        assertEquals(2, parsed.cues.size)
        val first = parsed.cues[0]
        assertEquals(500_000L, first.startUs)
        assertEquals(3_750_000L, first.endUs)
        assertEquals("\u202Bمرحباً بكم في Flutter\nواجهة API نظيفة\u202C", first.text)

        val second = parsed.cues[1]
        assertEquals(4_000_000L, second.startUs)
        assertEquals(6_250_000L, second.endUs)
        assertEquals("Testing {braces} and \\New, with comma!", second.text)
    }

    @Test
    fun parseTimestampHandlesVaryingFractionalDigits() {
        assertEquals(0L, AssScriptParser.parseTimestampUs("0:00:00.00"))
        assertEquals(65_500_000L, AssScriptParser.parseTimestampUs("0:01:05.5"))
        assertEquals(3_661_250_000L, AssScriptParser.parseTimestampUs("1:01:01.250"))
    }
}
