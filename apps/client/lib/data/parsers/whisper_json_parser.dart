import 'dart:convert';

import 'package:hyper_download_client/core/error/app_exception.dart';
import 'package:hyper_download_client/domain/entities/subtitle_entities.dart';

/// Parses `whisper-cli.exe -oj` / `-ojf` JSON, Groq `verbose_json` responses,
/// and progress output from `whisper-cli.exe -pp` and `ffmpeg.exe -progress pipe:1`.
class WhisperJsonParser {
  static final RegExp _whisperProgressPattern = RegExp(
    r'progress\s*=\s*(\d{1,3})%',
    caseSensitive: false,
  );
  static final RegExp _ffmpegOutTimeUsPattern = RegExp(
    r'^out_time_(?:us|ms)=(\d+)$',
  );
  static final RegExp _timestampPattern = RegExp(
    r'^(\d+):(\d{2}):(\d{2})[,.](\d{1,3})$',
  );
  static final RegExp _nonSpeechCuePattern = RegExp(
    r'^[\[\(]\s*(?:blank[_ ]?audio|silence|no[_ ]?speech|music|applause|laughter|inaudible)\s*[\]\)]$',
    caseSensitive: false,
  );
  static final RegExp _whisperSpecialTokenPattern = RegExp(r'^\[_.*\]$');
  static final RegExp _leadingWhitespacePattern = RegExp(r'^\s');

  static SubtitleTrack parseJson(String rawJson) {
    final dynamic decoded;
    try {
      decoded = jsonDecode(rawJson);
    } catch (err) {
      throw ParseException('Failed to parse Whisper JSON output: $err');
    }
    if (decoded is! Map) {
      throw const ParseException('Whisper JSON root is not an object.');
    }

    String? language;
    final result = decoded['result'];
    if (result is Map) {
      final rawLang = result['language']?.toString().trim();
      if (rawLang != null && rawLang.isNotEmpty) {
        language = rawLang;
      }
    }

    final rawTranscription = decoded['transcription'];
    if (rawTranscription is! List) {
      return SubtitleTrack(detectedLanguage: language, cues: const []);
    }

    final cues = <SubtitleCue>[];
    var nextIndex = 1;
    for (final entry in rawTranscription) {
      if (entry is! Map) continue;
      final rawText = entry['text']?.toString() ?? '';
      final normalized = rawText.replaceAll(RegExp(r'\s+'), ' ').trim();
      if (normalized.isEmpty || _nonSpeechCuePattern.hasMatch(normalized)) {
        continue;
      }

      int? startMs;
      int? endMs;

      final offsets = entry['offsets'];
      if (offsets is Map) {
        startMs = _asNullableInt(offsets['from']);
        endMs = _asNullableInt(offsets['to']);
      }

      if (startMs == null || endMs == null) {
        final timestamps = entry['timestamps'];
        if (timestamps is Map) {
          startMs ??= _parseTimestampMs(timestamps['from']?.toString());
          endMs ??= _parseTimestampMs(timestamps['to']?.toString());
        }
      }

      if (startMs == null || endMs == null) continue;
      final clampedStart = startMs < 0 ? 0 : startMs;
      final clampedEnd = endMs > clampedStart ? endMs : clampedStart + 100;

      final words = _parseWhisperTokens(entry['tokens']);

      cues.add(
        SubtitleCue(
          index: nextIndex++,
          startMs: clampedStart,
          endMs: clampedEnd,
          text: normalized,
          words: words,
        ),
      );
    }

    return SubtitleTrack(
      detectedLanguage: language,
      cues: List<SubtitleCue>.unmodifiable(cues),
    );
  }

  static SubtitleTrack parseGroqVerboseJson(String rawJson) {
    final dynamic decoded;
    try {
      decoded = jsonDecode(rawJson);
    } catch (err) {
      throw ParseException('Failed to parse Groq transcription JSON: $err');
    }
    if (decoded is! Map) {
      throw const ParseException('Groq transcription JSON root is not an object.');
    }

    final rawLang = decoded['language']?.toString().trim();
    final language = (rawLang != null && rawLang.isNotEmpty) ? rawLang : null;

    final allWords = <SubtitleWord>[];
    final rawWords = decoded['words'];
    if (rawWords is List) {
      for (final w in rawWords) {
        if (w is! Map) continue;
        final text = (w['word'] ?? w['text'])?.toString().trim() ?? '';
        if (text.isEmpty) continue;
        final startMs = _secondsToMs(w['start']);
        final endMs = _secondsToMs(w['end']);
        if (startMs == null || endMs == null) continue;
        final safeStart = startMs < 0 ? 0 : startMs;
        final safeEnd = endMs > safeStart ? endMs : safeStart + 50;
        allWords.add(
          SubtitleWord(startMs: safeStart, endMs: safeEnd, text: text),
        );
      }
    }

    final rawSegments = decoded['segments'];
    final cues = <SubtitleCue>[];
    var nextIndex = 1;
    if (rawSegments is List && rawSegments.isNotEmpty) {
      for (final seg in rawSegments) {
        if (seg is! Map) continue;
        final rawText = seg['text']?.toString() ?? '';
        final normalized = rawText.replaceAll(RegExp(r'\s+'), ' ').trim();
        if (normalized.isEmpty || _nonSpeechCuePattern.hasMatch(normalized)) {
          continue;
        }
        final startMs = _secondsToMs(seg['start']);
        final endMs = _secondsToMs(seg['end']);
        if (startMs == null || endMs == null) continue;
        final safeStart = startMs < 0 ? 0 : startMs;
        final safeEnd = endMs > safeStart ? endMs : safeStart + 100;

        final segWords = allWords
            .where((w) => w.endMs > safeStart - 80 && w.startMs < safeEnd + 80)
            .toList(growable: false);

        cues.add(
          SubtitleCue(
            index: nextIndex++,
            startMs: safeStart,
            endMs: safeEnd,
            text: normalized,
            words: List<SubtitleWord>.unmodifiable(segWords),
          ),
        );
      }
    } else if (allWords.isNotEmpty) {
      final joined = allWords.map((w) => w.text).join(' ').trim();
      if (joined.isNotEmpty) {
        cues.add(
          SubtitleCue(
            index: 1,
            startMs: allWords.first.startMs,
            endMs: allWords.last.endMs > allWords.first.startMs
                ? allWords.last.endMs
                : allWords.first.startMs + 300,
            text: joined,
            words: List<SubtitleWord>.unmodifiable(allWords),
          ),
        );
      }
    } else {
      final text = decoded['text']?.toString().trim() ?? '';
      if (text.isNotEmpty && !_nonSpeechCuePattern.hasMatch(text)) {
        final durationMs = _secondsToMs(decoded['duration']) ?? 4000;
        cues.add(
          SubtitleCue(
            index: 1,
            startMs: 0,
            endMs: durationMs > 300 ? durationMs : 4000,
            text: text,
          ),
        );
      }
    }

    return SubtitleTrack(
      detectedLanguage: language,
      cues: List<SubtitleCue>.unmodifiable(cues),
    );
  }

  static List<SubtitleWord> _parseWhisperTokens(Object? rawTokens) {
    if (rawTokens is! List || rawTokens.isEmpty) return const [];

    final words = <SubtitleWord>[];
    String? currentText;
    var currentStartMs = 0;
    var currentEndMs = 0;

    void flushWord() {
      final t = currentText?.trim() ?? '';
      if (t.isNotEmpty) {
        words.add(
          SubtitleWord(
            startMs: currentStartMs,
            endMs: currentEndMs > currentStartMs ? currentEndMs : currentStartMs + 50,
            text: t,
          ),
        );
      }
      currentText = null;
    }

    for (final token in rawTokens) {
      if (token is! Map) continue;
      final rawText = token['text']?.toString() ?? '';
      if (rawText.isEmpty || _whisperSpecialTokenPattern.hasMatch(rawText)) {
        continue;
      }
      if (rawText.contains('\uFFFD')) {
        // Multi-byte UTF-8 sequence split across token pieces; let text chunker handle cleanly.
        return const [];
      }

      int? tokenStartMs;
      int? tokenEndMs;
      final offsets = token['offsets'];
      if (offsets is Map) {
        tokenStartMs = _asNullableInt(offsets['from']);
        tokenEndMs = _asNullableInt(offsets['to']);
      }
      if (tokenStartMs == null || tokenEndMs == null) {
        final timestamps = token['timestamps'];
        if (timestamps is Map) {
          tokenStartMs ??= _parseTimestampMs(timestamps['from']?.toString());
          tokenEndMs ??= _parseTimestampMs(timestamps['to']?.toString());
        }
      }
      if (tokenStartMs == null || tokenEndMs == null) continue;
      final safeStart = tokenStartMs < 0 ? 0 : tokenStartMs;
      final safeEnd = tokenEndMs > safeStart ? tokenEndMs : safeStart + 20;

      final startsNewWord =
          currentText == null || _leadingWhitespacePattern.hasMatch(rawText);
      if (startsNewWord) {
        flushWord();
        final trimmed = rawText.trimLeft();
        if (trimmed.isEmpty) continue;
        currentText = trimmed;
        currentStartMs = safeStart;
        currentEndMs = safeEnd;
      } else {
        currentText = '$currentText$rawText';
        if (safeEnd > currentEndMs) {
          currentEndMs = safeEnd;
        }
      }
    }

    flushWord();
    if (words.any((w) => w.text.contains('\uFFFD'))) {
      return const [];
    }
    return List<SubtitleWord>.unmodifiable(words);
  }

  static int? _secondsToMs(Object? raw) {
    if (raw is int) return raw * 1000;
    if (raw is num) return (raw.toDouble() * 1000.0).round();
    if (raw is String) {
      final parsed = double.tryParse(raw.trim());
      if (parsed != null) return (parsed * 1000.0).round();
    }
    return null;
  }

  static double? parseProgressLine(String line) {
    final match = _whisperProgressPattern.firstMatch(line);
    if (match == null) return null;
    final pct = int.tryParse(match.group(1)!);
    if (pct == null) return null;
    return (pct / 100.0).clamp(0.0, 1.0);
  }

  static double? parseFfmpegOutTimeFraction(
    String line,
    double durationSeconds,
  ) {
    if (durationSeconds <= 0) return null;
    final match = _ffmpegOutTimeUsPattern.firstMatch(line.trim());
    if (match == null) return null;
    final micros = int.tryParse(match.group(1)!);
    if (micros == null || micros < 0) return null;
    final totalMicros = durationSeconds * 1000000.0;
    if (totalMicros <= 0) return null;
    return (micros / totalMicros).clamp(0.0, 1.0);
  }

  static int? _parseTimestampMs(String? raw) {
    if (raw == null) return null;
    final match = _timestampPattern.firstMatch(raw.trim());
    if (match == null) return null;
    final hours = int.tryParse(match.group(1)!);
    final minutes = int.tryParse(match.group(2)!);
    final seconds = int.tryParse(match.group(3)!);
    final fracStr = match.group(4)!.padRight(3, '0');
    final millis = int.tryParse(fracStr.substring(0, 3));
    if (hours == null || minutes == null || seconds == null || millis == null) {
      return null;
    }
    return (((hours * 60) + minutes) * 60 + seconds) * 1000 + millis;
  }

  static int? _asNullableInt(Object? raw) {
    if (raw is int) return raw;
    if (raw is num) return raw.toInt();
    if (raw is String) return int.tryParse(raw.trim());
    return null;
  }
}
