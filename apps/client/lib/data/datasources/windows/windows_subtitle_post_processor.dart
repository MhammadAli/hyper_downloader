import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:hyper_download_client/core/error/app_exception.dart';
import 'package:hyper_download_client/data/datasources/cloud/cloud_subtitle_api_datasource.dart';
import 'package:hyper_download_client/data/datasources/local/json_subtitle_settings_local_datasource.dart';
import 'package:hyper_download_client/data/datasources/windows/win32_process_tree.dart';
import 'package:hyper_download_client/data/datasources/windows/windows_tool_paths.dart';
import 'package:hyper_download_client/data/parsers/whisper_json_parser.dart';
import 'package:hyper_download_client/data/repositories/subtitle_settings_repository_impl.dart';
import 'package:hyper_download_client/domain/entities/download_entities.dart';
import 'package:hyper_download_client/domain/entities/subtitle_entities.dart';
import 'package:hyper_download_client/domain/entities/subtitle_settings.dart';
import 'package:hyper_download_client/domain/repositories/subtitle_settings_repository.dart';
import 'package:hyper_download_client/domain/services/ass_subtitle_renderer.dart';
import 'package:hyper_download_client/domain/services/subtitle_cue_chunker.dart';
import 'package:hyper_download_client/domain/services/subtitle_post_processor.dart';
import 'package:hyper_download_client/domain/services/subtitle_translator.dart';

class _ProbedVideoInfo {
  final int width;
  final int height;
  final double durationSeconds;
  final bool hasAudio;
  final String? audioCodec;
  final int targetVideoBitrateKbps;

  const _ProbedVideoInfo({
    required this.width,
    required this.height,
    required this.durationSeconds,
    required this.hasAudio,
    this.audioCodec,
    required this.targetVideoBitrateKbps,
  });
}

class _VideoEncoderSpec {
  final String codec;
  final String pixelFormat;
  final List<String> Function(int targetBitrateKbps) buildArgs;

  const _VideoEncoderSpec({
    required this.codec,
    required this.pixelFormat,
    required this.buildArgs,
  });
}

class _CommandExecutionResult {
  final int exitCode;
  final String stdoutText;
  final String stderrText;

  const _CommandExecutionResult({
    required this.exitCode,
    required this.stdoutText,
    required this.stderrText,
  });
}

/// Windows [SubtitlePostProcessor] supporting Cloud (`whisper-large-v3` + Arabic LLM
/// translation) and Local Offline (`whisper-cli.exe` + Silero VAD), 1–2 line chunking,
/// and LGPL `ffmpeg.exe` (`libass` + hardware H.264 with `libopenh264` fallback).
class WindowsSubtitlePostProcessor implements SubtitlePostProcessor {
  static const Set<String> _mp4CopyableAudioCodecs = {
    'aac',
    'mp3',
    'ac3',
    'eac3',
    'alac',
    'flac',
    'opus',
  };

  static final List<_VideoEncoderSpec> _encoderPriority = [
    _VideoEncoderSpec(
      codec: 'h264_nvenc',
      pixelFormat: 'yuv420p',
      buildArgs: (kbps) => [
        '-c:v',
        'h264_nvenc',
        '-preset',
        'p4',
        '-cq',
        '22',
        '-b:v',
        '${kbps}k',
        '-pix_fmt',
        'yuv420p',
      ],
    ),
    _VideoEncoderSpec(
      codec: 'h264_qsv',
      pixelFormat: 'nv12',
      buildArgs: (kbps) => [
        '-c:v',
        'h264_qsv',
        '-preset',
        'medium',
        '-global_quality',
        '23',
        '-pix_fmt',
        'nv12',
      ],
    ),
    _VideoEncoderSpec(
      codec: 'h264_amf',
      pixelFormat: 'yuv420p',
      buildArgs: (kbps) => [
        '-c:v',
        'h264_amf',
        '-quality',
        'balanced',
        '-b:v',
        '${kbps}k',
        '-pix_fmt',
        'yuv420p',
      ],
    ),
    _VideoEncoderSpec(
      codec: 'h264_mf',
      pixelFormat: 'yuv420p',
      buildArgs: (kbps) => [
        '-c:v',
        'h264_mf',
        '-b:v',
        '${kbps}k',
        '-pix_fmt',
        'yuv420p',
      ],
    ),
    _VideoEncoderSpec(
      codec: 'libopenh264',
      pixelFormat: 'yuv420p',
      buildArgs: (kbps) => [
        '-c:v',
        'libopenh264',
        '-b:v',
        '${kbps}k',
        '-pix_fmt',
        'yuv420p',
      ],
    ),
  ];

  final WindowsSubtitleToolPaths Function() _toolResolver;
  final ({String ffmpegExe, String? ffprobeExe}) Function() _ffmpegResolver;
  final SubtitleSettingsRepository _settingsRepository;
  final CloudSubtitleApiDataSource _cloudApi;
  final SubtitleTranslator _translator;
  final SubtitleCueChunker _cueChunker;
  final AssSubtitleRenderer _assRenderer;

  _VideoEncoderSpec? _cachedEncoder;

  WindowsSubtitlePostProcessor({
    WindowsSubtitleToolPaths Function()? toolResolver,
    ({String ffmpegExe, String? ffprobeExe}) Function()? ffmpegResolver,
    SubtitleSettingsRepository? settingsRepository,
    CloudSubtitleApiDataSource? cloudApi,
    SubtitleTranslator? translator,
    SubtitleCueChunker? cueChunker,
    AssSubtitleRenderer? assRenderer,
  }) : _toolResolver = toolResolver ?? WindowsToolPaths.resolveSubtitleTools,
       _ffmpegResolver = ffmpegResolver ?? WindowsToolPaths.resolveFfmpegTools,
       _settingsRepository =
           settingsRepository ??
           const SubtitleSettingsRepositoryImpl(
             JsonSubtitleSettingsLocalDataSource(),
           ),
       _cloudApi = cloudApi ?? const CloudSubtitleApiDataSource(),
       _translator =
           translator ??
           CloudSubtitleTranslator(
             settingsRepository:
                 settingsRepository ??
                 const SubtitleSettingsRepositoryImpl(
                   JsonSubtitleSettingsLocalDataSource(),
                 ),
             apiDataSource: cloudApi ?? const CloudSubtitleApiDataSource(),
           ),
       _cueChunker = cueChunker ?? const SubtitleCueChunker(),
       _assRenderer = assRenderer ?? const AssSubtitleRenderer();

  @override
  bool get isSupported => true;

  @override
  void validateReady() {
    _toolResolver();
  }

  @override
  Future<void> validateReadyFor(SubtitleOptions options) async {
    if (!options.enabled) return;
    _ffmpegResolver();
    final settings = await _settingsRepository.load();
    final useCloud = _shouldUseCloud(settings);

    if (useCloud) {
      if (!settings.hasCloudTranscriptionConfig) {
        throw const ToolUnavailableException(
          tool: 'Cloud Transcription API',
          searched:
              'Configure a Free Proxy URL or a Custom Groq API Key in Subtitle Settings, or switch to Local Offline mode.',
        );
      }
    } else {
      _toolResolver();
    }

    if (options.mode == SubtitleMode.translated &&
        options.translationStyle != SubtitleTranslationStyle.originalVoice &&
        !settings.hasCloudTranslationConfig) {
      throw const ToolUnavailableException(
        tool: 'Cloud Translation API',
        searched:
            'Arabic translation requires a Custom Gemini/Groq API key or a Free Proxy URL in Subtitle Settings.',
      );
    }
  }

  bool _shouldUseCloud(SubtitleSettings settings) {
    return switch (settings.enginePreference) {
      SubtitleEnginePreference.cloud => true,
      SubtitleEnginePreference.localOffline => false,
      SubtitleEnginePreference.auto => settings.hasCloudTranscriptionConfig,
    };
  }

  @override
  Future<SubtitleBurnResult> processVideo({
    required String jobId,
    required String inputVideoPath,
    required SubtitleOptions options,
    required bool Function() isCancelRequested,
    required Future<void> cancelSignal,
    required void Function(SubtitleProcessingProgress progress) onProgress,
  }) async {
    if (!options.enabled) {
      return SubtitleBurnResult(
        outputPath: inputVideoPath,
        subtitlesBurned: false,
        cueCount: 0,
        statusMessage: 'Download completed.',
      );
    }

    final inputFile = File(inputVideoPath);
    if (!await inputFile.exists()) {
      throw ProcessExecutionException(
        'Cannot generate subtitles: downloaded file not found at $inputVideoPath',
      );
    }

    final settings = await _settingsRepository.load();
    final useCloud = _shouldUseCloud(settings);
    final WindowsSubtitleToolPaths? localTools = useCloud
        ? null
        : _toolResolver();
    final ffTools = localTools != null
        ? (ffmpegExe: localTools.ffmpegExe, ffprobeExe: localTools.ffprobeExe)
        : _ffmpegResolver();

    if (options.mode == SubtitleMode.translated &&
        options.translationStyle != SubtitleTranslationStyle.originalVoice &&
        !settings.hasCloudTranslationConfig) {
      throw const ToolUnavailableException(
        tool: 'Cloud Translation API',
        searched:
            'Arabic translation requires a Custom Gemini/Groq API key or a Free Proxy URL in Subtitle Settings.',
      );
    }

    final sep = Platform.pathSeparator;
    final tempDir = Directory(
      '${Directory.systemTemp.path}${sep}hyperdl_sub_${jobId}_${DateTime.now().microsecondsSinceEpoch}',
    );
    await tempDir.create(recursive: true);

    final targetBaseStem = _stripExtension(inputVideoPath);
    final tempBurnOutputPath = '$targetBaseStem.subtemp.mp4';

    try {
      _throwIfCanceled(isCancelRequested);

      onProgress(
        const SubtitleProcessingProgress(
          phase: DownloadPhase.transcribing,
          progressFraction: 0.0,
          message: 'Inspecting downloaded video for subtitles...',
        ),
      );

      final probed = await _probeVideo(
        ffprobeExe: ffTools.ffprobeExe,
        inputVideoPath: inputVideoPath,
        isCancelRequested: isCancelRequested,
        cancelSignal: cancelSignal,
      );
      _throwIfCanceled(isCancelRequested);

      if (!probed.hasAudio) {
        return SubtitleBurnResult(
          outputPath: inputVideoPath,
          subtitlesBurned: false,
          cueCount: 0,
          statusMessage:
              'Download completed (video has no audio track for subtitles).',
        );
      }

      if (useCloud &&
          settings.isDurationRestricted &&
          probed.durationSeconds >
              SubtitleSettings.defaultFreeProxyMaxDurationSeconds) {
        final mins = (SubtitleSettings.defaultFreeProxyMaxDurationSeconds / 60)
            .round();
        throw ProcessExecutionException(
          'Free Cloud mode supports videos up to $mins minutes. '
          'Add your own free Groq API key in Settings to remove this limit, or switch to Local Offline mode.',
        );
      }

      SubtitleTrack track;
      if (useCloud) {
        onProgress(
          const SubtitleProcessingProgress(
            phase: DownloadPhase.transcribing,
            progressFraction: 0.08,
            message: 'Extracting compressed audio for cloud transcription...',
          ),
        );

        final mp3Path = '${tempDir.path}${sep}audio.mp3';
        final mp3Bitrate = probed.durationSeconds > 2400 ? '48k' : '64k';
        final extractResult = await _runSupervisedProcess(
          executable: ffTools.ffmpegExe,
          arguments: [
            '-y',
            '-hide_banner',
            '-loglevel',
            'error',
            '-i',
            inputVideoPath,
            '-vn',
            '-ac',
            '1',
            '-ar',
            '16000',
            '-c:a',
            'libmp3lame',
            '-b:a',
            mp3Bitrate,
            mp3Path,
          ],
          isCancelRequested: isCancelRequested,
          cancelSignal: cancelSignal,
        );
        _throwIfCanceled(isCancelRequested);
        final mp3File = File(mp3Path);
        if (extractResult.exitCode != 0 || !await mp3File.exists()) {
          throw ProcessExecutionException(
            'FFmpeg failed to extract MP3 audio for cloud subtitles: ${extractResult.stderrText.trim()}',
            exitCode: extractResult.exitCode,
          );
        }

        onProgress(
          const SubtitleProcessingProgress(
            phase: DownloadPhase.transcribing,
            progressFraction: 0.35,
            message: 'Transcribing audio in cloud (Whisper large-v3)...',
          ),
        );

        track = await _cloudApi.transcribeAudio(
          audioFile: mp3File,
          settings: settings,
          durationSeconds: probed.durationSeconds,
          sourceLanguageHint: options.sourceLanguageHint,
          isCancelRequested: isCancelRequested,
          cancelSignal: cancelSignal,
        );
        _throwIfCanceled(isCancelRequested);

        onProgress(
          const SubtitleProcessingProgress(
            phase: DownloadPhase.transcribing,
            progressFraction: 0.95,
            message: 'Cloud transcription finished.',
          ),
        );
      } else {
        final tools = localTools!;
        onProgress(
          const SubtitleProcessingProgress(
            phase: DownloadPhase.transcribing,
            progressFraction: 0.02,
            message: 'Extracting audio for transcription...',
          ),
        );

        final wavPath = '${tempDir.path}${sep}audio.wav';
        final extractResult = await _runSupervisedProcess(
          executable: tools.ffmpegExe,
          arguments: [
            '-y',
            '-hide_banner',
            '-loglevel',
            'error',
            '-i',
            inputVideoPath,
            '-vn',
            '-ac',
            '1',
            '-ar',
            '16000',
            '-c:a',
            'pcm_s16le',
            wavPath,
          ],
          isCancelRequested: isCancelRequested,
          cancelSignal: cancelSignal,
        );
        _throwIfCanceled(isCancelRequested);
        if (extractResult.exitCode != 0 || !await File(wavPath).exists()) {
          throw ProcessExecutionException(
            'FFmpeg failed to extract audio for subtitles: ${extractResult.stderrText.trim()}',
            exitCode: extractResult.exitCode,
          );
        }

        onProgress(
          const SubtitleProcessingProgress(
            phase: DownloadPhase.transcribing,
            progressFraction: 0.05,
            message: 'Transcribing audio with Whisper (large-v3-turbo)...',
          ),
        );

        final transcriptPrefix = '${tempDir.path}${sep}transcript';
        final transcriptJsonPath = '$transcriptPrefix.json';
        final languageArg = _normalizeWhisperLanguageHint(
          options.sourceLanguageHint,
        );
        final threadCount = math.max(
          2,
          math.min(8, Platform.numberOfProcessors),
        );

        final whisperArgs = <String>[
          '-m',
          tools.whisperModelPath,
          '-f',
          wavPath,
          '-l',
          languageArg,
          '-t',
          '$threadCount',
          '-ojf',
          '-of',
          transcriptPrefix,
          '-pp',
        ];
        if (tools.vadModelPath != null) {
          whisperArgs.addAll([
            '--vad',
            '-vm',
            tools.vadModelPath!,
            '-vmsd',
            '6',
          ]);
        }

        var lastReportedPercent = -1;
        void handleWhisperLine(String line) {
          final fraction = WhisperJsonParser.parseProgressLine(line);
          if (fraction == null) return;
          final pct = (fraction * 100).round().clamp(0, 100);
          if (pct == lastReportedPercent) return;
          lastReportedPercent = pct;
          onProgress(
            SubtitleProcessingProgress(
              phase: DownloadPhase.transcribing,
              progressFraction: (0.05 + fraction * 0.90).clamp(0.05, 0.95),
              message: 'Transcribing audio with Whisper ($pct%)...',
            ),
          );
        }

        final whisperResult = await _runSupervisedProcess(
          executable: tools.whisperCliExe,
          arguments: whisperArgs,
          workingDirectory: File(tools.whisperCliExe).parent.path,
          isCancelRequested: isCancelRequested,
          cancelSignal: cancelSignal,
          onStdoutLine: handleWhisperLine,
          onStderrLine: handleWhisperLine,
        );
        _throwIfCanceled(isCancelRequested);

        final transcriptFile = File(transcriptJsonPath);
        if (whisperResult.exitCode != 0 || !await transcriptFile.exists()) {
          final details = whisperResult.stderrText.trim().isNotEmpty
              ? whisperResult.stderrText.trim()
              : whisperResult.stdoutText.trim();
          throw ProcessExecutionException(
            'Whisper transcription failed${details.isEmpty ? '.' : ': $details'}',
            exitCode: whisperResult.exitCode,
          );
        }

        final rawTranscriptJson = await transcriptFile.readAsString();
        track = WhisperJsonParser.parseJson(rawTranscriptJson);
      }

      if (track.isEmpty) {
        return SubtitleBurnResult(
          outputPath: inputVideoPath,
          subtitlesBurned: false,
          detectedLanguage: track.detectedLanguage,
          cueCount: 0,
          statusMessage: 'Download completed (no speech detected for subtitles).',
        );
      }

      final isPortrait = probed.height > probed.width;
      track = _cueChunker.chunkForDisplay(track, isPortrait: isPortrait);

      if (options.mode == SubtitleMode.translated &&
          options.translationStyle != SubtitleTranslationStyle.originalVoice) {
        onProgress(
          const SubtitleProcessingProgress(
            phase: DownloadPhase.translating,
            progressFraction: 0.0,
            message: 'Translating subtitles into Arabic...',
          ),
        );
        track = await _translator.translate(
          track,
          style: options.translationStyle,
          keepTechTermsInEnglish: options.keepTechTermsInEnglish,
          isCancelRequested: isCancelRequested,
          cancelSignal: cancelSignal,
          onProgress: (fraction, msg) {
            onProgress(
              SubtitleProcessingProgress(
                phase: DownloadPhase.translating,
                progressFraction: fraction,
                message: msg,
              ),
            );
          },
        );
        _throwIfCanceled(isCancelRequested);
        track = _cueChunker.chunkForDisplay(track, isPortrait: isPortrait);
      }

      final assContent = _assRenderer.render(
        track,
        videoWidth: probed.width,
        videoHeight: probed.height,
      );
      final assFile = File('${tempDir.path}${sep}subtitles.ass');
      await assFile.writeAsBytes(
        <int>[0xEF, 0xBB, 0xBF, ...utf8.encode(assContent)],
        flush: true,
      );

      final selectedEncoder = await _resolveBestEncoder(
        ffTools.ffmpegExe,
        isCancelRequested: isCancelRequested,
        cancelSignal: cancelSignal,
      );
      _throwIfCanceled(isCancelRequested);

      onProgress(
        SubtitleProcessingProgress(
          phase: DownloadPhase.burningSubtitles,
          progressFraction: 0.0,
          message: 'Burning subtitles into video (${selectedEncoder.codec})...',
        ),
      );

      var encoderUsed = selectedEncoder;
      var burnResult = await _runBurnPass(
        ffmpegExe: ffTools.ffmpegExe,
        tempDir: tempDir,
        inputVideoPath: inputVideoPath,
        tempBurnOutputPath: tempBurnOutputPath,
        probed: probed,
        encoder: encoderUsed,
        isCancelRequested: isCancelRequested,
        cancelSignal: cancelSignal,
        onProgress: onProgress,
      );
      _throwIfCanceled(isCancelRequested);

      if (burnResult.exitCode != 0 && encoderUsed.codec != 'libopenh264') {
        await _deleteIfExists(tempBurnOutputPath);
        encoderUsed = _encoderPriority.last;
        onProgress(
          const SubtitleProcessingProgress(
            phase: DownloadPhase.burningSubtitles,
            progressFraction: 0.0,
            message: 'Retrying subtitle burn-in with libopenh264...',
          ),
        );
        burnResult = await _runBurnPass(
          ffmpegExe: ffTools.ffmpegExe,
          tempDir: tempDir,
          inputVideoPath: inputVideoPath,
          tempBurnOutputPath: tempBurnOutputPath,
          probed: probed,
          encoder: encoderUsed,
          isCancelRequested: isCancelRequested,
          cancelSignal: cancelSignal,
          onProgress: onProgress,
        );
        _throwIfCanceled(isCancelRequested);
      }

      final burnedFile = File(tempBurnOutputPath);
      if (burnResult.exitCode != 0 ||
          !await burnedFile.exists() ||
          await burnedFile.length() == 0) {
        final errText = burnResult.stderrText.trim();
        throw ProcessExecutionException(
          'FFmpeg failed while burning subtitles${errText.isEmpty ? '.' : ': $errText'}',
          exitCode: burnResult.exitCode,
        );
      }

      final finalOutputPath = await _replaceTargetFile(
        originalVideoPath: inputVideoPath,
        tempBurnedMp4Path: tempBurnOutputPath,
        finalMp4Path: '$targetBaseStem.mp4',
      );

      onProgress(
        const SubtitleProcessingProgress(
          phase: DownloadPhase.burningSubtitles,
          progressFraction: 1.0,
          message: 'Subtitles burned into video.',
        ),
      );

      final statusMsg = switch (options.translationStyle) {
        SubtitleTranslationStyle.standardArabic =>
          'Download completed with hardcoded Standard Arabic subtitles.',
        SubtitleTranslationStyle.egyptianArabic =>
          'Download completed with hardcoded Egyptian Arabic subtitles.',
        SubtitleTranslationStyle.originalVoice =>
          'Download completed with hardcoded subtitles.',
      };

      return SubtitleBurnResult(
        outputPath: finalOutputPath,
        subtitlesBurned: true,
        detectedLanguage: track.detectedLanguage,
        cueCount: track.cues.length,
        encoderUsed: encoderUsed.codec,
        statusMessage: statusMsg,
      );
    } finally {
      await _deleteIfExists(tempBurnOutputPath);
      try {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      } catch (_) {}
    }
  }

  Future<_CommandExecutionResult> _runBurnPass({
    required String ffmpegExe,
    required Directory tempDir,
    required String inputVideoPath,
    required String tempBurnOutputPath,
    required _ProbedVideoInfo probed,
    required _VideoEncoderSpec encoder,
    required bool Function() isCancelRequested,
    required Future<void> cancelSignal,
    required void Function(SubtitleProcessingProgress progress) onProgress,
  }) {
    final needsEvenScale = probed.width.isOdd || probed.height.isOdd;
    final vf = needsEvenScale
        ? 'scale=trunc(iw/2)*2:trunc(ih/2)*2,ass=subtitles.ass'
        : 'ass=subtitles.ass';

    final canCopyAudio =
        probed.audioCodec != null &&
        _mp4CopyableAudioCodecs.contains(probed.audioCodec!.toLowerCase());

    final args = <String>[
      '-y',
      '-hide_banner',
      '-loglevel',
      'error',
      '-i',
      inputVideoPath,
      '-map',
      '0:v:0',
      '-map',
      '0:a:0?',
      '-vf',
      vf,
      ...encoder.buildArgs(probed.targetVideoBitrateKbps),
      ...(canCopyAudio
          ? const ['-c:a', 'copy']
          : const ['-c:a', 'aac', '-b:a', '192k']),
      '-movflags',
      '+faststart',
      '-progress',
      'pipe:1',
      '-nostats',
      tempBurnOutputPath,
    ];

    var lastPercent = -1;
    return _runSupervisedProcess(
      executable: ffmpegExe,
      arguments: args,
      workingDirectory: tempDir.path,
      isCancelRequested: isCancelRequested,
      cancelSignal: cancelSignal,
      onStdoutLine: (line) {
        final fraction = WhisperJsonParser.parseFfmpegOutTimeFraction(
          line,
          probed.durationSeconds,
        );
        if (fraction == null) return;
        final pct = (fraction * 100).round().clamp(0, 100);
        if (pct == lastPercent) return;
        lastPercent = pct;
        onProgress(
          SubtitleProcessingProgress(
            phase: DownloadPhase.burningSubtitles,
            progressFraction: fraction,
            message: 'Burning subtitles into video ($pct%)...',
          ),
        );
      },
    );
  }

  Future<_ProbedVideoInfo> _probeVideo({
    required String? ffprobeExe,
    required String inputVideoPath,
    required bool Function() isCancelRequested,
    required Future<void> cancelSignal,
  }) async {
    if (ffprobeExe == null) {
      return const _ProbedVideoInfo(
        width: 1920,
        height: 1080,
        durationSeconds: 0,
        hasAudio: true,
        targetVideoBitrateKbps: 3500,
      );
    }

    final result = await _runSupervisedProcess(
      executable: ffprobeExe,
      arguments: [
        '-v',
        'error',
        '-show_streams',
        '-show_format',
        '-of',
        'json',
        inputVideoPath,
      ],
      isCancelRequested: isCancelRequested,
      cancelSignal: cancelSignal,
    );
    _throwIfCanceled(isCancelRequested);

    if (result.exitCode != 0 || result.stdoutText.trim().isEmpty) {
      return const _ProbedVideoInfo(
        width: 1920,
        height: 1080,
        durationSeconds: 0,
        hasAudio: true,
        targetVideoBitrateKbps: 3500,
      );
    }

    try {
      final decoded = jsonDecode(result.stdoutText);
      if (decoded is! Map) {
        throw const FormatException('ffprobe root is not an object');
      }
      final streams = decoded['streams'];
      final format = decoded['format'];

      var width = 1920;
      var height = 1080;
      var hasAudio = false;
      String? audioCodec;
      var durationSeconds = 0.0;
      int? videoBitrateBps;

      if (format is Map) {
        durationSeconds =
            double.tryParse(format['duration']?.toString() ?? '') ?? 0.0;
      }

      if (streams is List) {
        for (final rawStream in streams) {
          if (rawStream is! Map) continue;
          final codecType = rawStream['codec_type']?.toString();
          if (codecType == 'video' && videoBitrateBps == null) {
            final w = _asPositiveInt(rawStream['width']);
            final h = _asPositiveInt(rawStream['height']);
            if (w != null && h != null) {
              final rotated = _isQuarterTurnRotated(rawStream);
              width = rotated ? h : w;
              height = rotated ? w : h;
            }
            if (durationSeconds <= 0) {
              durationSeconds =
                  double.tryParse(rawStream['duration']?.toString() ?? '') ??
                  0.0;
            }
            videoBitrateBps = _asPositiveInt(rawStream['bit_rate']);
          } else if (codecType == 'audio' && !hasAudio) {
            hasAudio = true;
            audioCodec = rawStream['codec_name']?.toString();
          }
        }
      }

      final formatBitrateBps = format is Map
          ? _asPositiveInt(format['bit_rate'])
          : null;
      final resolvedBps = videoBitrateBps ?? formatBitrateBps;
      final defaultKbps = _defaultBitrateKbpsForDimensions(width, height);
      final targetKbps = resolvedBps != null
          ? (resolvedBps ~/ 1000).clamp(800, 12000)
          : defaultKbps;

      return _ProbedVideoInfo(
        width: width,
        height: height,
        durationSeconds: durationSeconds,
        hasAudio: hasAudio,
        audioCodec: audioCodec,
        targetVideoBitrateKbps: targetKbps,
      );
    } catch (_) {
      return const _ProbedVideoInfo(
        width: 1920,
        height: 1080,
        durationSeconds: 0,
        hasAudio: true,
        targetVideoBitrateKbps: 3500,
      );
    }
  }

  Future<_VideoEncoderSpec> _resolveBestEncoder(
    String ffmpegExe, {
    required bool Function() isCancelRequested,
    required Future<void> cancelSignal,
  }) async {
    final cached = _cachedEncoder;
    if (cached != null) return cached;

    for (final spec in _encoderPriority) {
      _throwIfCanceled(isCancelRequested);
      if (spec.codec == 'libopenh264') {
        _cachedEncoder = spec;
        return spec;
      }
      final probe = await _runSupervisedProcess(
        executable: ffmpegExe,
        arguments: [
          '-hide_banner',
          '-loglevel',
          'error',
          '-f',
          'lavfi',
          '-i',
          'color=c=black:s=640x360:d=0.1',
          ...spec.buildArgs(2500),
          '-f',
          'null',
          '-',
        ],
        isCancelRequested: isCancelRequested,
        cancelSignal: cancelSignal,
      );
      if (probe.exitCode == 0) {
        _cachedEncoder = spec;
        return spec;
      }
    }

    final fallback = _encoderPriority.last;
    _cachedEncoder = fallback;
    return fallback;
  }

  Future<_CommandExecutionResult> _runSupervisedProcess({
    required String executable,
    required List<String> arguments,
    String? workingDirectory,
    required bool Function() isCancelRequested,
    required Future<void> cancelSignal,
    void Function(String line)? onStdoutLine,
    void Function(String line)? onStderrLine,
  }) async {
    _throwIfCanceled(isCancelRequested);
    final process = await Process.start(
      executable,
      arguments,
      workingDirectory: workingDirectory,
      runInShell: false,
    );
    final treeHandle = ProcessTreeHandle.attach(process);
    if (isCancelRequested()) {
      await treeHandle.terminate();
    }

    var cancelWatcherActive = true;
    unawaited(
      cancelSignal.then((_) {
        if (cancelWatcherActive) {
          unawaited(treeHandle.terminate());
        }
      }),
    );

    final stdoutBuf = StringBuffer();
    final stderrBuf = StringBuffer();
    var stdoutCarry = '';
    var stderrCarry = '';

    final stdoutDone = process.stdout
        .transform(const Utf8Decoder(allowMalformed: true))
        .listen((chunk) {
          stdoutBuf.write(chunk);
          stdoutCarry = _dispatchLines(stdoutCarry + chunk, onStdoutLine);
        })
        .asFuture<void>();
    final stderrDone = process.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .listen((chunk) {
          stderrBuf.write(chunk);
          stderrCarry = _dispatchLines(stderrCarry + chunk, onStderrLine);
        })
        .asFuture<void>();

    final exitCode = await process.exitCode;
    cancelWatcherActive = false;
    await Future.wait([
      stdoutDone.catchError((_) {}),
      stderrDone.catchError((_) {}),
    ]);
    if (stdoutCarry.trim().isNotEmpty) onStdoutLine?.call(stdoutCarry);
    if (stderrCarry.trim().isNotEmpty) onStderrLine?.call(stderrCarry);
    treeHandle.close();

    return _CommandExecutionResult(
      exitCode: exitCode,
      stdoutText: stdoutBuf.toString(),
      stderrText: stderrBuf.toString(),
    );
  }

  static String _dispatchLines(
    String buffer,
    void Function(String line)? onLine,
  ) {
    final parts = buffer.split(RegExp(r'[\r\n]+'));
    for (var i = 0; i < parts.length - 1; i++) {
      final line = parts[i].trim();
      if (line.isNotEmpty) {
        onLine?.call(line);
      }
    }
    return parts.last;
  }

  static Future<String> _replaceTargetFile({
    required String originalVideoPath,
    required String tempBurnedMp4Path,
    required String finalMp4Path,
  }) async {
    final originalFile = File(originalVideoPath);
    final tempBurnedFile = File(tempBurnedMp4Path);

    if (originalVideoPath.toLowerCase() == finalMp4Path.toLowerCase()) {
      final backupPath = '$originalVideoPath.orig.bak';
      await _deleteIfExists(backupPath);
      await originalFile.rename(backupPath);
      try {
        await tempBurnedFile.rename(finalMp4Path);
      } catch (err) {
        try {
          if (await File(backupPath).exists() && !await originalFile.exists()) {
            await File(backupPath).rename(originalVideoPath);
          }
        } catch (_) {}
        rethrow;
      }
      await _deleteIfExists(backupPath);
      return finalMp4Path;
    }

    await _deleteIfExists(finalMp4Path);
    await tempBurnedFile.rename(finalMp4Path);
    await _deleteIfExists(originalVideoPath);
    return finalMp4Path;
  }

  static Future<void> _deleteIfExists(String path) async {
    try {
      final file = File(path);
      if (await file.exists()) {
        await file.delete();
      }
    } catch (_) {}
  }

  static void _throwIfCanceled(bool Function() isCancelRequested) {
    if (isCancelRequested()) {
      throw const ProcessExecutionException('Stopped by user');
    }
  }

  static String _stripExtension(String path) {
    final lastSlash = math.max(path.lastIndexOf('/'), path.lastIndexOf('\\'));
    final lastDot = path.lastIndexOf('.');
    if (lastDot > lastSlash) {
      return path.substring(0, lastDot);
    }
    return path;
  }

  static String _normalizeWhisperLanguageHint(String? rawHint) {
    final trimmed = rawHint?.trim().toLowerCase();
    if (trimmed == null || trimmed.isEmpty) return 'auto';
    final primary = trimmed.split(RegExp(r'[-_]')).first;
    if (RegExp(r'^[a-z]{2,3}$').hasMatch(primary)) {
      return primary;
    }
    return 'auto';
  }

  static bool _isQuarterTurnRotated(Map<dynamic, dynamic> stream) {
    final tags = stream['tags'];
    if (tags is Map) {
      final rot = int.tryParse(tags['rotate']?.toString() ?? '');
      if (rot != null && rot.abs() % 180 == 90) return true;
    }
    final sideData = stream['side_data_list'];
    if (sideData is List) {
      for (final item in sideData) {
        if (item is Map) {
          final rot = int.tryParse(item['rotation']?.toString() ?? '');
          if (rot != null && rot.abs() % 180 == 90) return true;
        }
      }
    }
    return false;
  }

  static int? _asPositiveInt(Object? raw) {
    if (raw is int && raw > 0) return raw;
    if (raw is num && raw > 0) return raw.toInt();
    if (raw is String) {
      final parsed = int.tryParse(raw.trim());
      if (parsed != null && parsed > 0) return parsed;
    }
    return null;
  }

  static int _defaultBitrateKbpsForDimensions(int width, int height) {
    final maxDim = math.max(width, height);
    if (maxDim >= 1900) return 4500;
    if (maxDim >= 1260) return 2500;
    if (maxDim >= 840) return 1400;
    return 1000;
  }
}
