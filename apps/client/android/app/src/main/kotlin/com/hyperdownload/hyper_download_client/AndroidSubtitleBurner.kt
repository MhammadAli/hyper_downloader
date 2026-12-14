package com.hyperdownload.hyper_download_client

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.SurfaceTexture
import android.graphics.Typeface
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMetadataRetriever
import android.media.MediaMuxer
import android.opengl.EGL14
import android.opengl.EGLConfig
import android.opengl.EGLContext
import android.opengl.EGLDisplay
import android.opengl.EGLExt
import android.opengl.EGLSurface
import android.opengl.GLES11Ext
import android.opengl.GLES20
import android.opengl.GLUtils
import android.opengl.Matrix
import android.os.Handler
import android.os.HandlerThread
import android.text.Layout
import android.text.StaticLayout
import android.text.TextDirectionHeuristics
import android.text.TextPaint
import android.util.Log
import android.view.Surface
import org.json.JSONObject
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.FloatBuffer
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.locks.ReentrantLock
import kotlin.concurrent.withLock
import kotlin.math.max
import kotlin.math.roundToInt
import kotlin.math.roundToLong

class BurnCanceledException(message: String = "Canceled by user") : RuntimeException(message)

data class ProbedSubtitleVideo(
    val width: Int,
    val height: Int,
    val codedWidth: Int,
    val codedHeight: Int,
    val rotationDegrees: Int,
    val durationSeconds: Double,
    val hasAudio: Boolean,
    val audioMime: String?,
    val targetVideoBitrateKbps: Int,
    val frameRate: Int,
) {
    fun toJson(): JSONObject = JSONObject().apply {
        put("width", width)
        put("height", height)
        put("duration_seconds", durationSeconds)
        put("has_audio", hasAudio)
        put("audio_codec", audioMime ?: JSONObject.NULL)
        put("rotation_degrees", rotationDegrees)
    }
}

/**
 * Hardware-accelerated Android subtitle burner using `MediaExtractor` + `MediaCodec`
 * + OpenGL ES 2.0 + Android `StaticLayout` (`Roboto` + `NotoNaskhArabic` BiDi shaping)
 * + `MediaMuxer`, keeping `libffmpeg.so` untouched.
 */
object AndroidSubtitleBurner {
    private const val TAG = "AndroidSubtitleBurner"
    private const val TIMEOUT_US = 10_000L

    fun probeVideo(videoPath: String): ProbedSubtitleVideo {
        val file = File(videoPath)
        require(file.isFile && file.length() > 0L) {
            "Video file missing or empty: $videoPath"
        }

        val extractor = MediaExtractor()
        val retriever = MediaMetadataRetriever()
        try {
            extractor.setDataSource(videoPath)
            runCatching { retriever.setDataSource(videoPath) }

            var videoFormat: MediaFormat? = null
            var audioFormat: MediaFormat? = null
            for (i in 0 until extractor.trackCount) {
                val fmt = extractor.getTrackFormat(i)
                val mime = fmt.getString(MediaFormat.KEY_MIME) ?: continue
                if (videoFormat == null && mime.startsWith("video/")) {
                    videoFormat = fmt
                } else if (audioFormat == null && mime.startsWith("audio/")) {
                    audioFormat = fmt
                }
            }

            val vFmt = videoFormat
                ?: throw IllegalStateException("No video stream found in $videoPath")

            val codedW = optInt(vFmt, MediaFormat.KEY_WIDTH)
                ?: retrieverInt(retriever, MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH)
                ?: 1920
            val codedH = optInt(vFmt, MediaFormat.KEY_HEIGHT)
                ?: retrieverInt(retriever, MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT)
                ?: 1080
            val rotation = normalizeRotation(
                optInt(vFmt, MediaFormat.KEY_ROTATION)
                    ?: retrieverInt(retriever, MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION)
                    ?: 0,
            )

            val isQuarterTurn = rotation == 90 || rotation == 270
            val rawDisplayW = if (isQuarterTurn) codedH else codedW
            val rawDisplayH = if (isQuarterTurn) codedW else codedH
            val outputW = evenDimension(rawDisplayW)
            val outputH = evenDimension(rawDisplayH)

            val durationUs = optLong(vFmt, MediaFormat.KEY_DURATION)
                ?: (retrieverLong(retriever, MediaMetadataRetriever.METADATA_KEY_DURATION)?.times(1000L))
                ?: 0L
            val durationSeconds = if (durationUs > 0L) durationUs / 1_000_000.0 else 0.0

            val probedBitrateBps = optInt(vFmt, MediaFormat.KEY_BIT_RATE)
                ?: retrieverInt(retriever, MediaMetadataRetriever.METADATA_KEY_BITRATE)
                ?: estimateBitrateFromFileSize(file.length(), durationSeconds)
            val targetKbps = if (probedBitrateBps != null && probedBitrateBps > 0) {
                (probedBitrateBps / 1000).coerceIn(800, 12000)
            } else {
                defaultBitrateKbpsForDimensions(outputW, outputH)
            }

            val fps = (optFloatOrInt(vFmt, MediaFormat.KEY_FRAME_RATE)?.roundToInt() ?: 30)
                .coerceIn(15, 60)

            val audioMime = audioFormat?.getString(MediaFormat.KEY_MIME)
            return ProbedSubtitleVideo(
                width = outputW,
                height = outputH,
                codedWidth = codedW,
                codedHeight = codedH,
                rotationDegrees = rotation,
                durationSeconds = durationSeconds,
                hasAudio = audioFormat != null,
                audioMime = audioMime,
                targetVideoBitrateKbps = targetKbps,
                frameRate = fps,
            )
        } finally {
            runCatching { extractor.release() }
            runCatching { retriever.release() }
        }
    }

    fun burnSubtitles(
        inputVideoPath: String,
        assPath: String,
        outputVideoPath: String,
        ffmpegExe: String,
        stagingDir: File,
        cancelFlag: AtomicBoolean,
        onSubprocessAttach: (Process?) -> Unit,
        onProgress: (fraction: Double, message: String) -> Unit,
    ): String {
        if (cancelFlag.get()) throw BurnCanceledException()

        val parsedAss = AssScriptParser.parseFile(File(assPath))
        val probed = probeVideo(inputVideoPath)
        val outputW = probed.width
        val outputH = probed.height

        var tempAudioFile: File? = null
        val muxedRawFile = File(stagingDir, "burned_raw_${System.nanoTime()}.mp4")
        val faststartFile = File(outputVideoPath)

        var videoExtractor: MediaExtractor? = null
        var audioExtractor: MediaExtractor? = null
        var decoder: MediaCodec? = null
        var encoder: MediaCodec? = null
        var muxer: MediaMuxer? = null
        var muxerStarted = false
        var glContext: BurnGlPipeline? = null

        try {
            // Prepare AAC audio track if needed (WebM/MKV Opus -> AAC via libffmpeg.so).
            var audioSourcePath: String? = null
            if (probed.hasAudio) {
                if (probed.audioMime.equals(MediaFormat.MIMETYPE_AUDIO_AAC, ignoreCase = true)) {
                    audioSourcePath = inputVideoPath
                } else {
                    onProgress(0.01, "Preparing audio track for MP4...")
                    val aacFile = File(stagingDir, "burn_audio_${System.nanoTime()}.m4a")
                    tempAudioFile = aacFile
                    runFfmpegProcess(
                        command = listOf(
                            ffmpegExe,
                            "-y",
                            "-hide_banner",
                            "-loglevel",
                            "error",
                            "-i",
                            inputVideoPath,
                            "-vn",
                            "-c:a",
                            "aac",
                            "-b:a",
                            "192k",
                            "-movflags",
                            "+faststart",
                            aacFile.absolutePath,
                        ),
                        cancelFlag = cancelFlag,
                        onSubprocessAttach = onSubprocessAttach,
                    )
                    audioSourcePath = aacFile.absolutePath
                }
            }
            if (cancelFlag.get()) throw BurnCanceledException()

            videoExtractor = MediaExtractor().apply { setDataSource(inputVideoPath) }
            val videoTrackIdx = findTrackIndex(videoExtractor, "video/")
                ?: throw IllegalStateException("No video track found for burning")
            videoExtractor.selectTrack(videoTrackIdx)
            val inputVideoFormat = videoExtractor.getTrackFormat(videoTrackIdx)
            val inputVideoMime = inputVideoFormat.getString(MediaFormat.KEY_MIME)
                ?: throw IllegalStateException("Missing video MIME type")

            var audioTrackIdx = -1
            var inputAudioFormat: MediaFormat? = null
            if (audioSourcePath != null) {
                audioExtractor = MediaExtractor().apply { setDataSource(audioSourcePath) }
                val idx = findTrackIndex(audioExtractor, "audio/")
                if (idx != null) {
                    audioTrackIdx = idx
                    audioExtractor.selectTrack(idx)
                    inputAudioFormat = audioExtractor.getTrackFormat(idx)
                } else {
                    audioExtractor.release()
                    audioExtractor = null
                }
            }

            // Configure H.264 encoder + EGL surface.
            val (createdEncoder, encoderName) = createAndConfigureAvcEncoder(
                width = outputW,
                height = outputH,
                bitrateBps = probed.targetVideoBitrateKbps * 1000,
                frameRate = probed.frameRate,
            )
            encoder = createdEncoder
            val encoderInputSurface = createdEncoder.createInputSurface()
            createdEncoder.start()

            glContext = BurnGlPipeline(
                encoderInputSurface = encoderInputSurface,
                outputWidth = outputW,
                outputHeight = outputH,
                rotationDegrees = probed.rotationDegrees,
                parsedAss = parsedAss,
            )

            // Disable decoder surface auto-rotation so OpenGL controls orientation uniformly.
            if (inputVideoFormat.containsKey(MediaFormat.KEY_ROTATION)) {
                inputVideoFormat.setInteger(MediaFormat.KEY_ROTATION, 0)
            }
            decoder = createAndConfigureDecoder(
                mime = inputVideoMime,
                format = inputVideoFormat,
                outputSurface = glContext.decoderSurface,
            )
            decoder.start()

            muxer = MediaMuxer(muxedRawFile.absolutePath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
            muxer.setOrientationHint(0)

            val decInfo = MediaCodec.BufferInfo()
            val encInfo = MediaCodec.BufferInfo()
            var inputEos = false
            var decoderDone = false
            var encoderDone = false
            var muxerVideoTrack = -1
            var muxerAudioTrack = -1
            val durationUs = (probed.durationSeconds * 1_000_000.0).roundToLong()
            var lastReportedPct = -1

            onProgress(0.02, "Burning subtitles into video ($encoderName)...")

            while (!encoderDone) {
                if (cancelFlag.get()) throw BurnCanceledException()

                // 1. Feed compressed video packets into decoder.
                if (!inputEos) {
                    val inIdx = decoder.dequeueInputBuffer(TIMEOUT_US)
                    if (inIdx >= 0) {
                        val inputBuf = decoder.getInputBuffer(inIdx)!!
                        val sampleSize = videoExtractor.readSampleData(inputBuf, 0)
                        if (sampleSize < 0) {
                            decoder.queueInputBuffer(
                                inIdx,
                                0,
                                0,
                                0L,
                                MediaCodec.BUFFER_FLAG_END_OF_STREAM,
                            )
                            inputEos = true
                        } else {
                            val ptsUs = videoExtractor.sampleTime
                            val flags = videoExtractor.sampleFlags
                            decoder.queueInputBuffer(inIdx, 0, sampleSize, ptsUs, flags)
                            videoExtractor.advance()
                        }
                    }
                }

                // 2. Drain decoded frames -> GL composite -> Encoder input surface.
                if (!decoderDone) {
                    val outIdx = decoder.dequeueOutputBuffer(decInfo, TIMEOUT_US)
                    when {
                        outIdx >= 0 -> {
                            val doRender = decInfo.size > 0 &&
                                (decInfo.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) == 0
                            decoder.releaseOutputBuffer(outIdx, doRender)
                            if (doRender) {
                                glContext.renderFrame(decInfo.presentationTimeUs)
                                if (durationUs > 0L) {
                                    val fraction = (decInfo.presentationTimeUs.toDouble() / durationUs.toDouble())
                                        .coerceIn(0.0, 0.96)
                                    val pct = (fraction * 100.0).roundToInt().coerceIn(0, 96)
                                    if (pct != lastReportedPct) {
                                        lastReportedPct = pct
                                        onProgress(fraction, "Burning subtitles into video ($pct%)...")
                                    }
                                }
                            }
                            if ((decInfo.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) {
                                decoderDone = true
                                createdEncoder.signalEndOfInputStream()
                            }
                        }

                        outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                            Log.d(TAG, "Decoder output format changed: ${decoder.outputFormat}")
                        }
                    }
                }

                // 3. Drain encoded H.264 frames -> MediaMuxer.
                while (true) {
                    if (cancelFlag.get()) throw BurnCanceledException()
                    val encStatus = createdEncoder.dequeueOutputBuffer(
                        encInfo,
                        if (decoderDone) TIMEOUT_US else 0L,
                    )
                    when {
                        encStatus == MediaCodec.INFO_TRY_AGAIN_LATER -> break
                        encStatus == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                            if (muxerStarted) {
                                throw IllegalStateException("Encoder output format changed twice")
                            }
                            muxerVideoTrack = muxer.addTrack(createdEncoder.outputFormat)
                            if (inputAudioFormat != null) {
                                muxerAudioTrack = muxer.addTrack(inputAudioFormat)
                            }
                            muxer.start()
                            muxerStarted = true
                        }

                        encStatus >= 0 -> {
                            val encodedBuf = createdEncoder.getOutputBuffer(encStatus)
                                ?: throw IllegalStateException("Null encoder output buffer $encStatus")
                            if ((encInfo.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0) {
                                encInfo.size = 0
                            }
                            if (encInfo.size > 0) {
                                if (!muxerStarted) {
                                    throw IllegalStateException("Muxer has not started before frame output")
                                }
                                encodedBuf.position(encInfo.offset)
                                encodedBuf.limit(encInfo.offset + encInfo.size)
                                muxer.writeSampleData(muxerVideoTrack, encodedBuf, encInfo)
                            }
                            createdEncoder.releaseOutputBuffer(encStatus, false)
                            if ((encInfo.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) {
                                encoderDone = true
                                break
                            }
                        }
                    }
                }
            }

            // 4. Copy AAC audio packets cleanly into MediaMuxer.
            if (muxerStarted && muxerAudioTrack >= 0 && audioExtractor != null) {
                val audioBuf = ByteBuffer.allocateDirect(512 * 1024)
                val audioInfo = MediaCodec.BufferInfo()
                var lastAudioPtsUs = -1L
                while (true) {
                    if (cancelFlag.get()) throw BurnCanceledException()
                    audioBuf.clear()
                    val sampleSize = audioExtractor.readSampleData(audioBuf, 0)
                    if (sampleSize < 0) break
                    val sampleTime = audioExtractor.sampleTime
                    if (sampleTime >= 0L && sampleTime >= lastAudioPtsUs) {
                        lastAudioPtsUs = sampleTime
                        audioInfo.offset = 0
                        audioInfo.size = sampleSize
                        audioInfo.presentationTimeUs = sampleTime
                        audioInfo.flags = audioExtractor.sampleFlags
                        muxer.writeSampleData(muxerAudioTrack, audioBuf, audioInfo)
                    }
                    audioExtractor.advance()
                }
            }

            if (muxerStarted) {
                muxer.stop()
                muxerStarted = false
            }
            muxer.release()
            muxer = null

            if (cancelFlag.get()) throw BurnCanceledException()

            // 5. Faststream-optimize (+faststart & audio/video chunk interleaving) with libffmpeg.so.
            onProgress(0.98, "Finalizing subtitled MP4...")
            val remuxedOk = runCatching {
                runFfmpegProcess(
                    command = listOf(
                        ffmpegExe,
                        "-y",
                        "-hide_banner",
                        "-loglevel",
                        "error",
                        "-i",
                        muxedRawFile.absolutePath,
                        "-c",
                        "copy",
                        "-movflags",
                        "+faststart",
                        faststartFile.absolutePath,
                    ),
                    cancelFlag = cancelFlag,
                    onSubprocessAttach = onSubprocessAttach,
                )
                faststartFile.isFile && faststartFile.length() > 0L
            }.getOrDefault(false)

            if (remuxedOk) {
                runCatching { muxedRawFile.delete() }
                onProgress(1.0, "Subtitles burned into video.")
                return faststartFile.absolutePath
            }

            // Fallback to raw muxed MP4 if faststart remux wasn't possible.
            if (faststartFile.exists()) {
                faststartFile.delete()
            }
            if (!muxedRawFile.renameTo(faststartFile)) {
                muxedRawFile.copyTo(faststartFile, overwrite = true)
                muxedRawFile.delete()
            }
            onProgress(1.0, "Subtitles burned into video.")
            return faststartFile.absolutePath
        } finally {
            onSubprocessAttach(null)
            runCatching { decoder?.stop() }
            runCatching { decoder?.release() }
            runCatching { encoder?.stop() }
            runCatching { encoder?.release() }
            runCatching { glContext?.release() }
            runCatching {
                if (muxerStarted) {
                    muxer?.stop()
                }
            }
            runCatching { muxer?.release() }
            runCatching { videoExtractor?.release() }
            runCatching { audioExtractor?.release() }
            runCatching { tempAudioFile?.delete() }
            runCatching {
                if (cancelFlag.get()) {
                    muxedRawFile.delete()
                    faststartFile.delete()
                } else if (muxedRawFile.exists() && faststartFile.exists()) {
                    muxedRawFile.delete()
                }
            }
        }
    }

    private fun createAndConfigureAvcEncoder(
        width: Int,
        height: Int,
        bitrateBps: Int,
        frameRate: Int,
    ): Pair<MediaCodec, String> {
        val mime = MediaFormat.MIMETYPE_VIDEO_AVC
        val format = MediaFormat.createVideoFormat(mime, width, height).apply {
            setInteger(
                MediaFormat.KEY_COLOR_FORMAT,
                MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface,
            )
            setInteger(MediaFormat.KEY_BIT_RATE, bitrateBps)
            setInteger(MediaFormat.KEY_FRAME_RATE, frameRate)
            setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 1)
        }

        val candidates = mutableListOf<String>()
        val codecList = MediaCodecList(MediaCodecList.REGULAR_CODECS)
        val hardware = mutableListOf<String>()
        val software = mutableListOf<String>()
        for (info in codecList.codecInfos) {
            if (!info.isEncoder) continue
            if (!info.supportedTypes.any { it.equals(mime, ignoreCase = true) }) continue
            val name = info.name
            val isSoft = name.startsWith("OMX.google.", ignoreCase = true) ||
                name.startsWith("c2.android.", ignoreCase = true)
            if (isSoft) software.add(name) else hardware.add(name)
        }
        candidates.addAll(hardware)
        candidates.addAll(software)

        var lastError: Throwable? = null
        for (codecName in candidates) {
            var codec: MediaCodec? = null
            try {
                codec = MediaCodec.createByCodecName(codecName)
                codec.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
                return codec to codecName
            } catch (err: Throwable) {
                lastError = err
                runCatching { codec?.release() }
            }
        }

        return try {
            val defaultCodec = MediaCodec.createEncoderByType(mime)
            defaultCodec.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            defaultCodec to defaultCodec.name
        } catch (err: Throwable) {
            throw IllegalStateException(
                "No compatible H.264 encoder available for ${width}x$height: " +
                    "${(lastError ?: err).message}",
                err,
            )
        }
    }

    private fun createAndConfigureDecoder(
        mime: String,
        format: MediaFormat,
        outputSurface: Surface,
    ): MediaCodec {
        return try {
            val decoder = MediaCodec.createDecoderByType(mime)
            decoder.configure(format, outputSurface, null, 0)
            decoder
        } catch (primaryErr: Throwable) {
            val codecList = MediaCodecList(MediaCodecList.REGULAR_CODECS)
            for (info in codecList.codecInfos) {
                if (info.isEncoder) continue
                if (!info.supportedTypes.any { it.equals(mime, ignoreCase = true) }) continue
                var codec: MediaCodec? = null
                try {
                    codec = MediaCodec.createByCodecName(info.name)
                    codec.configure(format, outputSurface, null, 0)
                    return codec
                } catch (_: Throwable) {
                    runCatching { codec?.release() }
                }
            }
            throw IllegalStateException(
                "No compatible video decoder available for $mime: ${primaryErr.message}",
                primaryErr,
            )
        }
    }

    private fun runFfmpegProcess(
        command: List<String>,
        cancelFlag: AtomicBoolean,
        onSubprocessAttach: (Process?) -> Unit,
    ) {
        val process = ProcessBuilder(command)
            .redirectErrorStream(true)
            .start()
        onSubprocessAttach(process)
        try {
            if (cancelFlag.get()) {
                process.destroyForcibly()
                throw BurnCanceledException()
            }
            val outputBuf = StringBuilder()
            val readerThread = Thread {
                runCatching {
                    process.inputStream.bufferedReader().useLines { lines ->
                        lines.forEach { line ->
                            if (outputBuf.length < 2048) {
                                outputBuf.append(line).append('\n')
                            }
                        }
                    }
                }
            }.apply { start() }

            while (!process.waitFor(100, TimeUnit.MILLISECONDS)) {
                if (cancelFlag.get()) {
                    process.destroyForcibly()
                    throw BurnCanceledException()
                }
            }
            runCatching { readerThread.join(500) }
            if (cancelFlag.get()) throw BurnCanceledException()
            if (process.exitValue() != 0) {
                val errDetails = outputBuf.toString().trim()
                throw IllegalStateException(
                    "FFmpeg exited with code ${process.exitValue()}" +
                        if (errDetails.isEmpty()) "." else ": $errDetails",
                )
            }
        } finally {
            onSubprocessAttach(null)
            runCatching {
                if (process.isAlive) process.destroyForcibly()
            }
        }
    }

    private fun findTrackIndex(extractor: MediaExtractor, mimePrefix: String): Int? {
        for (i in 0 until extractor.trackCount) {
            val mime = extractor.getTrackFormat(i).getString(MediaFormat.KEY_MIME) ?: continue
            if (mime.startsWith(mimePrefix, ignoreCase = true)) return i
        }
        return null
    }

    private fun optInt(format: MediaFormat, key: String): Int? = runCatching {
        if (format.containsKey(key)) format.getInteger(key) else null
    }.getOrNull()

    private fun optLong(format: MediaFormat, key: String): Long? = runCatching {
        if (format.containsKey(key)) format.getLong(key) else null
    }.getOrNull()

    private fun optFloatOrInt(format: MediaFormat, key: String): Float? = runCatching {
        if (!format.containsKey(key)) return@runCatching null
        runCatching { format.getFloat(key) }.getOrNull()
            ?: format.getInteger(key).toFloat()
    }.getOrNull()

    private fun retrieverInt(retriever: MediaMetadataRetriever, key: Int): Int? =
        retriever.extractMetadata(key)?.trim()?.toIntOrNull()

    private fun retrieverLong(retriever: MediaMetadataRetriever, key: Int): Long? =
        retriever.extractMetadata(key)?.trim()?.toLongOrNull()

    private fun normalizeRotation(raw: Int): Int {
        val mod = ((raw % 360) + 360) % 360
        return when (mod) {
            90, 180, 270 -> mod
            else -> 0
        }
    }

    private fun evenDimension(dim: Int): Int = ((dim.coerceAtLeast(2)) / 2) * 2

    private fun estimateBitrateFromFileSize(bytes: Long, durationSeconds: Double): Int? {
        if (bytes <= 0L || durationSeconds <= 0.5) return null
        val bps = ((bytes * 8.0) / durationSeconds).roundToInt()
        return bps.takeIf { it > 0 }
    }

    private fun defaultBitrateKbpsForDimensions(width: Int, height: Int): Int {
        val maxDim = max(width, height)
        if (maxDim >= 1900) return 4500
        if (maxDim >= 1260) return 2500
        if (maxDim >= 840) return 1400
        return 1000
    }
}

/**
 * Owns EGL14 + GLES20 shaders + SurfaceTexture + Android `StaticLayout` overlay bitmap
 * for frame-accurate GPU subtitle compositing.
 */
private class BurnGlPipeline(
    encoderInputSurface: Surface,
    private val outputWidth: Int,
    private val outputHeight: Int,
    rotationDegrees: Int,
    private val parsedAss: ParsedAssScript,
) {
    private val frameLock = ReentrantLock()
    private val frameCondition = frameLock.newCondition()
    private var frameAvailable = false

    private val handlerThread = HandlerThread("HyperDlBurnGl").apply { start() }
    private val glHandler = Handler(handlerThread.looper)

    private var eglDisplay: EGLDisplay = EGL14.EGL_NO_DISPLAY
    private var eglContext: EGLContext = EGL14.EGL_NO_CONTEXT
    private var eglSurface: EGLSurface = EGL14.EGL_NO_SURFACE

    private var oesProgram = 0
    private var oesMvpLoc = 0
    private var oesStLoc = 0
    private var oesTexId = 0

    private var overlayProgram = 0
    private var overlayTexId = 0

    private val stMatrix = FloatArray(16)
    private val mvpMatrix = FloatArray(16)

    private val videoPosBuffer: FloatBuffer
    private val videoTexBuffer: FloatBuffer
    private val overlayPosBuffer: FloatBuffer
    private val overlayTexBuffer: FloatBuffer

    private val overlayHeight: Int
    private val overlayBitmap: Bitmap
    private val overlayCanvas: Canvas
    private val fillPaint: TextPaint
    private val strokePaint: TextPaint
    private var currentCueIdx = -2
    private var lastCueSearchHint = 0

    private val surfaceTexture: SurfaceTexture
    val decoderSurface: Surface

    init {
        initEgl(encoderInputSurface)

        Matrix.setIdentityM(mvpMatrix, 0)
        if (rotationDegrees != 0) {
            Matrix.setRotateM(mvpMatrix, 0, (-rotationDegrees).toFloat(), 0f, 0f, 1f)
        }

        val scale = outputHeight.toFloat() / parsedAss.playResY.coerceAtLeast(1).toFloat()
        val fontSizePx = (parsedAss.style.fontSize * scale).coerceIn(14f, 120f)
        val outlinePx = (parsedAss.style.outlineWidth * scale).coerceIn(1.5f, 12f)
        val shadowPx = (parsedAss.style.shadowDepth * scale).coerceIn(0.8f, 10f)
        val typeface = Typeface.create(
            Typeface.SANS_SERIF,
            if (parsedAss.style.bold) Typeface.BOLD else Typeface.NORMAL,
        )

        fillPaint = TextPaint(Paint.ANTI_ALIAS_FLAG or Paint.SUBPIXEL_TEXT_FLAG).apply {
            textSize = fontSizePx
            this.typeface = typeface
            color = Color.WHITE
            style = Paint.Style.FILL
        }
        strokePaint = TextPaint(Paint.ANTI_ALIAS_FLAG or Paint.SUBPIXEL_TEXT_FLAG).apply {
            textSize = fontSizePx
            this.typeface = typeface
            color = Color.BLACK
            style = Paint.Style.STROKE
            strokeWidth = outlinePx * 2f
            strokeJoin = Paint.Join.ROUND
            strokeCap = Paint.Cap.ROUND
            setShadowLayer(shadowPx * 1.4f, shadowPx, shadowPx, 0xCC000000.toInt())
        }

        overlayHeight = (outputHeight * 0.42f).roundToInt().coerceIn(120, outputHeight)
        overlayBitmap = Bitmap.createBitmap(outputWidth, overlayHeight, Bitmap.Config.ARGB_8888)
        overlayCanvas = Canvas(overlayBitmap)

        videoPosBuffer = toFloatBuffer(
            floatArrayOf(
                -1f, -1f,
                1f, -1f,
                -1f, 1f,
                1f, 1f,
            ),
        )
        videoTexBuffer = toFloatBuffer(
            floatArrayOf(
                0f, 0f,
                1f, 0f,
                0f, 1f,
                1f, 1f,
            ),
        )

        val topNdcY = -1f + (2f * overlayHeight.toFloat() / outputHeight.toFloat())
        overlayPosBuffer = toFloatBuffer(
            floatArrayOf(
                -1f, -1f,
                1f, -1f,
                -1f, topNdcY,
                1f, topNdcY,
            ),
        )
        // Bitmap Y=0 is top; GL texture T=0 is top of Bitmap when loaded via texImage2D.
        overlayTexBuffer = toFloatBuffer(
            floatArrayOf(
                0f, 1f,
                1f, 1f,
                0f, 0f,
                1f, 0f,
            ),
        )

        initGlResources()

        surfaceTexture = SurfaceTexture(oesTexId).apply {
            setOnFrameAvailableListener(
                {
                    frameLock.withLock {
                        frameAvailable = true
                        frameCondition.signalAll()
                    }
                },
                glHandler,
            )
        }
        decoderSurface = Surface(surfaceTexture)
    }

    fun renderFrame(ptsUs: Long) {
        awaitNewImage()
        surfaceTexture.updateTexImage()
        surfaceTexture.getTransformMatrix(stMatrix)

        GLES20.glViewport(0, 0, outputWidth, outputH())
        GLES20.glDisable(GLES20.GL_BLEND)
        GLES20.glClearColor(0f, 0f, 0f, 1f)
        GLES20.glClear(GLES20.GL_COLOR_BUFFER_BIT)

        // 1. Draw decoded video frame.
        GLES20.glUseProgram(oesProgram)
        val oesPosAttr = GLES20.glGetAttribLocation(oesProgram, "aPosition")
        val oesTexAttr = GLES20.glGetAttribLocation(oesProgram, "aTexCoord")
        GLES20.glEnableVertexAttribArray(oesPosAttr)
        GLES20.glVertexAttribPointer(oesPosAttr, 2, GLES20.GL_FLOAT, false, 0, videoPosBuffer)
        GLES20.glEnableVertexAttribArray(oesTexAttr)
        GLES20.glVertexAttribPointer(oesTexAttr, 2, GLES20.GL_FLOAT, false, 0, videoTexBuffer)
        GLES20.glUniformMatrix4fv(oesMvpLoc, 1, false, mvpMatrix, 0)
        GLES20.glUniformMatrix4fv(oesStLoc, 1, false, stMatrix, 0)
        GLES20.glActiveTexture(GLES20.GL_TEXTURE0)
        GLES20.glBindTexture(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, oesTexId)
        GLES20.glDrawArrays(GLES20.GL_TRIANGLE_STRIP, 0, 4)
        GLES20.glDisableVertexAttribArray(oesPosAttr)
        GLES20.glDisableVertexAttribArray(oesTexAttr)

        // 2. Composite active subtitle overlay cue when present at ptsUs.
        val cueIdx = findActiveCueIndex(ptsUs)
        if (cueIdx >= 0) {
            if (cueIdx != currentCueIdx) {
                currentCueIdx = cueIdx
                redrawOverlayBitmap(parsedAss.cues[cueIdx])
                GLES20.glActiveTexture(GLES20.GL_TEXTURE0)
                GLES20.glBindTexture(GLES20.GL_TEXTURE_2D, overlayTexId)
                GLUtils.texImage2D(GLES20.GL_TEXTURE_2D, 0, overlayBitmap, 0)
            }
            GLES20.glEnable(GLES20.GL_BLEND)
            // ARGB_8888 Bitmap pixels are premultiplied alpha.
            GLES20.glBlendFunc(GLES20.GL_ONE, GLES20.GL_ONE_MINUS_SRC_ALPHA)
            GLES20.glUseProgram(overlayProgram)
            val ovPosAttr = GLES20.glGetAttribLocation(overlayProgram, "aPosition")
            val ovTexAttr = GLES20.glGetAttribLocation(overlayProgram, "aTexCoord")
            GLES20.glEnableVertexAttribArray(ovPosAttr)
            GLES20.glVertexAttribPointer(ovPosAttr, 2, GLES20.GL_FLOAT, false, 0, overlayPosBuffer)
            GLES20.glEnableVertexAttribArray(ovTexAttr)
            GLES20.glVertexAttribPointer(ovTexAttr, 2, GLES20.GL_FLOAT, false, 0, overlayTexBuffer)
            GLES20.glActiveTexture(GLES20.GL_TEXTURE0)
            GLES20.glBindTexture(GLES20.GL_TEXTURE_2D, overlayTexId)
            GLES20.glDrawArrays(GLES20.GL_TRIANGLE_STRIP, 0, 4)
            GLES20.glDisableVertexAttribArray(ovPosAttr)
            GLES20.glDisableVertexAttribArray(ovTexAttr)
            GLES20.glDisable(GLES20.GL_BLEND)
        } else if (currentCueIdx != -1) {
            currentCueIdx = -1
        }

        EGLExt.eglPresentationTimeANDROID(eglDisplay, eglSurface, ptsUs * 1000L)
        EGL14.eglSwapBuffers(eglDisplay, eglSurface)
    }

    private fun outputH(): Int = outputHeight

    private fun findActiveCueIndex(ptsUs: Long): Int {
        val cues = parsedAss.cues
        if (cues.isEmpty()) return -1
        var i = lastCueSearchHint.coerceIn(0, cues.lastIndex)
        while (i > 0 && cues[i].startUs > ptsUs) {
            i--
        }
        while (i < cues.size) {
            val cue = cues[i]
            if (ptsUs in cue.startUs until cue.endUs) {
                lastCueSearchHint = i
                return i
            }
            if (cue.startUs > ptsUs) {
                lastCueSearchHint = i
                return -1
            }
            i++
        }
        return -1
    }

    private fun redrawOverlayBitmap(cue: AssDialogueCue) {
        overlayBitmap.eraseColor(Color.TRANSPARENT)
        val scaleX = outputWidth.toFloat() / parsedAss.playResX.coerceAtLeast(1).toFloat()
        val scaleY = outputHeight.toFloat() / parsedAss.playResY.coerceAtLeast(1).toFloat()
        val marginL = (parsedAss.style.marginL * scaleX).roundToInt().coerceAtLeast(16)
        val marginR = (parsedAss.style.marginR * scaleX).roundToInt().coerceAtLeast(16)
        val marginV = (parsedAss.style.marginV * scaleY).roundToInt().coerceAtLeast(18)
        val availWidth = (outputWidth - marginL - marginR).coerceAtLeast(120)

        val hasArabic = cue.text.any { ch -> ch in '\u0600'..'\u06FF' }
        val textDir = if (hasArabic) {
            TextDirectionHeuristics.FIRSTSTRONG_RTL
        } else {
            TextDirectionHeuristics.FIRSTSTRONG_LTR
        }

        val strokeLayout = StaticLayout.Builder
            .obtain(cue.text, 0, cue.text.length, strokePaint, availWidth)
            .setAlignment(Layout.Alignment.ALIGN_CENTER)
            .setIncludePad(false)
            .setLineSpacing(0f, 1.12f)
            .setTextDirection(textDir)
            .build()

        val fillLayout = StaticLayout.Builder
            .obtain(cue.text, 0, cue.text.length, fillPaint, availWidth)
            .setAlignment(Layout.Alignment.ALIGN_CENTER)
            .setIncludePad(false)
            .setLineSpacing(0f, 1.12f)
            .setTextDirection(textDir)
            .build()

        val topY = (overlayHeight - marginV - fillLayout.height).coerceAtLeast(8).toFloat()
        val leftX = marginL.toFloat()

        overlayCanvas.save()
        overlayCanvas.translate(leftX, topY)
        strokeLayout.draw(overlayCanvas)
        fillLayout.draw(overlayCanvas)
        overlayCanvas.restore()
    }

    private fun awaitNewImage() {
        frameLock.withLock {
            var remainingNs = TimeUnit.MILLISECONDS.toNanos(3000)
            while (!frameAvailable && remainingNs > 0L) {
                remainingNs = frameCondition.awaitNanos(remainingNs)
            }
            if (!frameAvailable) {
                throw IllegalStateException("Timed out waiting for decoded video frame")
            }
            frameAvailable = false
        }
    }

    private fun initEgl(surface: Surface) {
        eglDisplay = EGL14.eglGetDisplay(EGL14.EGL_DEFAULT_DISPLAY)
        check(eglDisplay != EGL14.EGL_NO_DISPLAY) { "Unable to get EGL14 display" }
        val version = IntArray(2)
        check(EGL14.eglInitialize(eglDisplay, version, 0, version, 1)) {
            "Unable to initialize EGL14"
        }

        val configAttribs = intArrayOf(
            EGL14.EGL_RED_SIZE, 8,
            EGL14.EGL_GREEN_SIZE, 8,
            EGL14.EGL_BLUE_SIZE, 8,
            EGL14.EGL_ALPHA_SIZE, 8,
            EGL14.EGL_RENDERABLE_TYPE, EGL14.EGL_OPENGL_ES2_BIT,
            0x3142, 1, // EGL_RECORDABLE_ANDROID
            EGL14.EGL_NONE,
        )
        val configs = arrayOfNulls<EGLConfig>(1)
        val numConfigs = IntArray(1)
        check(
            EGL14.eglChooseConfig(
                eglDisplay,
                configAttribs,
                0,
                configs,
                0,
                configs.size,
                numConfigs,
                0,
            ) && numConfigs[0] > 0,
        ) { "Unable to find RGB8888 recordable EGLConfig" }

        val ctxAttribs = intArrayOf(EGL14.EGL_CONTEXT_CLIENT_VERSION, 2, EGL14.EGL_NONE)
        eglContext = EGL14.eglCreateContext(
            eglDisplay,
            configs[0],
            EGL14.EGL_NO_CONTEXT,
            ctxAttribs,
            0,
        )
        check(eglContext != EGL14.EGL_NO_CONTEXT) { "Unable to create EGLContext" }

        val surfaceAttribs = intArrayOf(EGL14.EGL_NONE)
        eglSurface = EGL14.eglCreateWindowSurface(
            eglDisplay,
            configs[0],
            surface,
            surfaceAttribs,
            0,
        )
        check(eglSurface != EGL14.EGL_NO_SURFACE) { "Unable to create EGLSurface" }
        check(EGL14.eglMakeCurrent(eglDisplay, eglSurface, eglSurface, eglContext)) {
            "eglMakeCurrent failed"
        }
    }

    private fun initGlResources() {
        val oesVert = """
            uniform mat4 uMvpMatrix;
            uniform mat4 uSTMatrix;
            attribute vec4 aPosition;
            attribute vec4 aTexCoord;
            varying vec2 vTexCoord;
            void main() {
                gl_Position = uMvpMatrix * aPosition;
                vTexCoord = (uSTMatrix * aTexCoord).xy;
            }
        """.trimIndent()
        val oesFrag = """
            #extension GL_OES_EGL_image_external : require
            precision mediump float;
            varying vec2 vTexCoord;
            uniform samplerExternalOES sTexture;
            void main() {
                gl_FragColor = texture2D(sTexture, vTexCoord);
            }
        """.trimIndent()
        oesProgram = buildProgram(oesVert, oesFrag)
        oesMvpLoc = GLES20.glGetUniformLocation(oesProgram, "uMvpMatrix")
        oesStLoc = GLES20.glGetUniformLocation(oesProgram, "uSTMatrix")

        val ovVert = """
            attribute vec4 aPosition;
            attribute vec4 aTexCoord;
            varying vec2 vTexCoord;
            void main() {
                gl_Position = aPosition;
                vTexCoord = aTexCoord.xy;
            }
        """.trimIndent()
        val ovFrag = """
            precision mediump float;
            varying vec2 vTexCoord;
            uniform sampler2D sTexture;
            void main() {
                gl_FragColor = texture2D(sTexture, vTexCoord);
            }
        """.trimIndent()
        overlayProgram = buildProgram(ovVert, ovFrag)

        val textures = IntArray(2)
        GLES20.glGenTextures(2, textures, 0)
        oesTexId = textures[0]
        overlayTexId = textures[1]

        GLES20.glBindTexture(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, oesTexId)
        GLES20.glTexParameteri(
            GLES11Ext.GL_TEXTURE_EXTERNAL_OES,
            GLES20.GL_TEXTURE_MIN_FILTER,
            GLES20.GL_LINEAR,
        )
        GLES20.glTexParameteri(
            GLES11Ext.GL_TEXTURE_EXTERNAL_OES,
            GLES20.GL_TEXTURE_MAG_FILTER,
            GLES20.GL_LINEAR,
        )
        GLES20.glTexParameteri(
            GLES11Ext.GL_TEXTURE_EXTERNAL_OES,
            GLES20.GL_TEXTURE_WRAP_S,
            GLES20.GL_CLAMP_TO_EDGE,
        )
        GLES20.glTexParameteri(
            GLES11Ext.GL_TEXTURE_EXTERNAL_OES,
            GLES20.GL_TEXTURE_WRAP_T,
            GLES20.GL_CLAMP_TO_EDGE,
        )

        GLES20.glBindTexture(GLES20.GL_TEXTURE_2D, overlayTexId)
        GLES20.glTexParameteri(GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_MIN_FILTER, GLES20.GL_LINEAR)
        GLES20.glTexParameteri(GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_MAG_FILTER, GLES20.GL_LINEAR)
        GLES20.glTexParameteri(
            GLES20.GL_TEXTURE_2D,
            GLES20.GL_TEXTURE_WRAP_S,
            GLES20.GL_CLAMP_TO_EDGE,
        )
        GLES20.glTexParameteri(
            GLES20.GL_TEXTURE_2D,
            GLES20.GL_TEXTURE_WRAP_T,
            GLES20.GL_CLAMP_TO_EDGE,
        )
    }

    private fun buildProgram(vertSrc: String, fragSrc: String): Int {
        val vert = compileShader(GLES20.GL_VERTEX_SHADER, vertSrc)
        val frag = compileShader(GLES20.GL_FRAGMENT_SHADER, fragSrc)
        val program = GLES20.glCreateProgram()
        GLES20.glAttachShader(program, vert)
        GLES20.glAttachShader(program, frag)
        GLES20.glLinkProgram(program)
        val linked = IntArray(1)
        GLES20.glGetProgramiv(program, GLES20.GL_LINK_STATUS, linked, 0)
        if (linked[0] != GLES20.GL_TRUE) {
            val log = GLES20.glGetProgramInfoLog(program)
            GLES20.glDeleteProgram(program)
            throw IllegalStateException("GL program link failed: $log")
        }
        GLES20.glDeleteShader(vert)
        GLES20.glDeleteShader(frag)
        return program
    }

    private fun compileShader(type: Int, src: String): Int {
        val shader = GLES20.glCreateShader(type)
        GLES20.glShaderSource(shader, src)
        GLES20.glCompileShader(shader)
        val compiled = IntArray(1)
        GLES20.glGetShaderiv(shader, GLES20.GL_COMPILE_STATUS, compiled, 0)
        if (compiled[0] != GLES20.GL_TRUE) {
            val log = GLES20.glGetShaderInfoLog(shader)
            GLES20.glDeleteShader(shader)
            throw IllegalStateException("GL shader compile failed: $log")
        }
        return shader
    }

    private fun toFloatBuffer(values: FloatArray): FloatBuffer {
        return ByteBuffer.allocateDirect(values.size * Float.SIZE_BYTES)
            .order(ByteOrder.nativeOrder())
            .asFloatBuffer()
            .apply {
                put(values)
                position(0)
            }
    }

    fun release() {
        runCatching { decoderSurface.release() }
        runCatching { surfaceTexture.release() }
        runCatching { overlayBitmap.recycle() }
        runCatching {
            if (eglDisplay != EGL14.EGL_NO_DISPLAY) {
                EGL14.eglMakeCurrent(
                    eglDisplay,
                    EGL14.EGL_NO_SURFACE,
                    EGL14.EGL_NO_SURFACE,
                    EGL14.EGL_NO_CONTEXT,
                )
                if (eglSurface != EGL14.EGL_NO_SURFACE) {
                    EGL14.eglDestroySurface(eglDisplay, eglSurface)
                }
                if (eglContext != EGL14.EGL_NO_CONTEXT) {
                    EGL14.eglDestroyContext(eglDisplay, eglContext)
                }
                EGL14.eglTerminate(eglDisplay)
            }
        }
        eglDisplay = EGL14.EGL_NO_DISPLAY
        eglContext = EGL14.EGL_NO_CONTEXT
        eglSurface = EGL14.EGL_NO_SURFACE
        runCatching { handlerThread.quitSafely() }
    }
}
