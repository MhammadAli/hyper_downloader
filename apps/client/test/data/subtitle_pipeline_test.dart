import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hyper_download_client/core/error/app_exception.dart';
import 'package:hyper_download_client/data/datasources/android/android_method_channel_datasource.dart';
import 'package:hyper_download_client/data/datasources/android/android_subtitle_post_processor.dart';
import 'package:hyper_download_client/data/datasources/cloud/cloud_subtitle_api_datasource.dart';
import 'package:hyper_download_client/data/datasources/local/json_subtitle_settings_local_datasource.dart';
import 'package:hyper_download_client/data/datasources/windows/windows_tool_paths.dart';
import 'package:hyper_download_client/data/parsers/whisper_json_parser.dart';
import 'package:hyper_download_client/data/repositories/subtitle_settings_repository_impl.dart';
import 'package:hyper_download_client/domain/entities/download_entities.dart';
import 'package:hyper_download_client/domain/entities/subtitle_entities.dart';
import 'package:hyper_download_client/domain/entities/subtitle_settings.dart';
import 'package:hyper_download_client/domain/services/ass_subtitle_renderer.dart';
import 'package:hyper_download_client/domain/services/subtitle_cue_chunker.dart';
import 'package:hyper_download_client/domain/services/subtitle_translator.dart';

void main() {
  group('WhisperJsonParser', () {
    test('parses offsets, language, and filters non-speech markers', () {
      final raw = jsonEncode({
        'result': {'language': 'en'},
        'transcription': [
          {
            'timestamps': {'from': '00:00:00,000', 'to': '00:00:01,500'},
            'offsets': {'from': 0, 'to': 1500},
            'text': ' [BLANK_AUDIO] ',
          },
          {
            'timestamps': {'from': '00:00:01,500', 'to': '00:00:04,250'},
            'offsets': {'from': 1500, 'to': 4250},
            'text': '  Hello   world  ',
          },
          {
            'timestamps': {'from': '00:00:04,500', 'to': '00:00:06,000'},
            'text': '(music)',
          },
          {
            'timestamps': {'from': '00:00:06,200', 'to': '00:00:08,750'},
            'text': 'Second line here',
          },
        ],
      });

      final track = WhisperJsonParser.parseJson(raw);
      expect(track.detectedLanguage, 'en');
      expect(track.cues, hasLength(2));
      expect(track.cues[0].index, 1);
      expect(track.cues[0].startMs, 1500);
      expect(track.cues[0].endMs, 4250);
      expect(track.cues[0].text, 'Hello world');
      expect(track.cues[1].index, 2);
      expect(track.cues[1].startMs, 6200);
      expect(track.cues[1].endMs, 8750);
      expect(track.cues[1].text, 'Second line here');
    });

    test('parses whisper-cli -pp and ffmpeg out_time_us progress lines', () {
      expect(
        WhisperJsonParser.parseProgressLine('whisper_print_progress_callback: progress =  45%'),
        closeTo(0.45, 0.0001),
      );
      expect(WhisperJsonParser.parseProgressLine('progress = 100%'), 1.0);
      expect(WhisperJsonParser.parseProgressLine('unrelated line'), isNull);

      expect(
        WhisperJsonParser.parseFfmpegOutTimeFraction('out_time_us=5000000', 10.0),
        closeTo(0.5, 0.0001),
      );
      expect(
        WhisperJsonParser.parseFfmpegOutTimeFraction('out_time_ms=12000000', 10.0),
        1.0,
      );
      expect(
        WhisperJsonParser.parseFfmpegOutTimeFraction('out_time_us=5000000', 0),
        isNull,
      );
    });
  });

  group('SubtitleTrack JSON round-trip & PassThroughSubtitleTranslator', () {
    test('round-trips SubtitleTrack JSON cleanly for future translation', () async {
      const track = SubtitleTrack(
        detectedLanguage: 'en',
        cues: [
          SubtitleCue(index: 1, startMs: 100, endMs: 1800, text: 'Welcome'),
          SubtitleCue(index: 2, startMs: 2000, endMs: 4100, text: 'مرحبا بالعالم'),
        ],
      );

      final roundTripped = SubtitleTrack.fromJson(
        jsonDecode(jsonEncode(track.toJson())) as Map<String, dynamic>,
      );
      expect(roundTripped, track);

      const translator = PassThroughSubtitleTranslator();
      final passthrough = await translator.translate(
        track,
        style: SubtitleTranslationStyle.standardArabic,
      );
      expect(passthrough, track);
    });
  });

  group('AssSubtitleRenderer', () {
    const renderer = AssSubtitleRenderer();

    test('renders scaled landscape ASS script with word wrapping and escaping', () {
      const track = SubtitleTrack(
        detectedLanguage: 'en',
        cues: [
          SubtitleCue(
            index: 1,
            startMs: 500,
            endMs: 3750,
            text: r'Testing {braces} and \slash with a very long sentence that wraps onto two lines cleanly',
          ),
        ],
      );

      final ass = renderer.render(track, videoWidth: 1920, videoHeight: 1080);
      expect(ass, contains('PlayResX: 1920'));
      expect(ass, contains('PlayResY: 1080'));
      expect(ass, contains('Style: Default,Segoe UI,'));
      expect(ass, contains(r'Dialogue: 0,0:00:00.50,0:00:03.75,Default,,0,0,0,,'));
      expect(ass, contains(r'\{braces\}'));
      expect(ass, contains(r'\\slash'));
      expect(ass, contains(r'\N'));
      expect(ass, isNot(contains('\u202B')));
    });

    test('renders portrait 9:16 ASS script with Arabic text, RTL markers, and custom font', () {
      const track = SubtitleTrack(
        detectedLanguage: 'ar',
        cues: [
          SubtitleCue(
            index: 1,
            startMs: 0,
            endMs: 2100,
            text: 'مرحبا بكم في هذا الفيديو القصير على الهاتف!',
          ),
        ],
      );

      final ass = renderer.render(
        track,
        videoWidth: 1080,
        videoHeight: 1920,
        fontName: 'sans-serif',
      );
      expect(ass, contains('PlayResX: 1080'));
      expect(ass, contains('PlayResY: 1920'));
      expect(ass, contains('Style: Default,sans-serif,'));
      expect(ass, contains('مرحبا بكم'));
      expect(ass, contains('\u202B'));
      expect(ass, contains('\u202C'));
      expect(ass, contains(r'\N'));
    });
  });

  group('WindowsToolPaths.resolveSubtitleToolsFrom', () {
    test('resolves prototype whisper-cli, model, and optional VAD', () async {
      final tempRoot = await Directory.systemTemp.createTemp('hyperdl_sub_paths_');
      addTearDown(() => tempRoot.delete(recursive: true));

      final sep = Platform.pathSeparator;
      final protoDir = Directory('${tempRoot.path}${sep}tools${sep}windows_media_prototype');
      final binDir = Directory('${protoDir.path}${sep}bin');
      final modelsDir = Directory('${protoDir.path}${sep}models');
      await binDir.create(recursive: true);
      await modelsDir.create(recursive: true);

      final ffmpegName = Platform.isWindows ? 'ffmpeg.exe' : 'ffmpeg';
      final ffprobeName = Platform.isWindows ? 'ffprobe.exe' : 'ffprobe';
      final whisperName = Platform.isWindows ? 'whisper-cli.exe' : 'whisper-cli';

      final ffmpegFile = File('${binDir.path}$sep$ffmpegName')..writeAsStringSync('stub');
      final ffprobeFile = File('${binDir.path}$sep$ffprobeName')..writeAsStringSync('stub');
      final whisperFile = File('${binDir.path}$sep$whisperName')..writeAsStringSync('stub');
      final modelFile = File('${modelsDir.path}${sep}ggml-large-v3-turbo-q5_0.bin')..writeAsStringSync('stub');
      final vadFile = File('${modelsDir.path}${sep}ggml-silero-v6.2.0.bin')..writeAsStringSync('stub');

      final resolved = WindowsToolPaths.resolveSubtitleToolsFrom([tempRoot], const {});
      expect(resolved.ffmpegExe, ffmpegFile.path);
      expect(resolved.ffprobeExe, ffprobeFile.path);
      expect(resolved.whisperCliExe, whisperFile.path);
      expect(resolved.whisperModelPath, modelFile.path);
      expect(resolved.vadModelPath, vadFile.path);
    });

    test('throws ToolUnavailableException when whisper-cli or model is missing', () async {
      final tempRoot = await Directory.systemTemp.createTemp('hyperdl_sub_missing_');
      addTearDown(() => tempRoot.delete(recursive: true));

      final sep = Platform.pathSeparator;
      final binDir = Directory('${tempRoot.path}${sep}tools${sep}windows_media_prototype${sep}bin');
      await binDir.create(recursive: true);
      final ffmpegName = Platform.isWindows ? 'ffmpeg.exe' : 'ffmpeg';
      File('${binDir.path}$sep$ffmpegName').writeAsStringSync('stub');

      expect(
        () => WindowsToolPaths.resolveSubtitleToolsFrom([tempRoot], const {}),
        throwsA(isA<ToolUnavailableException>()),
      );
    });
  });

  group('Whisper -ojf tokens, Groq verbose_json, and SubtitleCueChunker', () {
    test('parses -ojf tokens and handles UTF-8 replacement char fallback', () {
      final raw = jsonEncode({
        'result': {'language': 'en'},
        'transcription': [
          {
            'offsets': {'from': 0, 'to': 2400},
            'text': ' Hello world, testing.',
            'tokens': [
              {
                'text': '[_BEG_]',
                'offsets': {'from': 0, 'to': 0},
              },
              {
                'text': ' Hello',
                'offsets': {'from': 100, 'to': 450},
              },
              {
                'text': ' world',
                'offsets': {'from': 500, 'to': 900},
              },
              {
                'text': ',',
                'offsets': {'from': 900, 'to': 920},
              },
              {
                'text': ' test',
                'offsets': {'from': 1100, 'to': 1500},
              },
              {
                'text': 'ing',
                'offsets': {'from': 1500, 'to': 1850},
              },
              {
                'text': '.',
                'offsets': {'from': 1850, 'to': 1900},
              },
              {
                'text': '[_TT_100]',
                'offsets': {'from': 1900, 'to': 1900},
              },
            ],
          },
          {
            'offsets': {'from': 2500, 'to': 4500},
            'text': 'مرحبا بكم',
            'tokens': [
              {
                'text': ' \uFFFD',
                'offsets': {'from': 2500, 'to': 3000},
              },
            ],
          },
        ],
      });

      final track = WhisperJsonParser.parseJson(raw);
      expect(track.cues, hasLength(2));
      expect(
        track.cues[0].words.map((w) => w.text).toList(),
        ['Hello', 'world,', 'testing.'],
      );
      expect(track.cues[0].words[2].startMs, 1100);
      expect(track.cues[0].words[2].endMs, 1900);
      expect(track.cues[1].words, isEmpty);
    });

    test('parses Groq verbose_json segments and word timestamps', () {
      final raw = jsonEncode({
        'language': 'arabic',
        'duration': 5.2,
        'words': [
          {'word': 'هون', 'start': 0.1, 'end': 0.4},
          {'word': 'على', 'start': 0.45, 'end': 0.7},
          {'word': 'نفسك.', 'start': 0.75, 'end': 1.2},
        ],
        'segments': [
          {'start': 0.1, 'end': 1.2, 'text': 'هون على نفسك.'},
        ],
      });

      final track = WhisperJsonParser.parseGroqVerboseJson(raw);
      expect(track.detectedLanguage, 'arabic');
      expect(track.cues, hasLength(1));
      expect(track.cues.first.startMs, 100);
      expect(track.cues.first.endMs, 1200);
      expect(track.cues.first.words, hasLength(3));
    });

    test('chunks long 11-sentence Arabic wall into strict <= 2 line cues', () {
      const longArabic =
          'هون على نفسك. والله تعالى اقول لك بس. عايز اقول لك هون على نفسك. '
          'مفيش حاجة في الدنيا تستاهل ان انت تزعل. وان انت تيأس. '
          'وان انت تفقد الشغف. وان انت تبيع الدنيا والآخرة علشان ولا حاجة. '
          'كل حاجة رايحة. سبحان الله. هون على نفسك علشان مفيش حد هيهون عليك. '
          'انت اللي لازم تخرج نفسك من اي حاجة انت فيها.';
      const track = SubtitleTrack(
        detectedLanguage: 'ar',
        cues: [
          SubtitleCue(
            index: 1,
            startMs: 0,
            endMs: 22000,
            text: longArabic,
          ),
        ],
      );

      const chunker = SubtitleCueChunker();
      final landscape = chunker.chunkForDisplay(track, isPortrait: false);
      expect(landscape.cues.length, greaterThanOrEqualTo(5));
      for (var i = 0; i < landscape.cues.length; i++) {
        final cue = landscape.cues[i];
        expect(cue.index, i + 1);
        expect(cue.endMs, greaterThan(cue.startMs));
        if (i > 0) {
          expect(cue.startMs, greaterThanOrEqualTo(landscape.cues[i - 1].endMs));
        }
        final lines = SubtitleCueChunker.wrapLines(cue.text, maxCharsPerLine: 38);
        expect(lines.length, lessThanOrEqualTo(2));
      }
      expect(landscape.cues.last.endMs, 22000);

      final portrait = chunker.chunkForDisplay(track, isPortrait: true);
      for (final cue in portrait.cues) {
        final lines = SubtitleCueChunker.wrapLines(cue.text, maxCharsPerLine: 24);
        expect(lines.length, lessThanOrEqualTo(2));
      }
    });

    test('chunks using word-level timestamps cleanly across punctuation', () {
      const track = SubtitleTrack(
        detectedLanguage: 'en',
        cues: [
          SubtitleCue(
            index: 1,
            startMs: 0,
            endMs: 9000,
            text:
                'Welcome to this Flutter tutorial where we build a clean API client. '
                'Next we add Arabic subtitle rendering with FFmpeg.',
            words: [
              SubtitleWord(startMs: 100, endMs: 400, text: 'Welcome'),
              SubtitleWord(startMs: 420, endMs: 550, text: 'to'),
              SubtitleWord(startMs: 560, endMs: 700, text: 'this'),
              SubtitleWord(startMs: 720, endMs: 1100, text: 'Flutter'),
              SubtitleWord(startMs: 1120, endMs: 1600, text: 'tutorial'),
              SubtitleWord(startMs: 1620, endMs: 1900, text: 'where'),
              SubtitleWord(startMs: 1920, endMs: 2100, text: 'we'),
              SubtitleWord(startMs: 2120, endMs: 2400, text: 'build'),
              SubtitleWord(startMs: 2420, endMs: 2500, text: 'a'),
              SubtitleWord(startMs: 2520, endMs: 2900, text: 'clean'),
              SubtitleWord(startMs: 2920, endMs: 3250, text: 'API'),
              SubtitleWord(startMs: 3260, endMs: 3800, text: 'client.'),
              SubtitleWord(startMs: 4300, endMs: 4650, text: 'Next'),
              SubtitleWord(startMs: 4680, endMs: 4850, text: 'we'),
              SubtitleWord(startMs: 4880, endMs: 5100, text: 'add'),
              SubtitleWord(startMs: 5120, endMs: 5550, text: 'Arabic'),
              SubtitleWord(startMs: 5580, endMs: 6100, text: 'subtitle'),
              SubtitleWord(startMs: 6120, endMs: 6750, text: 'rendering'),
              SubtitleWord(startMs: 6780, endMs: 7050, text: 'with'),
              SubtitleWord(startMs: 7080, endMs: 7800, text: 'FFmpeg.'),
            ],
          ),
        ],
      );

      final chunked = const SubtitleCueChunker().chunkForDisplay(
        track,
        isPortrait: false,
      );
      expect(chunked.cues.length, greaterThanOrEqualTo(2));
      for (final cue in chunked.cues) {
        final lines = SubtitleCueChunker.wrapLines(cue.text, maxCharsPerLine: 38);
        expect(lines.length, lessThanOrEqualTo(2));
      }
      expect(chunked.cues.first.text, contains('Welcome to this Flutter'));
      expect(chunked.cues.last.text, contains('FFmpeg.'));
    });
  });

  group('JsonSubtitleSettingsLocalDataSource & CloudSubtitleApiDataSource', () {
    test('saves and loads SubtitleSettings atomically', () async {
      final dir = await Directory.systemTemp.createTemp('hyperdl_sub_settings_');
      addTearDown(() => dir.delete(recursive: true));

      final ds = JsonSubtitleSettingsLocalDataSource(directoryOverride: dir);
      final repo = SubtitleSettingsRepositoryImpl(ds);
      const settings = SubtitleSettings(
        enginePreference: SubtitleEnginePreference.cloud,
        freeProxyBaseUrl: 'https://proxy.example.workers.dev',
        useCustomApiKeys: true,
        customGroqApiKey: 'gsk_test_123',
        customGeminiApiKey: 'AIza_test_456',
      );
      await repo.save(settings);
      final loaded = await repo.load();
      expect(loaded, settings);
    });

    test('transcribes via Groq multipart and translates via Gemini/Groq loopback server', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      var return429 = false;
      String? lastAuthHeader;
      String? lastGeminiKeyHeader;
      String? lastPromptBody;
      Map<String, dynamic>? lastGroqChatBody;

      server.listen((req) async {
        final bodyBytes = await req.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
        final bodyStr = utf8.decode(bodyBytes, allowMalformed: true);
        if (return429) {
          req.response.statusCode = 429;
          req.response.write(jsonEncode({
            'error': {'message': 'Rate limit'},
          }));
          await req.response.close();
          return;
        }

        if (req.uri.path == '/audio/transcriptions') {
          lastAuthHeader = req.headers.value('authorization');
          expect(bodyStr, contains('whisper-large-v3'));
          req.response.statusCode = 200;
          req.response.write(jsonEncode({
            'language': 'en',
            'words': [
              {'word': 'Build', 'start': 0.1, 'end': 0.5},
              {'word': 'an', 'start': 0.55, 'end': 0.7},
              {'word': 'API', 'start': 0.75, 'end': 1.2},
            ],
            'segments': [
              {'start': 0.1, 'end': 1.2, 'text': 'Build an API'},
            ],
          }));
          await req.response.close();
          return;
        }

        if (req.uri.path == '/models/gemini-3.5-flash-lite:generateContent') {
          lastGeminiKeyHeader = req.headers.value('x-goog-api-key');
          lastPromptBody = bodyStr;
          final parsedReq = jsonDecode(bodyStr) as Map<String, dynamic>;
          final genConfig =
              parsedReq['generationConfig'] as Map<String, dynamic>;
          expect(genConfig.containsKey('temperature'), isFalse);
          req.response.statusCode = 200;
          req.response.write(jsonEncode({
            'candidates': [
              {
                'content': {
                  'parts': [
                    {'thought': true, 'text': 'Translating into MSA...'},
                    {
                      'text': jsonEncode({
                        'cues': [
                          {'index': 1, 'text': 'ابنِ واجهة API'},
                        ],
                      }),
                    },
                  ],
                },
              },
            ],
          }));
          await req.response.close();
          return;
        }

        if (req.uri.path == '/chat/completions') {
          lastGroqChatBody = jsonDecode(bodyStr) as Map<String, dynamic>;
          req.response.statusCode = 200;
          req.response.write(jsonEncode({
            'choices': [
              {
                'message': {
                  'content': jsonEncode({
                    'cues': [
                      {'index': 1, 'text': 'اعمل API نظيف'},
                    ],
                  }),
                },
              },
            ],
          }));
          await req.response.close();
          return;
        }

        req.response.statusCode = 404;
        await req.response.close();
      });

      final tempDir = await Directory.systemTemp.createTemp('hyperdl_cloud_test_');
      addTearDown(() => tempDir.delete(recursive: true));
      final audioFile = File('${tempDir.path}${Platform.pathSeparator}sample.mp3')
        ..writeAsBytesSync(const [1, 2, 3, 4]);

      final baseUrl = 'http://127.0.0.1:${server.port}';
      final api = CloudSubtitleApiDataSource(
        groqBaseUrl: baseUrl,
        geminiBaseUrl: baseUrl,
      );

      const settingsWithGemini = SubtitleSettings(
        enginePreference: SubtitleEnginePreference.cloud,
        useCustomApiKeys: true,
        customGroqApiKey: 'gsk_demo',
        customGeminiApiKey: 'AIza_demo',
      );

      final track = await api.transcribeAudio(
        audioFile: audioFile,
        settings: settingsWithGemini,
        durationSeconds: 30,
        sourceLanguageHint: 'en',
        isCancelRequested: () => false,
        cancelSignal: Completer<void>().future,
      );
      expect(lastAuthHeader, 'Bearer gsk_demo');
      expect(track.cues, hasLength(1));
      expect(track.cues.first.text, 'Build an API');

      final translatedMsa = await api.translateTrack(
        track: track,
        settings: settingsWithGemini,
        style: SubtitleTranslationStyle.standardArabic,
        keepTechTermsInEnglish: true,
        isCancelRequested: () => false,
        cancelSignal: Completer<void>().future,
      );
      expect(lastGeminiKeyHeader, 'AIza_demo');
      expect(lastPromptBody, contains('Modern Standard Arabic'));
      expect(translatedMsa.cues.first.text, 'ابنِ واجهة API');
      expect(translatedMsa.cues.first.startMs, 100);
      expect(translatedMsa.cues.first.endMs, 1200);

      // Groq fallback when Gemini key is absent.
      final settingsGroqOnly = settingsWithGemini.copyWith(customGeminiApiKey: '');
      final translatedGroq = await api.translateTrack(
        track: track,
        settings: settingsGroqOnly,
        style: SubtitleTranslationStyle.standardArabic,
        keepTechTermsInEnglish: true,
        isCancelRequested: () => false,
        cancelSignal: Completer<void>().future,
      );
      expect(translatedGroq.cues.first.text, 'اعمل API نظيف');
      expect(lastGroqChatBody?['model'], 'openai/gpt-oss-120b');
      expect(lastGroqChatBody?['max_completion_tokens'], 2500);
      expect(lastGroqChatBody?['reasoning_effort'], 'low');
      expect(lastGroqChatBody?['include_reasoning'], isFalse);
      expect(lastGroqChatBody?.containsKey('reasoning_format'), isFalse);
      final respFormat = lastGroqChatBody?['response_format'] as Map?;
      expect(respFormat?['type'], 'json_schema');
      expect((respFormat?['json_schema'] as Map?)?['strict'], isTrue);

      // Graceful 429 handling.
      return429 = true;
      await expectLater(
        () => api.transcribeAudio(
          audioFile: audioFile,
          settings: settingsWithGemini,
          durationSeconds: 30,
          isCancelRequested: () => false,
          cancelSignal: Completer<void>().future,
        ),
        throwsA(isA<ProcessExecutionException>()),
      );
    });

    test(
      'retries Groq 400 json_validate_failed without schema and splits failing batches',
      () async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));

        final recordedRequests = <Map<String, dynamic>>[];

        server.listen((req) async {
          final bodyBytes = await req.fold<List<int>>(
            <int>[],
            (a, b) => a..addAll(b),
          );
          final bodyStr = utf8.decode(bodyBytes, allowMalformed: true);
          if (req.uri.path != '/chat/completions') {
            req.response.statusCode = 404;
            await req.response.close();
            return;
          }

          final bodyJson = jsonDecode(bodyStr) as Map<String, dynamic>;
          recordedRequests.add(bodyJson);

          final messages = bodyJson['messages'] as List;
          final userPayload =
              jsonDecode((messages.last as Map)['content'] as String)
                  as Map<String, dynamic>;
          final cues = (userPayload['cues'] as List)
              .cast<Map<String, dynamic>>();

          // Case A (single cue): first schema attempt returns 400 json_validate_failed;
          // retry without response_format returns JSON wrapped in prose/fences.
          if (cues.length == 1 && bodyJson.containsKey('response_format')) {
            req.response.statusCode = 400;
            req.response.write(
              jsonEncode({
                'error': {
                  'code': 'json_validate_failed',
                  'message':
                      "Failed to generate JSON. Please adjust your prompt. See 'failed_generation' for more details.",
                },
              }),
            );
            await req.response.close();
            return;
          }

          if (cues.length == 1) {
            req.response.statusCode = 200;
            req.response.write(
              jsonEncode({
                'choices': [
                  {
                    'message': {
                      'content':
                          'Here is the JSON:\n```json\n${jsonEncode({
                            'cues': [
                              {'index': cues.first['index'], 'text': 'تمت الترجمة بنجاح'},
                            ],
                          })}\n```',
                    },
                  },
                ],
              }),
            );
            await req.response.close();
            return;
          }

          // Case B (10-cue batch): reject >5 cues with malformed JSON to trigger 5+5 split.
          if (cues.length > 5) {
            req.response.statusCode = 200;
            req.response.write(
              jsonEncode({
                'choices': [
                  {
                    'message': {'content': '{"cues": [{"index": 1'},
                  },
                ],
              }),
            );
            await req.response.close();
            return;
          }

          req.response.statusCode = 200;
          req.response.write(
            jsonEncode({
              'choices': [
                {
                  'message': {
                    'content': jsonEncode({
                      'cues': [
                        for (final cue in cues)
                          {'index': cue['index'], 'text': 'ترجمة ${cue['index']}'},
                      ],
                    }),
                  },
                },
              ],
            }),
          );
          await req.response.close();
        });

        final baseUrl = 'http://127.0.0.1:${server.port}';
        final api = CloudSubtitleApiDataSource(groqBaseUrl: baseUrl);
        const settings = SubtitleSettings(
          enginePreference: SubtitleEnginePreference.cloud,
          useCustomApiKeys: true,
          customGroqApiKey: 'gsk_demo',
        );

        // Verify Case A: 400 json_validate_failed -> retry without response_format -> extracted JSON.
        const singleCueTrack = SubtitleTrack(
          detectedLanguage: 'en',
          cues: [SubtitleCue(index: 1, startMs: 0, endMs: 1000, text: 'Hello')],
        );
        final caseAResult = await api.translateTrack(
          track: singleCueTrack,
          settings: settings,
          style: SubtitleTranslationStyle.standardArabic,
          isCancelRequested: () => false,
          cancelSignal: Completer<void>().future,
        );
        expect(caseAResult.cues.single.text, 'تمت الترجمة بنجاح');
        expect(recordedRequests, hasLength(2));
        expect(recordedRequests[0].containsKey('response_format'), isTrue);
        expect(recordedRequests[1].containsKey('response_format'), isFalse);

        // Verify Case B: 10 cues fail JSON parsing -> auto-splits into 5 + 5.
        recordedRequests.clear();
        final tenCueTrack = SubtitleTrack(
          detectedLanguage: 'en',
          cues: [
            for (var i = 1; i <= 10; i++)
              SubtitleCue(
                index: i,
                startMs: (i - 1) * 1000,
                endMs: i * 1000,
                text: 'Line $i',
              ),
          ],
        );
        final caseBResult = await api.translateTrack(
          track: tenCueTrack,
          settings: settings,
          style: SubtitleTranslationStyle.standardArabic,
          isCancelRequested: () => false,
          cancelSignal: Completer<void>().future,
        );
        expect(caseBResult.cues, hasLength(10));
        for (var i = 0; i < 10; i++) {
          expect(caseBResult.cues[i].text, 'ترجمة ${i + 1}');
        }
        expect(recordedRequests, hasLength(3));
      },
    );

    test(
      'waits and retries per-minute 429 rate limits but fails fast on daily quota',
      () async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));

        var mode = 'tpm_then_ok';
        var tpmAttemptCount = 0;

        server.listen((req) async {
          await req.drain<void>();
          if (req.uri.path != '/chat/completions') {
            req.response.statusCode = 404;
            await req.response.close();
            return;
          }

          if (mode == 'tpm_then_ok') {
            tpmAttemptCount++;
            if (tpmAttemptCount == 1) {
              req.response.statusCode = 429;
              req.response.headers.set('Retry-After', '7');
              req.response.write(
                jsonEncode({
                  'error': {
                    'message':
                        'Rate limit reached for model `openai/gpt-oss-120b` on tokens per minute (TPM): Limit 8000, Used 7500, Requested 1200. Please try again in 7s.',
                  },
                }),
              );
              await req.response.close();
              return;
            }

            req.response.statusCode = 200;
            req.response.write(
              jsonEncode({
                'choices': [
                  {
                    'message': {
                      'content': jsonEncode({
                        'cues': [
                          {'index': 1, 'text': 'أهلاً بكم'},
                        ],
                      }),
                    },
                  },
                ],
              }),
            );
            await req.response.close();
            return;
          }

          req.response.statusCode = 429;
          req.response.write(
            jsonEncode({
              'error': {
                'message':
                    'Rate limit reached for model `openai/gpt-oss-120b` on tokens per day (TPD): Limit 200000, Used 200000.',
              },
            }),
          );
          await req.response.close();
        });

        final waitedDurations = <Duration>[];
        final progressMessages = <String>[];
        final baseUrl = 'http://127.0.0.1:${server.port}';
        final api = CloudSubtitleApiDataSource(
          groqBaseUrl: baseUrl,
          delayHandler: (duration, _) async {
            waitedDurations.add(duration);
          },
        );
        const settings = SubtitleSettings(
          enginePreference: SubtitleEnginePreference.cloud,
          useCustomApiKeys: true,
          customGroqApiKey: 'gsk_demo',
        );
        const track = SubtitleTrack(
          detectedLanguage: 'en',
          cues: [SubtitleCue(index: 1, startMs: 0, endMs: 1000, text: 'Welcome')],
        );

        // Case A: Per-minute TPM 429 with Retry-After: 7 -> waits 8s, notifies UI, retries cleanly.
        final translated = await api.translateTrack(
          track: track,
          settings: settings,
          style: SubtitleTranslationStyle.standardArabic,
          isCancelRequested: () => false,
          cancelSignal: Completer<void>().future,
          onProgress: (_, message) => progressMessages.add(message),
        );
        expect(translated.cues.single.text, 'أهلاً بكم');
        expect(waitedDurations, <Duration>[const Duration(seconds: 8)]);
        expect(
          progressMessages.any((m) => m.contains('waiting 8s')),
          isTrue,
        );

        // Case B: Daily TPD 429 -> fails fast with zero waits.
        mode = 'tpd';
        waitedDurations.clear();
        await expectLater(
          () => api.translateTrack(
            track: track,
            settings: settings,
            style: SubtitleTranslationStyle.standardArabic,
            isCancelRequested: () => false,
            cancelSignal: Completer<void>().future,
          ),
          throwsA(
            isA<ProcessExecutionException>().having(
              (e) => e.message,
              'message',
              contains('Daily free token quota reached'),
            ),
          ),
        );
        expect(waitedDurations, isEmpty);
      },
    );

    test(
      'hydrates built-in default keys without persisting them and lets user keys replace defaults',
      () async {
        final tempDir = await Directory.systemTemp.createTemp(
          'hyperdl_default_keys_',
        );
        addTearDown(() => tempDir.delete(recursive: true));

        final ds = JsonSubtitleSettingsLocalDataSource(
          directoryOverride: tempDir,
          defaultGroqApiKey: 'gsk_builtin_default',
          defaultGeminiApiKey: 'AQ.builtin_default',
        );
        final repo = SubtitleSettingsRepositoryImpl(ds);

        // Initial load provides built-in default keys and removes 15-min proxy cap.
        final initial = await repo.load();
        expect(initial.hasBuiltInDefaultKeys, isTrue);
        expect(initial.hasCloudTranscriptionConfig, isTrue);
        expect(initial.hasCloudTranslationConfig, isTrue);
        expect(initial.isDurationRestricted, isFalse);
        expect(initial.effectiveGroqApiKey, 'gsk_builtin_default');
        expect(initial.effectiveGeminiApiKey, 'AQ.builtin_default');

        // Saving user settings never writes built-in defaults into subtitle_settings.json.
        await repo.save(
          initial.copyWith(
            useCustomApiKeys: true,
            customGroqApiKey: 'gsk_user_override',
            customGeminiApiKey: 'AQ.user_override',
          ),
        );
        final savedJson = File(
          '${tempDir.path}${Platform.pathSeparator}${JsonSubtitleSettingsLocalDataSource.settingsFilename}',
        ).readAsStringSync();
        expect(savedJson, isNot(contains('gsk_builtin_default')));
        expect(savedJson, isNot(contains('AQ.builtin_default')));

        final reloadedWithCustom = await repo.load();
        expect(reloadedWithCustom.defaultGroqApiKey, 'gsk_builtin_default');
        expect(reloadedWithCustom.defaultGeminiApiKey, 'AQ.builtin_default');
        expect(reloadedWithCustom.effectiveGroqApiKey, 'gsk_user_override');
        expect(reloadedWithCustom.effectiveGeminiApiKey, 'AQ.user_override');

        // Verify HTTP requests route default vs user keys (and Groq-only override).
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));

        final seenGroqAuths = <String?>[];
        final seenGeminiKeys = <String?>[];
        final seenChatAuths = <String?>[];

        server.listen((req) async {
          await req.drain<void>();
          if (req.uri.path == '/audio/transcriptions') {
            seenGroqAuths.add(req.headers.value('authorization'));
            req.response.statusCode = 200;
            req.response.write(
              jsonEncode({
                'language': 'en',
                'segments': [
                  {'start': 0.0, 'end': 1.0, 'text': 'Hello API'},
                ],
              }),
            );
            await req.response.close();
            return;
          }
          if (req.uri.path == '/models/gemini-3.5-flash-lite:generateContent') {
            seenGeminiKeys.add(req.headers.value('x-goog-api-key'));
            req.response.statusCode = 200;
            req.response.write(
              jsonEncode({
                'candidates': [
                  {
                    'content': {
                      'parts': [
                        {
                          'text': jsonEncode({
                            'cues': [
                              {'index': 1, 'text': 'مرحباً API'},
                            ],
                          }),
                        },
                      ],
                    },
                  },
                ],
              }),
            );
            await req.response.close();
            return;
          }
          if (req.uri.path == '/chat/completions') {
            seenChatAuths.add(req.headers.value('authorization'));
            req.response.statusCode = 200;
            req.response.write(
              jsonEncode({
                'choices': [
                  {
                    'message': {
                      'content': jsonEncode({
                        'cues': [
                          {'index': 1, 'text': 'مرحباً عبر Groq'},
                        ],
                      }),
                    },
                  },
                ],
              }),
            );
            await req.response.close();
            return;
          }
          req.response.statusCode = 404;
          await req.response.close();
        });

        final audioFile = File('${tempDir.path}${Platform.pathSeparator}a.m4a')
          ..writeAsBytesSync(const [1, 2, 3, 4]);
        final baseUrl = 'http://127.0.0.1:${server.port}';
        final api = CloudSubtitleApiDataSource(
          groqBaseUrl: baseUrl,
          geminiBaseUrl: baseUrl,
        );

        // 1) Default built-in keys active.
        final defaultTrack = await api.transcribeAudio(
          audioFile: audioFile,
          settings: initial,
          durationSeconds: 30,
          isCancelRequested: () => false,
          cancelSignal: Completer<void>().future,
        );
        await api.translateTrack(
          track: defaultTrack,
          settings: initial,
          style: SubtitleTranslationStyle.standardArabic,
          isCancelRequested: () => false,
          cancelSignal: Completer<void>().future,
        );
        expect(seenGroqAuths.last, 'Bearer gsk_builtin_default');
        expect(seenGeminiKeys.last, 'AQ.builtin_default');

        // 2) User custom keys replace built-in defaults.
        await api.transcribeAudio(
          audioFile: audioFile,
          settings: reloadedWithCustom,
          durationSeconds: 30,
          isCancelRequested: () => false,
          cancelSignal: Completer<void>().future,
        );
        await api.translateTrack(
          track: defaultTrack,
          settings: reloadedWithCustom,
          style: SubtitleTranslationStyle.standardArabic,
          isCancelRequested: () => false,
          cancelSignal: Completer<void>().future,
        );
        expect(seenGroqAuths.last, 'Bearer gsk_user_override');
        expect(seenGeminiKeys.last, 'AQ.user_override');

        // 3) User custom Groq key only -> uses user's Groq for translation, not built-in Gemini.
        final groqOnlyCustom = reloadedWithCustom.copyWith(
          customGeminiApiKey: '',
        );
        final groqTranslated = await api.translateTrack(
          track: defaultTrack,
          settings: groqOnlyCustom,
          style: SubtitleTranslationStyle.standardArabic,
          isCancelRequested: () => false,
          cancelSignal: Completer<void>().future,
        );
        expect(groqTranslated.cues.single.text, 'مرحباً عبر Groq');
        expect(seenChatAuths.last, 'Bearer gsk_user_override');
        expect(seenGeminiKeys, hasLength(2));

        // 4) Disabling Use My Own Keys restores built-in defaults.
        final restored = reloadedWithCustom.copyWith(useCustomApiKeys: false);
        await api.transcribeAudio(
          audioFile: audioFile,
          settings: restored,
          durationSeconds: 30,
          isCancelRequested: () => false,
          cancelSignal: Completer<void>().future,
        );
        expect(seenGroqAuths.last, 'Bearer gsk_builtin_default');
      },
    );
  });

  group('AndroidSubtitlePostProcessor', () {
    test('validates missing cloud config and executes probe -> transcribe -> translate -> burn', () async {
      final tempDir = await Directory.systemTemp.createTemp('hyperdl_android_sub_');
      addTearDown(() => tempDir.delete(recursive: true));

      final sep = Platform.pathSeparator;
      final stagedVideo = File('${tempDir.path}${sep}video.mp4')
        ..writeAsBytesSync(const [1, 2, 3]);
      final extractedAudio = File('${tempDir.path}${sep}subtitle_audio.m4a');

      final settingsDs = JsonSubtitleSettingsLocalDataSource(
        directoryOverride: tempDir,
      );
      final settingsRepo = SubtitleSettingsRepositoryImpl(settingsDs);

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        await req.drain<void>();
        if (req.uri.path == '/audio/transcriptions') {
          req.response.statusCode = 200;
          req.response.write(jsonEncode({
            'language': 'en',
            'words': [
              {'word': 'Hello', 'start': 0.1, 'end': 0.4},
              {'word': 'Flutter', 'start': 0.45, 'end': 0.9},
            ],
            'segments': [
              {'start': 0.1, 'end': 0.9, 'text': 'Hello Flutter'},
            ],
          }));
          await req.response.close();
          return;
        }
        if (req.uri.path == '/models/gemini-3.5-flash-lite:generateContent') {
          req.response.statusCode = 200;
          req.response.write(jsonEncode({
            'candidates': [
              {
                'content': {
                  'parts': [
                    {
                      'text': jsonEncode({
                        'cues': [
                          {'index': 1, 'text': 'مرحباً بكم في Flutter'},
                        ],
                      }),
                    },
                  ],
                },
              },
            ],
          }));
          await req.response.close();
          return;
        }
        req.response.statusCode = 404;
        await req.response.close();
      });

      final fakeAndroidDs = _StubAndroidSubtitleDataSource(
        extractedAudioFile: extractedAudio,
        onBurn: (assPath) {
          final assText = File(assPath).readAsStringSync();
          expect(assText, contains('Style: Default,sans-serif,'));
          expect(assText, contains('\u202Bمرحباً بكم في Flutter\u202C'));
          expect(assText, contains('PlayResX: 1080'));
          expect(assText, contains('PlayResY: 1920'));
        },
      );
      final baseUrl = 'http://127.0.0.1:${server.port}';
      final cloudApi = CloudSubtitleApiDataSource(
        groqBaseUrl: baseUrl,
        geminiBaseUrl: baseUrl,
        supportsLocalOffline: false,
      );
      final processor = AndroidSubtitlePostProcessor(
        androidDataSource: fakeAndroidDs,
        settingsRepository: settingsRepo,
        cloudApi: cloudApi,
      );

      expect(processor.isSupported, isTrue);

      // Missing credentials throws ToolUnavailableException cleanly.
      await expectLater(
        () => processor.validateReadyFor(const SubtitleOptions.translatedArabic()),
        throwsA(isA<ToolUnavailableException>()),
      );

      // Enforces 15-min Free Proxy limit before extracting audio.
      await settingsRepo.save(
        const SubtitleSettings(
          enginePreference: SubtitleEnginePreference.cloud,
          freeProxyBaseUrl: 'https://proxy.example.workers.dev',
        ),
      );
      fakeAndroidDs.probedDurationSeconds = 950.0;
      await expectLater(
        () => processor.processVideo(
          jobId: 'j-cap',
          inputVideoPath: stagedVideo.path,
          options: const SubtitleOptions.hardcodedOriginal(),
          isCancelRequested: () => false,
          cancelSignal: Completer<void>().future,
          onProgress: (_) {},
        ),
        throwsA(
          isA<ProcessExecutionException>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('15 minutes'),
              isNot(contains('Local Offline')),
            ),
          ),
        ),
      );
      expect(fakeAndroidDs.extractCalled, isFalse);

      // Full custom-key transcription + Standard Arabic translation + burn.
      await settingsRepo.save(
        const SubtitleSettings(
          enginePreference: SubtitleEnginePreference.cloud,
          useCustomApiKeys: true,
          customGroqApiKey: 'gsk_android',
          customGeminiApiKey: 'AIza_android',
        ),
      );
      fakeAndroidDs.probedDurationSeconds = 30.0;
      final phases = <DownloadPhase>[];
      final result = await processor.processVideo(
        jobId: 'j-ok',
        inputVideoPath: stagedVideo.path,
        options: const SubtitleOptions.translatedArabic(),
        isCancelRequested: () => false,
        cancelSignal: Completer<void>().future,
        onProgress: (p) => phases.add(p.phase),
      );

      expect(result.subtitlesBurned, isTrue);
      expect(
        result.outputPath,
        '/storage/emulated/0/HyperDownload/Videos/Subtitled.mp4',
      );
      expect(phases, containsAll([
        DownloadPhase.transcribing,
        DownloadPhase.translating,
        DownloadPhase.burningSubtitles,
      ]));
      expect(await extractedAudio.exists(), isFalse);
      expect(await File('${tempDir.path}${sep}subtitles.ass').exists(), isFalse);

      // Video without audio track delegates to finalizeWithoutSubtitles.
      fakeAndroidDs.hasAudio = false;
      final noAudioResult = await processor.processVideo(
        jobId: 'j-noaudio',
        inputVideoPath: stagedVideo.path,
        options: const SubtitleOptions.hardcodedOriginal(),
        isCancelRequested: () => false,
        cancelSignal: Completer<void>().future,
        onProgress: (_) {},
      );
      expect(noAudioResult.subtitlesBurned, isFalse);
      expect(fakeAndroidDs.finalizedWithoutSubtitlesCalled, isTrue);
    });
  });
}

class _StubAndroidSubtitleDataSource extends AndroidMethodChannelDataSource {
  final File extractedAudioFile;
  final void Function(String assPath) onBurn;

  double probedDurationSeconds = 30.0;
  bool hasAudio = true;
  bool extractCalled = false;
  bool finalizedWithoutSubtitlesCalled = false;

  _StubAndroidSubtitleDataSource({
    required this.extractedAudioFile,
    required this.onBurn,
  });

  @override
  Future<Map<String, dynamic>> probeVideoForSubtitles({
    required String jobId,
    required String videoPath,
  }) async {
    return {
      'width': 1080,
      'height': 1920,
      'duration_seconds': probedDurationSeconds,
      'has_audio': hasAudio,
    };
  }

  @override
  Future<String> extractAudioForSubtitles({
    required String jobId,
    required String videoPath,
    required int bitrateKbps,
  }) async {
    extractCalled = true;
    await extractedAudioFile.writeAsBytes(const [1, 2, 3, 4]);
    return extractedAudioFile.path;
  }

  @override
  Future<Map<String, dynamic>> burnSubtitlesAndExport({
    required String jobId,
    required String inputVideoPath,
    required String assPath,
    required String statusMessage,
  }) async {
    onBurn(assPath);
    return {
      'output_path': '/storage/emulated/0/HyperDownload/Videos/Subtitled.mp4',
      'total_bytes': 99999,
      'encoder': 'h264_mediacodec',
    };
  }

  @override
  Future<Map<String, dynamic>> finalizeWithoutSubtitles({
    required String jobId,
    required String statusMessage,
  }) async {
    finalizedWithoutSubtitlesCalled = true;
    return {
      'output_path': '/storage/emulated/0/HyperDownload/Videos/Raw.mp4',
      'total_bytes': 88888,
    };
  }
}
