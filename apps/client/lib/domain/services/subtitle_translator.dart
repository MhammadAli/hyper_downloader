import 'package:hyper_download_client/domain/entities/subtitle_entities.dart';

/// Contract for translating a structured [SubtitleTrack] into Arabic (MSA or Egyptian).
abstract interface class SubtitleTranslator {
  Future<SubtitleTrack> translate(
    SubtitleTrack track, {
    required SubtitleTranslationStyle style,
    bool keepTechTermsInEnglish = true,
    bool Function()? isCancelRequested,
    Future<void>? cancelSignal,
    void Function(double? fraction, String message)? onProgress,
  });
}

/// Default pass-through translator used when original-language subtitles are requested.
class PassThroughSubtitleTranslator implements SubtitleTranslator {
  const PassThroughSubtitleTranslator();

  @override
  Future<SubtitleTrack> translate(
    SubtitleTrack track, {
    required SubtitleTranslationStyle style,
    bool keepTechTermsInEnglish = true,
    bool Function()? isCancelRequested,
    Future<void>? cancelSignal,
    void Function(double? fraction, String message)? onProgress,
  }) async => track;
}
