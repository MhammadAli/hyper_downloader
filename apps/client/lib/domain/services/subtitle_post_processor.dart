import 'package:hyper_download_client/core/error/app_exception.dart';
import 'package:hyper_download_client/domain/entities/subtitle_entities.dart';

/// Platform capability boundary for transcribing and burning hardcoded subtitles.
abstract interface class SubtitlePostProcessor {
  bool get isSupported;

  /// Verifies required local tools and models before starting a transfer.
  /// Throws [ToolUnavailableException] when prerequisites are missing.
  void validateReady();

  /// Verifies cloud/local prerequisites for the requested [options].
  Future<void> validateReadyFor(SubtitleOptions options);

  /// Transcribes [inputVideoPath] and burns subtitles when speech cues exist.
  Future<SubtitleBurnResult> processVideo({
    required String jobId,
    required String inputVideoPath,
    required SubtitleOptions options,
    required bool Function() isCancelRequested,
    required Future<void> cancelSignal,
    required void Function(SubtitleProcessingProgress progress) onProgress,
  });
}

/// Default implementation on platforms where hardcoded subtitle generation is not yet supported.
class UnsupportedSubtitlePostProcessor implements SubtitlePostProcessor {
  const UnsupportedSubtitlePostProcessor();

  @override
  bool get isSupported => false;

  @override
  void validateReady() {
    throw const ToolUnavailableException(
      tool: 'whisper-cli',
      searched: 'Not supported on this platform yet.',
    );
  }

  @override
  Future<void> validateReadyFor(SubtitleOptions options) async => validateReady();

  @override
  Future<SubtitleBurnResult> processVideo({
    required String jobId,
    required String inputVideoPath,
    required SubtitleOptions options,
    required bool Function() isCancelRequested,
    required Future<void> cancelSignal,
    required void Function(SubtitleProcessingProgress progress) onProgress,
  }) async {
    validateReady();
    throw UnimplementedError();
  }
}
