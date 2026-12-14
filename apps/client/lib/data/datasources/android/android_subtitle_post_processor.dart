import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:hyper_download_client/core/error/app_exception.dart';
import 'package:hyper_download_client/data/datasources/android/android_method_channel_datasource.dart';
import 'package:hyper_download_client/data/datasources/cloud/cloud_subtitle_api_datasource.dart';
import 'package:hyper_download_client/data/datasources/local/json_subtitle_settings_local_datasource.dart';
import 'package:hyper_download_client/data/repositories/subtitle_settings_repository_impl.dart';
import 'package:hyper_download_client/domain/entities/download_entities.dart';
import 'package:hyper_download_client/domain/entities/subtitle_entities.dart';
import 'package:hyper_download_client/domain/entities/subtitle_settings.dart';
import 'package:hyper_download_client/domain/repositories/subtitle_settings_repository.dart';
import 'package:hyper_download_client/domain/services/ass_subtitle_renderer.dart';
import 'package:hyper_download_client/domain/services/subtitle_cue_chunker.dart';
import 'package:hyper_download_client/domain/services/subtitle_post_processor.dart';
import 'package:hyper_download_client/domain/services/subtitle_translator.dart';

class _AndroidProbedVideoInfo {
  final int width;
  final int height;
  final double durationSeconds;
  final bool hasAudio;

  const _AndroidProbedVideoInfo({
    required this.width,
    required this.height,
    required this.durationSeconds,
    required this.hasAudio,
  });
}

/// Android [SubtitlePostProcessor] using Cloud transcription (`whisper-large-v3`),
/// Standard Arabic cloud translation, [SubtitleCueChunker] + [AssSubtitleRenderer],
/// and native Kotlin `MediaCodec` + OpenGL ES + `StaticLayout` burn-in inside the
/// active foreground transfer service.
class AndroidSubtitlePostProcessor implements SubtitlePostProcessor {
  final AndroidMethodChannelDataSource _androidDataSource;
  final SubtitleSettingsRepository _settingsRepository;
  final CloudSubtitleApiDataSource _cloudApi;
  final SubtitleTranslator _translator;
  final SubtitleCueChunker _cueChunker;
  final AssSubtitleRenderer _assRenderer;

  AndroidSubtitlePostProcessor({
    required this._androidDataSource,
    SubtitleSettingsRepository? settingsRepository,
    CloudSubtitleApiDataSource? cloudApi,
    SubtitleTranslator? translator,
    SubtitleCueChunker? cueChunker,
    AssSubtitleRenderer? assRenderer,
  }) : _settingsRepository =
           settingsRepository ??
           const SubtitleSettingsRepositoryImpl(
             JsonSubtitleSettingsLocalDataSource(),
           ),
       _cloudApi =
           cloudApi ?? const CloudSubtitleApiDataSource(supportsLocalOffline: false),
       _translator =
           translator ??
           CloudSubtitleTranslator(
             settingsRepository:
                 settingsRepository ??
                 const SubtitleSettingsRepositoryImpl(
                   JsonSubtitleSettingsLocalDataSource(),
                 ),
             apiDataSource:
                 cloudApi ??
                 const CloudSubtitleApiDataSource(supportsLocalOffline: false),
           ),
       _cueChunker = cueChunker ?? const SubtitleCueChunker(),
       _assRenderer = assRenderer ?? const AssSubtitleRenderer();

  @override
  bool get isSupported => true;

  @override
  void validateReady() {}

  @override
  Future<void> validateReadyFor(SubtitleOptions options) async {
    if (!options.enabled) return;
    final settings = await _settingsRepository.load();

    if (!settings.hasCloudTranscriptionConfig) {
      throw const ToolUnavailableException(
        tool: 'Cloud Transcription API',
        searched:
            'Turn on "Use My Own Keys" in Subtitle Settings and add your free Groq API key.',
      );
    }

    if (options.mode == SubtitleMode.translated &&
        options.translationStyle != SubtitleTranslationStyle.originalVoice &&
        !settings.hasCloudTranslationConfig) {
      throw const ToolUnavailableException(
        tool: 'Cloud Translation API',
        searched:
            'Turn on "Use My Own Keys" in Subtitle Settings and add a free Gemini or Groq API key for Arabic translation.',
      );
    }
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

    final settings = await _settingsRepository.load();
    await validateReadyFor(options);

    String? extractedAudioPath;
    String? assFilePath;

    try {
      _throwIfCanceled(isCancelRequested);

      onProgress(
        const SubtitleProcessingProgress(
          phase: DownloadPhase.transcribing,
          progressFraction: 0.0,
          message: 'Inspecting downloaded video for subtitles...',
        ),
      );

      final probed = await _probeVideo(jobId: jobId, videoPath: inputVideoPath);
      _throwIfCanceled(isCancelRequested);

      if (!probed.hasAudio) {
        const msg =
            'Download completed (video has no audio track for subtitles).';
        final finalized = await _androidDataSource.finalizeWithoutSubtitles(
          jobId: jobId,
          statusMessage: msg,
        );
        return SubtitleBurnResult(
          outputPath: finalized['output_path']?.toString() ?? inputVideoPath,
          subtitlesBurned: false,
          cueCount: 0,
          statusMessage: msg,
        );
      }

      if (settings.isDurationRestricted &&
          probed.durationSeconds >
              SubtitleSettings.defaultFreeProxyMaxDurationSeconds) {
        final mins = (SubtitleSettings.defaultFreeProxyMaxDurationSeconds / 60)
            .round();
        throw ProcessExecutionException(
          'Free Cloud mode supports videos up to $mins minutes. '
          'Add your own free Groq API key in Subtitle Settings to remove this limit.',
        );
      }

      onProgress(
        const SubtitleProcessingProgress(
          phase: DownloadPhase.transcribing,
          progressFraction: 0.08,
          message: 'Extracting compressed audio for cloud transcription...',
        ),
      );

      final bitrateKbps = probed.durationSeconds > 3600
          ? 32
          : (probed.durationSeconds > 2400 ? 48 : 64);
      extractedAudioPath = await _androidDataSource.extractAudioForSubtitles(
        jobId: jobId,
        videoPath: inputVideoPath,
        bitrateKbps: bitrateKbps,
      );
      _throwIfCanceled(isCancelRequested);

      final audioFile = File(extractedAudioPath);
      if (!await audioFile.exists()) {
        throw const ProcessExecutionException(
          'Failed to locate extracted audio file for subtitle transcription.',
        );
      }

      onProgress(
        const SubtitleProcessingProgress(
          phase: DownloadPhase.transcribing,
          progressFraction: 0.35,
          message: 'Transcribing audio in cloud (Whisper large-v3)...',
        ),
      );

      var track = await _cloudApi.transcribeAudio(
        audioFile: audioFile,
        settings: settings,
        durationSeconds: probed.durationSeconds,
        sourceLanguageHint: options.sourceLanguageHint,
        isCancelRequested: isCancelRequested,
        cancelSignal: cancelSignal,
      );
      _throwIfCanceled(isCancelRequested);

      await _deleteIfExists(extractedAudioPath);
      extractedAudioPath = null;

      onProgress(
        const SubtitleProcessingProgress(
          phase: DownloadPhase.transcribing,
          progressFraction: 0.95,
          message: 'Cloud transcription finished.',
        ),
      );

      if (track.isEmpty) {
        const msg = 'Download completed (no speech detected for subtitles).';
        final finalized = await _androidDataSource.finalizeWithoutSubtitles(
          jobId: jobId,
          statusMessage: msg,
        );
        return SubtitleBurnResult(
          outputPath: finalized['output_path']?.toString() ?? inputVideoPath,
          subtitlesBurned: false,
          detectedLanguage: track.detectedLanguage,
          cueCount: 0,
          statusMessage: msg,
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
        fontName: 'sans-serif',
      );
      final stagingDir = File(inputVideoPath).parent;
      final assFile = File(
        '${stagingDir.path}${Platform.pathSeparator}subtitles.ass',
      );
      await assFile.writeAsBytes(
        <int>[0xEF, 0xBB, 0xBF, ...utf8.encode(assContent)],
        flush: true,
      );
      assFilePath = assFile.path;
      _throwIfCanceled(isCancelRequested);

      onProgress(
        const SubtitleProcessingProgress(
          phase: DownloadPhase.burningSubtitles,
          progressFraction: 0.0,
          message: 'Burning subtitles into video...',
        ),
      );

      final statusMsg = switch (options.translationStyle) {
        SubtitleTranslationStyle.standardArabic =>
          'Download completed with hardcoded Standard Arabic subtitles.',
        SubtitleTranslationStyle.originalVoice =>
          'Download completed with hardcoded subtitles.',
      };

      final burnResult = await _androidDataSource.burnSubtitlesAndExport(
        jobId: jobId,
        inputVideoPath: inputVideoPath,
        assPath: assFile.path,
        statusMessage: statusMsg,
      );
      _throwIfCanceled(isCancelRequested);

      return SubtitleBurnResult(
        outputPath: burnResult['output_path']?.toString() ?? inputVideoPath,
        subtitlesBurned: true,
        detectedLanguage: track.detectedLanguage,
        cueCount: track.cues.length,
        encoderUsed: burnResult['encoder']?.toString() ?? 'h264_mediacodec',
        statusMessage: statusMsg,
      );
    } finally {
      if (extractedAudioPath != null) {
        await _deleteIfExists(extractedAudioPath);
      }
      if (assFilePath != null) {
        await _deleteIfExists(assFilePath);
      }
    }
  }

  Future<_AndroidProbedVideoInfo> _probeVideo({
    required String jobId,
    required String videoPath,
  }) async {
    final map = await _androidDataSource.probeVideoForSubtitles(
      jobId: jobId,
      videoPath: videoPath,
    );
    final width = _asPositiveInt(map['width']) ?? 1920;
    final height = _asPositiveInt(map['height']) ?? 1080;
    final duration = (map['duration_seconds'] as num?)?.toDouble() ?? 0.0;
    final hasAudio = map['has_audio'] != false;
    return _AndroidProbedVideoInfo(
      width: width,
      height: height,
      durationSeconds: duration,
      hasAudio: hasAudio,
    );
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

  static void _throwIfCanceled(bool Function() isCancelRequested) {
    if (isCancelRequested()) {
      throw const ProcessExecutionException('Stopped by user');
    }
  }

  static Future<void> _deleteIfExists(String path) async {
    try {
      final file = File(path);
      if (await file.exists()) {
        await file.delete();
      }
    } catch (_) {}
  }
}
