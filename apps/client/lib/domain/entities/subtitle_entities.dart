import 'package:equatable/equatable.dart';
import 'package:hyper_download_client/domain/entities/download_entities.dart';

/// Controls whether subtitles keep the video's original spoken language or are translated.
enum SubtitleMode { originalVoice, translated }

/// Output style for generated subtitles.
enum SubtitleTranslationStyle { originalVoice, standardArabic }

/// User configuration for optional subtitle generation and burn-in.
class SubtitleOptions extends Equatable {
  final bool enabled;
  final SubtitleMode mode;
  final SubtitleTranslationStyle translationStyle;
  final bool keepTechTermsInEnglish;
  final String? sourceLanguageHint;
  final String? targetLanguage;

  const SubtitleOptions({
    required this.enabled,
    this.mode = SubtitleMode.originalVoice,
    this.translationStyle = SubtitleTranslationStyle.originalVoice,
    this.keepTechTermsInEnglish = true,
    this.sourceLanguageHint,
    this.targetLanguage,
  });

  const SubtitleOptions.disabled()
    : enabled = false,
      mode = SubtitleMode.originalVoice,
      translationStyle = SubtitleTranslationStyle.originalVoice,
      keepTechTermsInEnglish = true,
      sourceLanguageHint = null,
      targetLanguage = null;

  const SubtitleOptions.hardcodedOriginal({this.sourceLanguageHint})
    : enabled = true,
      mode = SubtitleMode.originalVoice,
      translationStyle = SubtitleTranslationStyle.originalVoice,
      keepTechTermsInEnglish = true,
      targetLanguage = null;

  const SubtitleOptions.translatedArabic({
    SubtitleTranslationStyle style = SubtitleTranslationStyle.standardArabic,
    this.sourceLanguageHint,
    this.keepTechTermsInEnglish = true,
  }) : assert(style != SubtitleTranslationStyle.originalVoice),
       enabled = true,
       mode = SubtitleMode.translated,
       translationStyle = style,
       targetLanguage = 'ar';

  @override
  List<Object?> get props => [
    enabled,
    mode,
    translationStyle,
    keepTechTermsInEnglish,
    sourceLanguageHint,
    targetLanguage,
  ];
}

/// Word-level timing anchor used to split long transcripts into clean 1–2 line cues.
class SubtitleWord extends Equatable {
  final int startMs;
  final int endMs;
  final String text;

  const SubtitleWord({
    required this.startMs,
    required this.endMs,
    required this.text,
  });

  Map<String, dynamic> toJson() => {
    'start_ms': startMs,
    'end_ms': endMs,
    'text': text,
  };

  factory SubtitleWord.fromJson(Map<String, dynamic> json) {
    return SubtitleWord(
      startMs: SubtitleCue._asInt(json['start_ms']),
      endMs: SubtitleCue._asInt(json['end_ms']),
      text: json['text']?.toString() ?? '',
    );
  }

  @override
  List<Object?> get props => [startMs, endMs, text];
}

/// One timed subtitle segment with millisecond offsets, JSON-serializable for translation.
class SubtitleCue extends Equatable {
  final int index;
  final int startMs;
  final int endMs;
  final String text;
  final List<SubtitleWord> words;

  const SubtitleCue({
    required this.index,
    required this.startMs,
    required this.endMs,
    required this.text,
    this.words = const [],
  });

  SubtitleCue copyWith({
    int? index,
    int? startMs,
    int? endMs,
    String? text,
    List<SubtitleWord>? words,
  }) {
    return SubtitleCue(
      index: index ?? this.index,
      startMs: startMs ?? this.startMs,
      endMs: endMs ?? this.endMs,
      text: text ?? this.text,
      words: words ?? this.words,
    );
  }

  Map<String, dynamic> toJson() => {
    'index': index,
    'start_ms': startMs,
    'end_ms': endMs,
    'text': text,
    if (words.isNotEmpty)
      'words': words.map((w) => w.toJson()).toList(growable: false),
  };

  factory SubtitleCue.fromJson(Map<String, dynamic> json) {
    final rawWords = json['words'];
    final parsedWords = <SubtitleWord>[];
    if (rawWords is List) {
      for (final item in rawWords) {
        if (item is Map<String, dynamic>) {
          parsedWords.add(SubtitleWord.fromJson(item));
        } else if (item is Map) {
          parsedWords.add(
            SubtitleWord.fromJson(Map<String, dynamic>.from(item)),
          );
        }
      }
    }
    return SubtitleCue(
      index: _asInt(json['index']),
      startMs: _asInt(json['start_ms']),
      endMs: _asInt(json['end_ms']),
      text: json['text']?.toString() ?? '',
      words: List<SubtitleWord>.unmodifiable(parsedWords),
    );
  }

  static int _asInt(Object? raw) {
    if (raw is int) return raw;
    if (raw is num) return raw.toInt();
    if (raw is String) return int.tryParse(raw) ?? 0;
    return 0;
  }

  @override
  List<Object?> get props => [index, startMs, endMs, text, words];
}

/// Structured transcript of timed cues ready for rendering or JSON translation.
class SubtitleTrack extends Equatable {
  final String? detectedLanguage;
  final List<SubtitleCue> cues;

  const SubtitleTrack({this.detectedLanguage, required this.cues});

  bool get isEmpty => cues.isEmpty;

  Map<String, dynamic> toJson() => {
    'language': detectedLanguage,
    'cues': cues.map((cue) => cue.toJson()).toList(growable: false),
  };

  factory SubtitleTrack.fromJson(Map<String, dynamic> json) {
    final rawCues = json['cues'];
    final parsedCues = <SubtitleCue>[];
    if (rawCues is List) {
      for (final item in rawCues) {
        if (item is Map<String, dynamic>) {
          parsedCues.add(SubtitleCue.fromJson(item));
        } else if (item is Map) {
          parsedCues.add(SubtitleCue.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }
    final lang = json['language']?.toString().trim();
    return SubtitleTrack(
      detectedLanguage: (lang == null || lang.isEmpty) ? null : lang,
      cues: List<SubtitleCue>.unmodifiable(parsedCues),
    );
  }

  @override
  List<Object?> get props => [detectedLanguage, cues];
}

/// Incremental progress emitted by [SubtitlePostProcessor] during transcription and burn-in.
class SubtitleProcessingProgress extends Equatable {
  final DownloadPhase phase;
  final double? progressFraction;
  final String message;

  const SubtitleProcessingProgress({
    required this.phase,
    this.progressFraction,
    required this.message,
  });

  @override
  List<Object?> get props => [phase, progressFraction, message];
}

/// Final outcome of subtitle transcription and video burn-in post-processing.
class SubtitleBurnResult extends Equatable {
  final String outputPath;
  final bool subtitlesBurned;
  final String? detectedLanguage;
  final int cueCount;
  final String? encoderUsed;
  final String statusMessage;

  const SubtitleBurnResult({
    required this.outputPath,
    required this.subtitlesBurned,
    this.detectedLanguage,
    required this.cueCount,
    this.encoderUsed,
    required this.statusMessage,
  });

  @override
  List<Object?> get props => [
    outputPath,
    subtitlesBurned,
    detectedLanguage,
    cueCount,
    encoderUsed,
    statusMessage,
  ];
}
