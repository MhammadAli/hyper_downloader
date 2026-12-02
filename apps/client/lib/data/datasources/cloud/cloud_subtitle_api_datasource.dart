import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:hyper_download_client/core/error/app_exception.dart';
import 'package:hyper_download_client/data/parsers/whisper_json_parser.dart';
import 'package:hyper_download_client/domain/entities/subtitle_entities.dart';
import 'package:hyper_download_client/domain/entities/subtitle_settings.dart';
import 'package:hyper_download_client/domain/repositories/subtitle_settings_repository.dart';
import 'package:hyper_download_client/domain/services/subtitle_translator.dart';

/// Pure `dart:io` HTTP client for cloud transcription (Groq `whisper-large-v3` or Proxy)
/// and Arabic subtitle translation (Gemini 2.5 Flash, Groq LLM, or Proxy).
class CloudSubtitleApiDataSource {
  static const String defaultGroqBaseUrl = 'https://api.groq.com/openai/v1';
  static const String defaultGeminiBaseUrl =
      'https://generativelanguage.googleapis.com/v1beta';

  final String groqBaseUrl;
  final String geminiBaseUrl;
  final HttpClient Function()? httpClientFactory;

  const CloudSubtitleApiDataSource({
    this.groqBaseUrl = defaultGroqBaseUrl,
    this.geminiBaseUrl = defaultGeminiBaseUrl,
    this.httpClientFactory,
  });

  Future<SubtitleTrack> transcribeAudio({
    required File audioFile,
    required SubtitleSettings settings,
    required double durationSeconds,
    String? sourceLanguageHint,
    required bool Function() isCancelRequested,
    required Future<void> cancelSignal,
  }) async {
    final useDirectGroq = settings.hasCustomGroqKey;
    final endpoint = useDirectGroq
        ? _joinUrl(groqBaseUrl, '/audio/transcriptions')
        : settings.hasProxyUrl
        ? _joinUrl(settings.freeProxyBaseUrl, '/v1/transcribe')
        : throw const ToolUnavailableException(
            tool: 'Cloud Transcription API',
            searched:
                'Configure a Free Proxy URL or a Custom Groq API Key in Subtitle Settings.',
          );

    if (!useDirectGroq &&
        durationSeconds > SubtitleSettings.defaultFreeProxyMaxDurationSeconds) {
      final mins = (SubtitleSettings.defaultFreeProxyMaxDurationSeconds / 60)
          .round();
      throw ProcessExecutionException(
        'Free Cloud mode supports videos up to $mins minutes. '
        'Add your own free Groq API key in Settings to remove this limit, or switch to Local Offline mode.',
      );
    }

    final audioBytes = await audioFile.readAsBytes();
    final filename = audioFile.uri.pathSegments.isNotEmpty
        ? audioFile.uri.pathSegments.last
        : 'audio.mp3';

    final boundary =
        '----HyperDLBoundary${DateTime.now().microsecondsSinceEpoch}';
    final fields = <MapEntry<String, String>>[
      const MapEntry('model', 'whisper-large-v3'),
      const MapEntry('response_format', 'verbose_json'),
      const MapEntry('timestamp_granularities[]', 'word'),
      const MapEntry('timestamp_granularities[]', 'segment'),
      if (sourceLanguageHint != null &&
          sourceLanguageHint.trim().isNotEmpty &&
          sourceLanguageHint.trim().toLowerCase() != 'auto')
        MapEntry('language', sourceLanguageHint.trim().toLowerCase()),
    ];

    final bodyBytes = _buildMultipartBody(
      boundary: boundary,
      fields: fields,
      fileFieldName: 'file',
      filename: filename,
      fileContentType: _contentTypeForFilename(filename),
      fileBytes: audioBytes,
    );

    final headers = <String, String>{
      'Content-Type': 'multipart/form-data; boundary=$boundary',
      if (useDirectGroq)
        'Authorization': 'Bearer ${settings.customGroqApiKey.trim()}',
      if (!useDirectGroq && durationSeconds > 0)
        'X-Video-Duration-Seconds': durationSeconds.ceil().toString(),
    };

    final response = await _sendPost(
      uri: Uri.parse(endpoint),
      headers: headers,
      bodyBytes: bodyBytes,
      timeout: const Duration(minutes: 3),
      isCancelRequested: isCancelRequested,
      cancelSignal: cancelSignal,
    );

    _throwIfHttpError(
      response,
      serviceName: useDirectGroq ? 'Groq Whisper' : 'Free Subtitle Proxy',
      isCustomKey: useDirectGroq,
    );

    return WhisperJsonParser.parseGroqVerboseJson(response.body);
  }

  Future<SubtitleTrack> translateTrack({
    required SubtitleTrack track,
    required SubtitleSettings settings,
    required SubtitleTranslationStyle style,
    bool keepTechTermsInEnglish = true,
    required bool Function() isCancelRequested,
    required Future<void> cancelSignal,
    void Function(double? fraction, String message)? onProgress,
  }) async {
    if (track.isEmpty || style == SubtitleTranslationStyle.originalVoice) {
      return track;
    }

    if (!settings.hasCloudTranslationConfig) {
      throw const ToolUnavailableException(
        tool: 'Cloud Translation API',
        searched:
            'Configure a Custom Gemini/Groq API key or Free Proxy URL in Subtitle Settings.',
      );
    }

    const batchSize = 30;
    final totalCues = track.cues.length;
    final totalBatches = (totalCues / batchSize).ceil();
    final translatedTextByIndex = <int, String>{};

    final styleLabel = style == SubtitleTranslationStyle.egyptianArabic
        ? 'Egyptian Arabic'
        : 'Standard Arabic';

    for (var batchIdx = 0; batchIdx < totalBatches; batchIdx++) {
      if (isCancelRequested()) {
        throw const ProcessExecutionException('Stopped by user');
      }

      final start = batchIdx * batchSize;
      final end = math.min(start + batchSize, totalCues);
      final batch = track.cues.sublist(start, end);

      onProgress?.call(
        batchIdx / totalBatches,
        'Translating subtitles to $styleLabel (${batchIdx + 1}/$totalBatches)...',
      );

      final translatedBatch = await _translateBatch(
        cues: batch,
        sourceLanguage: track.detectedLanguage,
        settings: settings,
        style: style,
        keepTechTermsInEnglish: keepTechTermsInEnglish,
        isCancelRequested: isCancelRequested,
        cancelSignal: cancelSignal,
      );

      translatedTextByIndex.addAll(translatedBatch);
    }

    onProgress?.call(1.0, 'Translated subtitles to $styleLabel.');

    final updatedCues = track.cues
        .map((cue) {
          final translated = translatedTextByIndex[cue.index]?.trim();
          return SubtitleCue(
            index: cue.index,
            startMs: cue.startMs,
            endMs: cue.endMs,
            text: (translated != null && translated.isNotEmpty)
                ? translated
                : cue.text,
          );
        })
        .toList(growable: false);

    return SubtitleTrack(
      detectedLanguage: 'ar',
      cues: List<SubtitleCue>.unmodifiable(updatedCues),
    );
  }

  Future<Map<int, String>> _translateBatch({
    required List<SubtitleCue> cues,
    required String? sourceLanguage,
    required SubtitleSettings settings,
    required SubtitleTranslationStyle style,
    required bool keepTechTermsInEnglish,
    required bool Function() isCancelRequested,
    required Future<void> cancelSignal,
  }) async {
    final payloadCues = cues
        .map((c) => {'index': c.index, 'text': c.text})
        .toList(growable: false);

    if (settings.hasCustomGeminiKey) {
      return _translateViaGemini(
        payloadCues: payloadCues,
        sourceLanguage: sourceLanguage,
        apiKey: settings.customGeminiApiKey.trim(),
        style: style,
        keepTechTermsInEnglish: keepTechTermsInEnglish,
        isCancelRequested: isCancelRequested,
        cancelSignal: cancelSignal,
      );
    }

    if (settings.hasCustomGroqKey) {
      return _translateViaGroqChat(
        payloadCues: payloadCues,
        sourceLanguage: sourceLanguage,
        apiKey: settings.customGroqApiKey.trim(),
        style: style,
        keepTechTermsInEnglish: keepTechTermsInEnglish,
        isCancelRequested: isCancelRequested,
        cancelSignal: cancelSignal,
      );
    }

    return _translateViaProxy(
      payloadCues: payloadCues,
      sourceLanguage: sourceLanguage,
      proxyBaseUrl: settings.freeProxyBaseUrl.trim(),
      style: style,
      keepTechTermsInEnglish: keepTechTermsInEnglish,
      isCancelRequested: isCancelRequested,
      cancelSignal: cancelSignal,
    );
  }

  Future<Map<int, String>> _translateViaGemini({
    required List<Map<String, Object>> payloadCues,
    required String? sourceLanguage,
    required String apiKey,
    required SubtitleTranslationStyle style,
    required bool keepTechTermsInEnglish,
    required bool Function() isCancelRequested,
    required Future<void> cancelSignal,
  }) async {
    final uri = Uri.parse(
      _joinUrl(geminiBaseUrl, '/models/gemini-2.5-flash:generateContent'),
    );
    final systemPrompt = buildTranslationSystemPrompt(
      style: style,
      keepTechTermsInEnglish: keepTechTermsInEnglish,
      sourceLanguage: sourceLanguage,
    );
    final userPayload = jsonEncode({'cues': payloadCues});

    final requestBody = jsonEncode({
      'systemInstruction': {
        'parts': [
          {'text': systemPrompt},
        ],
      },
      'contents': [
        {
          'role': 'user',
          'parts': [
            {'text': userPayload},
          ],
        },
      ],
      'generationConfig': {
        'temperature': 0.2,
        'responseMimeType': 'application/json',
        'responseSchema': {
          'type': 'OBJECT',
          'properties': {
            'cues': {
              'type': 'ARRAY',
              'items': {
                'type': 'OBJECT',
                'properties': {
                  'index': {'type': 'INTEGER'},
                  'text': {'type': 'STRING'},
                },
                'required': ['index', 'text'],
              },
            },
          },
          'required': ['cues'],
        },
      },
    });

    final response = await _sendPost(
      uri: uri,
      headers: {'Content-Type': 'application/json', 'x-goog-api-key': apiKey},
      bodyBytes: utf8.encode(requestBody),
      timeout: const Duration(seconds: 90),
      isCancelRequested: isCancelRequested,
      cancelSignal: cancelSignal,
    );

    _throwIfHttpError(
      response,
      serviceName: 'Gemini Translation',
      isCustomKey: true,
    );

    final decoded = _decodeJsonMap(response.body, 'Gemini');
    final candidates = decoded['candidates'];
    if (candidates is! List || candidates.isEmpty) {
      throw const ParseException('Gemini returned no translation candidates.');
    }
    final firstCandidate = candidates.first;
    final content = firstCandidate is Map ? firstCandidate['content'] : null;
    final parts = content is Map ? content['parts'] : null;
    final firstText =
        (parts is List && parts.isNotEmpty && parts.first is Map)
        ? parts.first['text']?.toString()
        : null;
    if (firstText == null || firstText.trim().isEmpty) {
      throw const ParseException('Gemini returned an empty translation payload.');
    }
    return _parseTranslatedCuesJson(firstText);
  }

  Future<Map<int, String>> _translateViaGroqChat({
    required List<Map<String, Object>> payloadCues,
    required String? sourceLanguage,
    required String apiKey,
    required SubtitleTranslationStyle style,
    required bool keepTechTermsInEnglish,
    required bool Function() isCancelRequested,
    required Future<void> cancelSignal,
  }) async {
    final uri = Uri.parse(_joinUrl(groqBaseUrl, '/chat/completions'));
    final systemPrompt = buildTranslationSystemPrompt(
      style: style,
      keepTechTermsInEnglish: keepTechTermsInEnglish,
      sourceLanguage: sourceLanguage,
    );

    final requestBody = jsonEncode({
      'model': 'llama-3.3-70b-versatile',
      'temperature': 0.2,
      'response_format': {'type': 'json_object'},
      'messages': [
        {'role': 'system', 'content': systemPrompt},
        {'role': 'user', 'content': jsonEncode({'cues': payloadCues})},
      ],
    });

    final response = await _sendPost(
      uri: uri,
      headers: {
        'Content-Type': 'application/json',
        'Authorization': 'Bearer $apiKey',
      },
      bodyBytes: utf8.encode(requestBody),
      timeout: const Duration(seconds: 90),
      isCancelRequested: isCancelRequested,
      cancelSignal: cancelSignal,
    );

    _throwIfHttpError(
      response,
      serviceName: 'Groq Translation',
      isCustomKey: true,
    );

    final decoded = _decodeJsonMap(response.body, 'Groq Chat');
    final choices = decoded['choices'];
    if (choices is! List || choices.isEmpty) {
      throw const ParseException('Groq returned no translation choices.');
    }
    final first = choices.first;
    final message = first is Map ? first['message'] : null;
    final contentText = message is Map ? message['content']?.toString() : null;
    if (contentText == null || contentText.trim().isEmpty) {
      throw const ParseException('Groq returned an empty translation payload.');
    }
    return _parseTranslatedCuesJson(contentText);
  }

  Future<Map<int, String>> _translateViaProxy({
    required List<Map<String, Object>> payloadCues,
    required String? sourceLanguage,
    required String proxyBaseUrl,
    required SubtitleTranslationStyle style,
    required bool keepTechTermsInEnglish,
    required bool Function() isCancelRequested,
    required Future<void> cancelSignal,
  }) async {
    final uri = Uri.parse(_joinUrl(proxyBaseUrl, '/v1/translate'));
    final requestBody = jsonEncode({
      'style': style == SubtitleTranslationStyle.egyptianArabic
          ? 'egyptian_arabic'
          : 'standard_arabic',
      'keep_tech_terms_in_english': keepTechTermsInEnglish,
      if (sourceLanguage != null && sourceLanguage.trim().isNotEmpty)
        'source_language': sourceLanguage.trim(),
      'cues': payloadCues,
    });

    final response = await _sendPost(
      uri: uri,
      headers: {'Content-Type': 'application/json'},
      bodyBytes: utf8.encode(requestBody),
      timeout: const Duration(seconds: 90),
      isCancelRequested: isCancelRequested,
      cancelSignal: cancelSignal,
    );

    _throwIfHttpError(
      response,
      serviceName: 'Free Translation Proxy',
      isCustomKey: false,
    );

    return _parseTranslatedCuesJson(response.body);
  }

  static String buildTranslationSystemPrompt({
    required SubtitleTranslationStyle style,
    required bool keepTechTermsInEnglish,
    String? sourceLanguage,
  }) {
    final dialectRule = style == SubtitleTranslationStyle.egyptianArabic
        ? 'Translate naturally into conversational Egyptian Arabic (العامية المصرية), concise and natural for spoken video subtitles.'
        : 'Translate cleanly into clear, natural Modern Standard Arabic (العربية الفصحى المعاصرة). Do NOT use regional slang.';
    final techRule = keepTechTermsInEnglish
        ? 'Keep software, programming, engineering, AI, and brand/product technical terms in English as-is (e.g., API, Flutter, Docker, Backend, Frontend, Framework, Git, Server, Database, Cloud, AI, LLM, UI/UX, Prompt) inside the Arabic sentences.'
        : 'Translate technical concepts into natural Arabic where standard terms exist.';
    final sourceNote =
        (sourceLanguage != null && sourceLanguage.trim().isNotEmpty)
        ? 'Source spoken language hint: $sourceLanguage. '
        : '';

    return '${sourceNote}You are a professional subtitle translator. '
        '$dialectRule '
        '$techRule '
        'If the source text is already Arabic, fix spelling/ASR mistakes cleanly into the requested Arabic style without adding extra commentary. '
        'Keep each cue concise for 1-2 subtitle lines. '
        'Return ONLY valid JSON matching {"cues": [{"index": <int>, "text": "<translated text>"}]} with the exact same index values.';
  }

  static Map<int, String> _parseTranslatedCuesJson(String rawText) {
    final cleaned = _stripMarkdownCodeFences(rawText);
    final decoded = _decodeJsonMap(cleaned, 'Translation JSON');
    final rawCues = decoded['cues'];
    if (rawCues is! List) {
      throw const ParseException(
        "Translation response JSON is missing 'cues' array.",
      );
    }
    final result = <int, String>{};
    for (final item in rawCues) {
      if (item is! Map) continue;
      final rawIdx = item['index'];
      final idx = rawIdx is int
          ? rawIdx
          : rawIdx is num
          ? rawIdx.toInt()
          : int.tryParse(rawIdx?.toString() ?? '');
      final text = item['text']?.toString().trim();
      if (idx != null && text != null && text.isNotEmpty) {
        result[idx] = text;
      }
    }
    return result;
  }

  static String _stripMarkdownCodeFences(String raw) {
    final trimmed = raw.trim();
    if (!trimmed.startsWith('```')) return trimmed;
    final lines = trimmed.split(RegExp(r'\r?\n'));
    if (lines.length >= 2 && lines.last.trim().startsWith('```')) {
      return lines.sublist(1, lines.length - 1).join('\n').trim();
    }
    return trimmed;
  }

  static Map<String, dynamic> _decodeJsonMap(String raw, String label) {
    final dynamic decoded;
    try {
      decoded = jsonDecode(raw);
    } catch (err) {
      throw ParseException('$label returned invalid JSON: $err');
    }
    if (decoded is! Map) {
      throw ParseException('$label JSON root is not an object.');
    }
    return Map<String, dynamic>.from(decoded);
  }

  Future<_HttpResponse> _sendPost({
    required Uri uri,
    required Map<String, String> headers,
    required List<int> bodyBytes,
    required Duration timeout,
    required bool Function() isCancelRequested,
    required Future<void> cancelSignal,
  }) async {
    if (isCancelRequested()) {
      throw const ProcessExecutionException('Stopped by user');
    }

    final client = httpClientFactory?.call() ?? HttpClient();
    client.connectionTimeout = const Duration(seconds: 25);

    var closed = false;
    void closeClient() {
      if (closed) return;
      closed = true;
      try {
        client.close(force: true);
      } catch (_) {}
    }

    unawaited(
      cancelSignal.then((_) {
        closeClient();
      }),
    );

    try {
      final request = await client.postUrl(uri).timeout(timeout);
      headers.forEach((key, value) {
        request.headers.set(key, value);
      });
      request.contentLength = bodyBytes.length;
      request.add(bodyBytes);

      final response = await request.close().timeout(timeout);
      final responseBytes = await response
          .fold<List<int>>(<int>[], (acc, chunk) => acc..addAll(chunk))
          .timeout(timeout);
      final responseBody = utf8.decode(responseBytes, allowMalformed: true);
      return _HttpResponse(statusCode: response.statusCode, body: responseBody);
    } on TimeoutException {
      if (isCancelRequested()) {
        throw const ProcessExecutionException('Stopped by user');
      }
      throw ProcessExecutionException(
        'Timed out communicating with ${uri.host}.',
      );
    } on SocketException catch (err) {
      if (isCancelRequested()) {
        throw const ProcessExecutionException('Stopped by user');
      }
      throw ProcessExecutionException(
        'Network error reaching ${uri.host}: ${err.message}',
      );
    } on HttpException catch (err) {
      if (isCancelRequested()) {
        throw const ProcessExecutionException('Stopped by user');
      }
      throw ProcessExecutionException(
        'HTTP error communicating with ${uri.host}: ${err.message}',
      );
    } finally {
      closeClient();
    }
  }

  static void _throwIfHttpError(
    _HttpResponse response, {
    required String serviceName,
    required bool isCustomKey,
  }) {
    if (response.statusCode >= 200 && response.statusCode < 300) return;

    final serverMsg = _extractServerErrorMessage(response.body);
    if (response.statusCode == 429) {
      final hint = isCustomKey
          ? 'Rate limit reached on your API key. Wait a minute and try again.'
          : 'Daily free quota reached. Try again later or add your own free API key in Settings.';
      throw ProcessExecutionException(
        '$serviceName quota limit (429): $hint',
        exitCode: 429,
      );
    }
    if (response.statusCode == 401 || response.statusCode == 403) {
      throw ProcessExecutionException(
        '$serviceName authentication failed (${response.statusCode}). '
        'Check your API key in Subtitle Settings.',
        exitCode: response.statusCode,
      );
    }
    if (response.statusCode == 413) {
      throw ProcessExecutionException(
        '$serviceName rejected the audio file because it exceeds the upload size limit (413).',
        exitCode: 413,
      );
    }
    throw ProcessExecutionException(
      '$serviceName request failed (${response.statusCode})'
      '${serverMsg == null ? '.' : ': $serverMsg'}',
      exitCode: response.statusCode,
    );
  }

  static String? _extractServerErrorMessage(String body) {
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map) {
        final err = decoded['error'];
        if (err is Map && err['message'] != null) {
          return err['message'].toString();
        }
        if (err != null) return err.toString();
        if (decoded['message'] != null) return decoded['message'].toString();
      }
    } catch (_) {}
    final trimmed = body.trim();
    return trimmed.isEmpty
        ? null
        : (trimmed.length > 240 ? trimmed.substring(0, 240) : trimmed);
  }

  static List<int> _buildMultipartBody({
    required String boundary,
    required List<MapEntry<String, String>> fields,
    required String fileFieldName,
    required String filename,
    required String fileContentType,
    required List<int> fileBytes,
  }) {
    final builder = BytesBuilder(copy: false);
    for (final field in fields) {
      builder.add(
        utf8.encode(
          '--$boundary\r\n'
          'Content-Disposition: form-data; name="${field.key}"\r\n\r\n'
          '${field.value}\r\n',
        ),
      );
    }
    final safeName = filename.replaceAll('"', '_');
    builder.add(
      utf8.encode(
        '--$boundary\r\n'
        'Content-Disposition: form-data; name="$fileFieldName"; filename="$safeName"\r\n'
        'Content-Type: $fileContentType\r\n\r\n',
      ),
    );
    builder.add(fileBytes);
    builder.add(utf8.encode('\r\n--$boundary--\r\n'));
    return builder.takeBytes();
  }

  static String _contentTypeForFilename(String filename) {
    final lower = filename.toLowerCase();
    if (lower.endsWith('.mp3')) return 'audio/mpeg';
    if (lower.endsWith('.wav')) return 'audio/wav';
    if (lower.endsWith('.m4a') || lower.endsWith('.mp4')) return 'audio/mp4';
    return 'application/octet-stream';
  }

  static String _joinUrl(String base, String path) {
    final cleanBase = base.trim().replaceAll(RegExp(r'/+$'), '');
    final cleanPath = path.startsWith('/') ? path : '/$path';
    return '$cleanBase$cleanPath';
  }
}

class _HttpResponse {
  final int statusCode;
  final String body;

  const _HttpResponse({required this.statusCode, required this.body});
}

/// [SubtitleTranslator] backed by [CloudSubtitleApiDataSource] and [SubtitleSettingsRepository].
class CloudSubtitleTranslator implements SubtitleTranslator {
  final SubtitleSettingsRepository settingsRepository;
  final CloudSubtitleApiDataSource apiDataSource;

  const CloudSubtitleTranslator({
    required this.settingsRepository,
    required this.apiDataSource,
  });

  @override
  Future<SubtitleTrack> translate(
    SubtitleTrack track, {
    required SubtitleTranslationStyle style,
    bool keepTechTermsInEnglish = true,
    bool Function()? isCancelRequested,
    Future<void>? cancelSignal,
    void Function(double? fraction, String message)? onProgress,
  }) async {
    if (style == SubtitleTranslationStyle.originalVoice || track.isEmpty) {
      return track;
    }
    final settings = await settingsRepository.load();
    return apiDataSource.translateTrack(
      track: track,
      settings: settings,
      style: style,
      keepTechTermsInEnglish: keepTechTermsInEnglish,
      isCancelRequested: isCancelRequested ?? () => false,
      cancelSignal: cancelSignal ?? Completer<void>().future,
      onProgress: onProgress,
    );
  }
}
