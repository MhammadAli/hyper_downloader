import 'dart:math' as math;

import 'package:hyper_download_client/domain/entities/subtitle_entities.dart';

/// Renders a [SubtitleTrack] into an Advanced SubStation Alpha (`.ass`) script
/// scaled cleanly for both landscape (16:9) and vertical (9:16) videos.
class AssSubtitleRenderer {
  static final RegExp _arabicScriptPattern = RegExp(r'[\u0600-\u06FF]');

  const AssSubtitleRenderer();

  String render(
    SubtitleTrack track, {
    int videoWidth = 1920,
    int videoHeight = 1080,
    String fontName = 'Segoe UI',
  }) {
    final safeWidth = videoWidth > 0 ? videoWidth : 1920;
    final safeHeight = videoHeight > 0 ? videoHeight : 1080;
    final safeFont = fontName.trim().isNotEmpty ? fontName.trim() : 'Segoe UI';
    final isPortrait = safeHeight > safeWidth;

    final fontSize = isPortrait
        ? (safeWidth * 0.048).round().clamp(16, 56)
        : (safeHeight * 0.045).round().clamp(16, 62);
    final marginH = (safeWidth * 0.06).round().clamp(16, 120);
    final marginV = (safeHeight * 0.055).round().clamp(20, 120);
    final outlineWidth = math.max(1.5, fontSize / 16.0);
    final shadowDepth = math.max(1.0, fontSize / 26.0);
    final maxCharsPerLine = isPortrait ? 24 : 38;

    final buf = StringBuffer()
      ..writeln('[Script Info]')
      ..writeln('Title: HyperDownload Subtitles')
      ..writeln('ScriptType: v4.00+')
      ..writeln('PlayResX: $safeWidth')
      ..writeln('PlayResY: $safeHeight')
      ..writeln('ScaledBorderAndShadow: yes')
      ..writeln('WrapStyle: 0')
      ..writeln()
      ..writeln('[V4+ Styles]')
      ..writeln(
        'Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, '
        'OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, '
        'ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, '
        'Alignment, MarginL, MarginR, MarginV, Encoding',
      )
      ..writeln(
        'Style: Default,$safeFont,$fontSize,&H00FFFFFF,&H000000FF,'
        '&H00000000,&H80000000,-1,0,0,0,100,100,0,0,1,'
        '${outlineWidth.toStringAsFixed(1)},${shadowDepth.toStringAsFixed(1)},'
        '2,$marginH,$marginH,$marginV,1',
      )
      ..writeln()
      ..writeln('[Events]')
      ..writeln(
        'Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text',
      );

    for (final cue in track.cues) {
      final cleaned = _normalizeWhitespace(cue.text);
      if (cleaned.isEmpty) continue;
      final startMs = math.max(0, cue.startMs);
      final endMs = math.max(startMs + 100, cue.endMs);
      final escaped = _escapeAssText(cleaned);
      final wrapped = _wrapText(escaped, maxCharsPerLine: maxCharsPerLine);
      final bidiWrapped = _applyRtlLineMarkers(wrapped);
      buf.writeln(
        'Dialogue: 0,${_formatAssTime(startMs)},${_formatAssTime(endMs)},'
        'Default,,0,0,0,,$bidiWrapped',
      );
    }

    return buf.toString();
  }

  static String _normalizeWhitespace(String raw) =>
      raw.replaceAll(RegExp(r'\s+'), ' ').trim();

  static String _escapeAssText(String text) => text
      .replaceAll(r'\', r'\\')
      .replaceAll('{', r'\{')
      .replaceAll('}', r'\}');

  static String _wrapText(String text, {required int maxCharsPerLine}) {
    if (text.length <= maxCharsPerLine) return text;

    final words = text.split(' ');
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
    return lines.join(r'\N');
  }

  static String _applyRtlLineMarkers(String assLineText) {
    if (!_arabicScriptPattern.hasMatch(assLineText)) return assLineText;
    final segments = assLineText.split(r'\N');
    return segments
        .map(
          (seg) => _arabicScriptPattern.hasMatch(seg)
              ? '\u202B$seg\u202C'
              : seg,
        )
        .join(r'\N');
  }

  static String _formatAssTime(int totalMs) {
    final safeMs = math.max(0, totalMs);
    final totalCentiseconds = (safeMs / 10).round();
    final cs = totalCentiseconds % 100;
    final totalSeconds = totalCentiseconds ~/ 100;
    final seconds = totalSeconds % 60;
    final totalMinutes = totalSeconds ~/ 60;
    final minutes = totalMinutes % 60;
    final hours = totalMinutes ~/ 60;
    return '$hours:'
        '${minutes.toString().padLeft(2, '0')}:'
        '${seconds.toString().padLeft(2, '0')}.'
        '${cs.toString().padLeft(2, '0')}';
  }
}
