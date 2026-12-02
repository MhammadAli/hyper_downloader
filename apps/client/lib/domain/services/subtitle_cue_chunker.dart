import 'dart:math' as math;

import 'package:hyper_download_client/domain/entities/subtitle_entities.dart';

/// Splits long transcript cues into concise 1–2 line subtitle chunks with synced timings.
class SubtitleCueChunker {
  static final RegExp _strongPunctuation = RegExp(r'[.!?؟]$');
  static final RegExp _softPunctuation = RegExp(r'[،,;؛:]$');
  static final RegExp _clauseSplitPattern = RegExp(r'(?<=[.!?؟،,;؛:])\s+');

  const SubtitleCueChunker();

  SubtitleTrack chunkForDisplay(
    SubtitleTrack track, {
    required bool isPortrait,
  }) {
    final maxCharsPerLine = isPortrait ? 24 : 38;
    final maxCharsPerCue = isPortrait ? 46 : 72;
    final maxDurationMs = isPortrait ? 4500 : 5500;

    final output = <SubtitleCue>[];
    var nextIndex = 1;

    for (final cue in track.cues) {
      final normalizedText = _normalize(cue.text);
      if (normalizedText.isEmpty) continue;

      final startMs = math.max(0, cue.startMs);
      final endMs = math.max(startMs + 300, cue.endMs);
      final durationMs = endMs - startMs;

      final wrappedLines = wrapLines(
        normalizedText,
        maxCharsPerLine: maxCharsPerLine,
      );
      if (wrappedLines.length <= 2 &&
          wrappedLines.every((l) => l.length <= maxCharsPerLine) &&
          durationMs <= maxDurationMs) {
        output.add(
          SubtitleCue(
            index: nextIndex++,
            startMs: startMs,
            endMs: endMs,
            text: normalizedText,
          ),
        );
        continue;
      }

      final splitCues = cue.words.isNotEmpty
          ? _chunkUsingWords(
              cue.words,
              fallbackStartMs: startMs,
              fallbackEndMs: endMs,
              maxCharsPerLine: maxCharsPerLine,
              maxCharsPerCue: maxCharsPerCue,
              maxDurationMs: maxDurationMs,
            )
          : _chunkUsingText(
              normalizedText,
              startMs: startMs,
              endMs: endMs,
              maxCharsPerLine: maxCharsPerLine,
              maxCharsPerCue: maxCharsPerCue,
              maxDurationMs: maxDurationMs,
            );

      for (final chunk in splitCues) {
        final chunkText = _normalize(chunk.text);
        if (chunkText.isEmpty) continue;
        output.add(
          SubtitleCue(
            index: nextIndex++,
            startMs: chunk.startMs,
            endMs: chunk.endMs,
            text: chunkText,
          ),
        );
      }
    }

    return SubtitleTrack(
      detectedLanguage: track.detectedLanguage,
      cues: List<SubtitleCue>.unmodifiable(output),
    );
  }

  static List<String> wrapLines(String text, {required int maxCharsPerLine}) {
    final normalized = _normalize(text);
    if (normalized.isEmpty) return const [];
    if (normalized.length <= maxCharsPerLine) return [normalized];

    final words = normalized.split(' ');
    final lines = <String>[];
    var current = StringBuffer();

    for (final word in words) {
      if (current.isEmpty) {
        current.write(word);
        continue;
      }
      if (current.length + 1 + word.length <= maxCharsPerLine) {
        current.write(' ');
        current.write(word);
      } else {
        lines.add(current.toString());
        current = StringBuffer(word);
      }
    }
    if (current.isNotEmpty) {
      lines.add(current.toString());
    }
    return lines;
  }

  static bool _fitsDisplayBudget(
    String candidate, {
    required int maxCharsPerLine,
    required int maxCharsPerCue,
  }) {
    if (candidate.length > maxCharsPerCue) return false;
    final lines = wrapLines(candidate, maxCharsPerLine: maxCharsPerLine);
    return lines.length <= 2 &&
        lines.every((line) => line.length <= maxCharsPerLine);
  }

  List<SubtitleCue> _chunkUsingWords(
    List<SubtitleWord> rawWords, {
    required int fallbackStartMs,
    required int fallbackEndMs,
    required int maxCharsPerLine,
    required int maxCharsPerCue,
    required int maxDurationMs,
  }) {
    final words = rawWords
        .map(
          (w) => SubtitleWord(
            startMs: math.max(0, w.startMs),
            endMs: math.max(w.startMs + 50, w.endMs),
            text: _normalize(w.text),
          ),
        )
        .where((w) => w.text.isNotEmpty)
        .toList(growable: false);

    if (words.isEmpty) {
      return const [];
    }

    final chunks = <SubtitleCue>[];
    var chunkWords = <SubtitleWord>[];

    void flushChunk() {
      if (chunkWords.isEmpty) return;
      final joined = _normalize(chunkWords.map((w) => w.text).join(' '));
      final start = chunkWords.first.startMs;
      final end = math.max(start + 250, chunkWords.last.endMs);
      chunks.add(SubtitleCue(index: 0, startMs: start, endMs: end, text: joined));
      chunkWords = <SubtitleWord>[];
    }

    for (var i = 0; i < words.length; i++) {
      final word = words[i];
      if (chunkWords.isEmpty) {
        chunkWords.add(word);
        continue;
      }

      final prevWord = chunkWords.last;
      final pauseGapMs = word.startMs - prevWord.endMs;
      final currentText = _normalize(chunkWords.map((w) => w.text).join(' '));
      final candidateText = '$currentText ${word.text}';
      final candidateDuration = word.endMs - chunkWords.first.startMs;

      final exceedsBudget =
          !_fitsDisplayBudget(
            candidateText,
            maxCharsPerLine: maxCharsPerLine,
            maxCharsPerCue: maxCharsPerCue,
          ) ||
          candidateDuration > maxDurationMs;

      if (exceedsBudget) {
        flushChunk();
        chunkWords.add(word);
        continue;
      }

      final strongEnd = _strongPunctuation.hasMatch(prevWord.text);
      if (strongEnd && currentText.length >= 16) {
        flushChunk();
        chunkWords.add(word);
        continue;
      }

      final softPause =
          _softPunctuation.hasMatch(prevWord.text) || pauseGapMs >= 450;
      if (softPause && currentText.length >= maxCharsPerLine) {
        flushChunk();
        chunkWords.add(word);
        continue;
      }

      chunkWords.add(word);
    }

    flushChunk();

    // Ensure strictly monotonic non-overlapping times bounded reasonably.
    for (var i = 0; i < chunks.length; i++) {
      final prevEnd = i > 0 ? chunks[i - 1].endMs : fallbackStartMs;
      final start = math.max(prevEnd, chunks[i].startMs);
      final end = math.max(start + 250, chunks[i].endMs);
      chunks[i] = chunks[i].copyWith(startMs: start, endMs: end);
    }
    if (chunks.isNotEmpty && chunks.last.endMs < fallbackEndMs) {
      final last = chunks.last;
      if (fallbackEndMs - last.startMs <= maxDurationMs + 1000) {
        chunks[chunks.length - 1] = last.copyWith(endMs: fallbackEndMs);
      }
    }

    return chunks;
  }

  List<SubtitleCue> _chunkUsingText(
    String text, {
    required int startMs,
    required int endMs,
    required int maxCharsPerLine,
    required int maxCharsPerCue,
    required int maxDurationMs,
  }) {
    final clauses = text
        .split(_clauseSplitPattern)
        .map(_normalize)
        .where((part) => part.isNotEmpty)
        .toList(growable: false);

    final segments = <String>[];
    var current = '';

    for (final clause in clauses) {
      final candidate = current.isEmpty ? clause : '$current $clause';
      if (current.isNotEmpty &&
          _fitsDisplayBudget(
            candidate,
            maxCharsPerLine: maxCharsPerLine,
            maxCharsPerCue: maxCharsPerCue,
          ) &&
          !_strongPunctuation.hasMatch(current)) {
        current = candidate;
        continue;
      }

      if (current.isNotEmpty) {
        segments.add(current);
      }

      if (_fitsDisplayBudget(
        clause,
        maxCharsPerLine: maxCharsPerLine,
        maxCharsPerCue: maxCharsPerCue,
      )) {
        current = clause;
      } else {
        final pieces = _splitByWordBudget(
          clause,
          maxCharsPerLine: maxCharsPerLine,
          maxCharsPerCue: maxCharsPerCue,
        );
        if (pieces.isNotEmpty) {
          segments.addAll(pieces.take(pieces.length - 1));
          current = pieces.last;
        } else {
          current = '';
        }
      }
    }
    if (current.isNotEmpty) {
      segments.add(current);
    }

    if (segments.isEmpty) {
      return [SubtitleCue(index: 0, startMs: startMs, endMs: endMs, text: text)];
    }

    // If total duration is much longer than maxDurationMs * segments.length, split oversized segments by words.
    final minRequiredSegments = ((endMs - startMs) / maxDurationMs).ceil();
    while (segments.length < minRequiredSegments) {
      var longestIdx = -1;
      var longestWords = 1;
      for (var i = 0; i < segments.length; i++) {
        final wordCount = segments[i].split(' ').length;
        if (wordCount > longestWords) {
          longestWords = wordCount;
          longestIdx = i;
        }
      }
      if (longestIdx == -1) break;
      final splitPair = _splitInHalfByWords(segments[longestIdx]);
      if (splitPair == null) break;
      segments.replaceRange(longestIdx, longestIdx + 1, splitPair);
    }

    final totalChars = segments.fold<int>(
      0,
      (sum, seg) => sum + math.max(1, seg.length),
    );
    final totalDuration = math.max(300 * segments.length, endMs - startMs);

    final result = <SubtitleCue>[];
    var cursorMs = startMs;
    var remainingChars = totalChars;
    var remainingDuration = totalDuration;

    for (var i = 0; i < segments.length; i++) {
      final seg = segments[i];
      final segWeight = math.max(1, seg.length);
      final isLast = i == segments.length - 1;
      final segDuration = isLast
          ? math.max(300, remainingDuration)
          : math.max(
              300,
              (remainingDuration * (segWeight / remainingChars)).round(),
            );
      final segEnd = isLast ? math.max(cursorMs + 300, endMs) : cursorMs + segDuration;
      result.add(
        SubtitleCue(index: 0, startMs: cursorMs, endMs: segEnd, text: seg),
      );
      cursorMs = segEnd;
      remainingChars -= segWeight;
      remainingDuration = math.max(0, remainingDuration - segDuration);
    }

    return result;
  }

  static List<String> _splitByWordBudget(
    String clause, {
    required int maxCharsPerLine,
    required int maxCharsPerCue,
  }) {
    final words = clause.split(' ');
    final chunks = <String>[];
    var current = '';

    for (final word in words) {
      if (word.isEmpty) continue;
      final candidate = current.isEmpty ? word : '$current $word';
      if (current.isEmpty ||
          _fitsDisplayBudget(
            candidate,
            maxCharsPerLine: maxCharsPerLine,
            maxCharsPerCue: maxCharsPerCue,
          )) {
        current = candidate;
      } else {
        chunks.add(current);
        current = word;
      }
    }
    if (current.isNotEmpty) {
      chunks.add(current);
    }
    return chunks;
  }

  static List<String>? _splitInHalfByWords(String segment) {
    final words = segment.split(' ').where((w) => w.isNotEmpty).toList();
    if (words.length < 2) return null;
    final mid = words.length ~/ 2;
    return [words.sublist(0, mid).join(' '), words.sublist(mid).join(' ')];
  }

  static String _normalize(String raw) =>
      raw.replaceAll(RegExp(r'\s+'), ' ').trim();
}
