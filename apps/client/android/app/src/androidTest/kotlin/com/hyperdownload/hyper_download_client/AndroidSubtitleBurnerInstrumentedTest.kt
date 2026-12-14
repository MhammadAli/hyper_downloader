package com.hyperdownload.hyper_download_client

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.media.MediaMetadataRetriever
import android.media.MediaMuxer
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.io.File
import java.io.FileOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.PI
import kotlin.math.sin

@RunWith(AndroidJUnit4::class)
class AndroidSubtitleBurnerInstrumentedTest {

    @Test
    fun burnsLandscapeAndRotatedPortraitArabicEnglishSubtitlesWithCorrectOrientation() {
        val ctx = InstrumentationRegistry.getInstrumentation().targetContext
        val ffmpegExe = File(ctx.applicationInfo.nativeLibraryDir, "libffmpeg.so").absolutePath
        assertTrue("libffmpeg.so missing at $ffmpegExe", File(ffmpegExe).isFile)

        val workDir = File(ctx.cacheDir, "burn_instrument_test_${System.currentTimeMillis()}").apply {
            mkdirs()
        }
        val previewDir = ctx.getExternalFilesDir(null) ?: workDir
        try {
            // 1. Test landscape 640x360 with AAC audio.
            val landscapeVideoOnly = File(workDir, "landscape_raw.mp4")
            createSyntheticVideoMp4(
                outFile = landscapeVideoOnly,
                width = 640,
                height = 360,
                orientationHint = 0,
                durationMs = 1500,
            )
            val wavFile = File(workDir, "tone.wav")
            createSyntheticWav(wavFile, durationMs = 1500)

            val landscapeInput = File(workDir, "landscape_input.mp4")
            muxVideoAndWavToMp4(ffmpegExe, landscapeVideoOnly, wavFile, landscapeInput)

            val landscapeProbed = AndroidSubtitleBurner.probeVideo(landscapeInput.absolutePath)
            assertEquals(640, landscapeProbed.width)
            assertEquals(360, landscapeProbed.height)
            assertEquals(0, landscapeProbed.rotationDegrees)
            assertTrue(landscapeProbed.hasAudio)

            val landscapeAss = File(workDir, "landscape.ass")
            landscapeAss.writeText(
                buildSampleAss(width = 640, height = 360),
                Charsets.UTF_8,
            )
            val landscapeBurned = File(workDir, "landscape_burned.mp4")
            val progressSeen = mutableListOf<Double>()
            AndroidSubtitleBurner.burnSubtitles(
                inputVideoPath = landscapeInput.absolutePath,
                assPath = landscapeAss.absolutePath,
                outputVideoPath = landscapeBurned.absolutePath,
                ffmpegExe = ffmpegExe,
                stagingDir = workDir,
                cancelFlag = AtomicBoolean(false),
                onSubprocessAttach = {},
                onProgress = { f, _ -> progressSeen.add(f) },
            )
            assertTrue(landscapeBurned.isFile && landscapeBurned.length() > 1024L)
            assertTrue("Expected burn progress callbacks", progressSeen.any { it >= 0.99 })

            val landscapeOutProbed = AndroidSubtitleBurner.probeVideo(landscapeBurned.absolutePath)
            assertEquals(640, landscapeOutProbed.width)
            assertEquals(360, landscapeOutProbed.height)
            assertEquals(0, landscapeOutProbed.rotationDegrees)
            assertTrue(landscapeOutProbed.hasAudio)

            val landscapeFrame = extractFrameBitmap(landscapeBurned, timeUs = 750_000L)
            saveDebugPng(landscapeFrame, File(previewDir, "burned_landscape_frame.png"))
            assertCornerMarkerRed(landscapeFrame, expectLeft = true, expectTop = true)
            assertWhiteSubtitlePixelsInBottomBand(landscapeFrame)

            // 2. Test 90°-rotated portrait MP4 (coded 640x360, orientationHint=90 -> display 360x640).
            val portraitRaw = File(workDir, "portrait_raw.mp4")
            createSyntheticVideoMp4(
                outFile = portraitRaw,
                width = 640,
                height = 360,
                orientationHint = 90,
                durationMs = 1500,
            )
            val portraitInput = File(workDir, "portrait_input.mp4")
            muxVideoAndWavToMp4(ffmpegExe, portraitRaw, wavFile, portraitInput, rotation = 90)

            val portraitProbed = AndroidSubtitleBurner.probeVideo(portraitInput.absolutePath)
            assertEquals(360, portraitProbed.width)
            assertEquals(640, portraitProbed.height)
            assertEquals(90, portraitProbed.rotationDegrees)

            val portraitAss = File(workDir, "portrait.ass")
            portraitAss.writeText(
                buildSampleAss(width = 360, height = 640),
                Charsets.UTF_8,
            )
            val portraitBurned = File(workDir, "portrait_burned.mp4")
            AndroidSubtitleBurner.burnSubtitles(
                inputVideoPath = portraitInput.absolutePath,
                assPath = portraitAss.absolutePath,
                outputVideoPath = portraitBurned.absolutePath,
                ffmpegExe = ffmpegExe,
                stagingDir = workDir,
                cancelFlag = AtomicBoolean(false),
                onSubprocessAttach = {},
                onProgress = { _, _ -> },
            )

            val portraitOutProbed = AndroidSubtitleBurner.probeVideo(portraitBurned.absolutePath)
            assertEquals(360, portraitOutProbed.width)
            assertEquals(640, portraitOutProbed.height)
            assertEquals(0, portraitOutProbed.rotationDegrees)
            assertTrue(portraitOutProbed.hasAudio)

            val portraitFrame = extractFrameBitmap(portraitBurned, timeUs = 750_000L)
            saveDebugPng(portraitFrame, File(previewDir, "burned_portrait_frame.png"))
            // After 90° clockwise rotation, original top-left red marker moves to top-right!
            assertCornerMarkerRed(portraitFrame, expectLeft = false, expectTop = true)
            assertWhiteSubtitlePixelsInBottomBand(portraitFrame)

            // 3. Test libffmpeg.so AAC audio extraction on burned MP4 (used for Groq transcription).
            val extractedAudio = File(workDir, "extracted.m4a")
            runFfmpeg(
                ffmpegExe,
                "-y", "-hide_banner", "-loglevel", "error",
                "-i", landscapeBurned.absolutePath,
                "-vn", "-ac", "1", "-ar", "16000", "-c:a", "aac", "-b:a", "64k",
                "-movflags", "+faststart",
                extractedAudio.absolutePath,
            )
            assertTrue(extractedAudio.isFile && extractedAudio.length() > 1000L)
        } finally {
            workDir.deleteRecursively()
        }
    }

    private fun buildSampleAss(width: Int, height: Int): String {
        val isPortrait = height > width
        val fontSize = if (isPortrait) (width * 0.055).toInt() else (height * 0.065).toInt()
        val marginH = (width * 0.06).toInt()
        val marginV = (height * 0.06).toInt()
        return "\uFEFF" + """
            [Script Info]
            Title: Test
            ScriptType: v4.00+
            PlayResX: $width
            PlayResY: $height

            [V4+ Styles]
            Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
            Style: Default,sans-serif,$fontSize,&H00FFFFFF,&H000000FF,&H00000000,&H80000000,-1,0,0,0,100,100,0,0,1,2.5,1.5,2,$marginH,$marginH,$marginV,1

            [Events]
            Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
            Dialogue: 0,0:00:00.10,0:00:01.40,Default,,0,0,0,,${'\u202B'}مرحباً بكم في تطبيق Flutter\Nمع دعم واجهة API كاملة${'\u202C'}
        """.trimIndent()
    }

    private fun createSyntheticVideoMp4(
        outFile: File,
        width: Int,
        height: Int,
        orientationHint: Int,
        durationMs: Int,
    ) {
        val format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, width, height).apply {
            setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface)
            setInteger(MediaFormat.KEY_BIT_RATE, 1_500_000)
            setInteger(MediaFormat.KEY_FRAME_RATE, 20)
            setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 1)
        }
        val encoder = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
        encoder.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
        val surface = encoder.createInputSurface()
        encoder.start()

        val muxer = MediaMuxer(outFile.absolutePath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
        muxer.setOrientationHint(orientationHint)

        val bgPaint = Paint().apply { color = Color.rgb(20, 40, 90) }
        val markerPaint = Paint().apply { color = Color.RED }
        val info = MediaCodec.BufferInfo()
        var trackIdx = -1
        var muxerStarted = false
        val totalFrames = (durationMs * 20) / 1000

        for (i in 0 until totalFrames) {
            val canvas: Canvas = surface.lockCanvas(null)
            try {
                canvas.drawRect(0f, 0f, width.toFloat(), height.toFloat(), bgPaint)
                // Red marker in top-left of coded frame to verify orientation handling.
                canvas.drawRect(12f, 12f, 84f, 84f, markerPaint)
            } finally {
                surface.unlockCanvasAndPost(canvas)
            }
            while (true) {
                val status = encoder.dequeueOutputBuffer(info, 2000L)
                if (status == MediaCodec.INFO_TRY_AGAIN_LATER) break
                if (status == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                    trackIdx = muxer.addTrack(encoder.outputFormat)
                    muxer.start()
                    muxerStarted = true
                } else if (status >= 0) {
                    val buf = encoder.getOutputBuffer(status)!!
                    if ((info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0) info.size = 0
                    if (info.size > 0 && muxerStarted) {
                        info.presentationTimeUs = i * 50_000L
                        buf.position(info.offset)
                        buf.limit(info.offset + info.size)
                        muxer.writeSampleData(trackIdx, buf, info)
                    }
                    encoder.releaseOutputBuffer(status, false)
                }
            }
        }
        encoder.signalEndOfInputStream()
        while (true) {
            val status = encoder.dequeueOutputBuffer(info, 10_000L)
            if (status == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                trackIdx = muxer.addTrack(encoder.outputFormat)
                muxer.start()
                muxerStarted = true
            } else if (status >= 0) {
                val buf = encoder.getOutputBuffer(status)!!
                if ((info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0) info.size = 0
                if (info.size > 0 && muxerStarted) {
                    buf.position(info.offset)
                    buf.limit(info.offset + info.size)
                    muxer.writeSampleData(trackIdx, buf, info)
                }
                encoder.releaseOutputBuffer(status, false)
                if ((info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) break
            }
        }
        if (muxerStarted) muxer.stop()
        muxer.release()
        encoder.stop()
        encoder.release()
        surface.release()
    }

    private fun createSyntheticWav(outFile: File, durationMs: Int) {
        val sampleRate = 16000
        val numSamples = (sampleRate * durationMs) / 1000
        val dataBytes = numSamples * 2
        val buf = ByteBuffer.allocate(44 + dataBytes).order(ByteOrder.LITTLE_ENDIAN)
        buf.put("RIFF".toByteArray(Charsets.US_ASCII))
        buf.putInt(36 + dataBytes)
        buf.put("WAVEfmt ".toByteArray(Charsets.US_ASCII))
        buf.putInt(16)
        buf.putShort(1) // PCM
        buf.putShort(1) // mono
        buf.putInt(sampleRate)
        buf.putInt(sampleRate * 2)
        buf.putShort(2)
        buf.putShort(16)
        buf.put("data".toByteArray(Charsets.US_ASCII))
        buf.putInt(dataBytes)
        for (i in 0 until numSamples) {
            val sample = (sin(2.0 * PI * 440.0 * i / sampleRate) * 8000.0).toInt().toShort()
            buf.putShort(sample)
        }
        outFile.writeBytes(buf.array())
    }

    private fun muxVideoAndWavToMp4(
        ffmpegExe: String,
        videoFile: File,
        wavFile: File,
        outFile: File,
        rotation: Int = 0,
    ) {
        val args = mutableListOf(
            ffmpegExe, "-y", "-hide_banner", "-loglevel", "error",
            "-i", videoFile.absolutePath,
            "-i", wavFile.absolutePath,
            "-c:v", "copy",
            "-c:a", "aac", "-b:a", "96k",
            "-shortest",
        )
        if (rotation != 0) {
            args.addAll(listOf("-metadata:s:v:0", "rotate=$rotation"))
        }
        args.add(outFile.absolutePath)
        runFfmpeg(*args.toTypedArray())
    }

    private fun runFfmpeg(vararg cmd: String) {
        val proc = ProcessBuilder(*cmd).redirectErrorStream(true).start()
        val out = proc.inputStream.bufferedReader().readText()
        val rc = proc.waitFor()
        assertEquals("FFmpeg failed: $out", 0, rc)
    }

    private fun extractFrameBitmap(mp4File: File, timeUs: Long): Bitmap {
        val retriever = MediaMetadataRetriever()
        return try {
            retriever.setDataSource(mp4File.absolutePath)
            retriever.getFrameAtTime(timeUs, MediaMetadataRetriever.OPTION_CLOSEST)
                ?: error("Could not extract frame at $timeUs from ${mp4File.absolutePath}")
        } finally {
            retriever.release()
        }
    }

    private fun saveDebugPng(bitmap: Bitmap, dest: File) {
        FileOutputStream(dest).use { out ->
            bitmap.compress(Bitmap.CompressFormat.PNG, 100, out)
        }
    }

    private fun assertCornerMarkerRed(bitmap: Bitmap, expectLeft: Boolean, expectTop: Boolean) {
        val sampleX = if (expectLeft) 48 else bitmap.width - 48
        val sampleY = if (expectTop) 48 else bitmap.height - 48
        val pixel = bitmap.getPixel(sampleX, sampleY)
        assertTrue(
            "Expected red corner marker at ($sampleX,$sampleY) in ${bitmap.width}x${bitmap.height}, " +
                "got RGB(${Color.red(pixel)},${Color.green(pixel)},${Color.blue(pixel)})",
            Color.red(pixel) > 150 && Color.green(pixel) < 90 && Color.blue(pixel) < 90,
        )
    }

    private fun assertWhiteSubtitlePixelsInBottomBand(bitmap: Bitmap) {
        var whiteCount = 0
        val yStart = (bitmap.height * 0.65).toInt()
        for (y in yStart until bitmap.height) {
            for (x in 0 until bitmap.width) {
                val p = bitmap.getPixel(x, y)
                if (Color.red(p) > 200 && Color.green(p) > 200 && Color.blue(p) > 200) {
                    whiteCount++
                }
            }
        }
        assertTrue(
            "Expected bright subtitle pixels in bottom band of ${bitmap.width}x${bitmap.height}, found $whiteCount",
            whiteCount > 150,
        )
    }
}
