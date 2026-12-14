import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hyper_download_client/core/error/app_exception.dart';
import 'package:hyper_download_client/data/datasources/android/android_file_launcher_datasource.dart';
import 'package:hyper_download_client/data/datasources/android/android_method_channel_datasource.dart';
import 'package:hyper_download_client/data/datasources/android/android_wire_codec.dart';
import 'package:hyper_download_client/data/repositories/android_single_download_repository_impl.dart';
import 'package:hyper_download_client/data/repositories/media_inspection_repository_impl.dart';
import 'package:hyper_download_client/domain/entities/download_entities.dart';
import 'package:hyper_download_client/domain/entities/media_entities.dart';
import 'package:hyper_download_client/domain/entities/playlist_entities.dart';
import 'package:hyper_download_client/domain/entities/subtitle_entities.dart';
import 'package:hyper_download_client/domain/services/subtitle_post_processor.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const methodChannelName = 'com.hyperdownload/media_engine_test';
  const methodChannel = MethodChannel(methodChannelName);
  const downloadChannel = EventChannel('com.hyperdownload/download_progress_test');
  const playlistChannel = EventChannel('com.hyperdownload/playlist_progress_test');

  final dataSource = AndroidMethodChannelDataSource(
    methodChannel: methodChannel,
    downloadProgressChannel: downloadChannel,
    playlistProgressChannel: playlistChannel,
  );
  final fileLauncher = AndroidFileLauncherDataSource(
    methodChannel: methodChannel,
  );

  final recordedCalls = <MethodCall>[];

  tearDown(() {
    recordedCalls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(methodChannel, null);
  });

  group('AndroidMethodChannelDataSource & AndroidWireCodec', () {
    test('invokes extractRawInfo with expected wire payload', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(methodChannel, (call) async {
            recordedCalls.add(call);
            return '{"id":"reel1","formats":[]}';
          });

      final raw = await dataSource.extractRawInfo(
        url: 'https://www.instagram.com/reel/reel1/',
        isPlaylist: false,
        isInstagram: true,
      );

      expect(raw, '{"id":"reel1","formats":[]}');
      expect(recordedCalls.single.method, 'extractRawInfo');
      expect(recordedCalls.single.arguments, {
        'url': 'https://www.instagram.com/reel/reel1/',
        'isPlaylist': false,
        'isInstagram': true,
        'isFacebook': false,
      });
    });

    test('invokes extractRawInfo with isFacebook: true when requested', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(methodChannel, (call) async {
            recordedCalls.add(call);
            return '{"id":"4595374484059655","formats":[]}';
          });

      await dataSource.extractRawInfo(
        url: 'https://www.facebook.com/reel/4595374484059655/',
        isPlaylist: false,
        isInstagram: false,
        isFacebook: true,
      );

      expect(recordedCalls.single.method, 'extractRawInfo');
      expect(recordedCalls.single.arguments, {
        'url': 'https://www.facebook.com/reel/4595374484059655/',
        'isPlaylist': false,
        'isInstagram': false,
        'isFacebook': true,
      });
    });

    test('encodes StartDownloadRequest and wraps PlatformException cleanly', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(methodChannel, (call) async {
            recordedCalls.add(call);
            if (call.method == 'startDownload') {
              return 'android-job-42';
            }
            throw PlatformException(code: 'ERR', message: 'Engine failure');
          });

      final jobId = await dataSource.startDownload(
        const StartDownloadRequest(
          url: 'https://www.youtube.com/watch?v=abc',
          title: 'Demo',
          selection: DownloadFormatSelection.videoAndAudio(
            videoFormatId: '137',
            audioFormatId: '140',
          ),
        ),
      );

      expect(jobId, 'android-job-42');
      final sentJson =
          jsonDecode(
                (recordedCalls.single.arguments as Map)['requestJson'] as String,
              )
              as Map<String, dynamic>;
      expect(sentJson['selection']['kind'], 'VideoAndAudio');
      expect(sentJson['selection']['video_format_id'], '137');

      await expectLater(
        () => dataSource.cancelDownload('android-job-42'),
        throwsA(isA<ProcessExecutionException>()),
      );
    });

    test('decodes DownloadProgressEvent and PlaylistProgressEvent with int bytes', () {
      final singleEvent = AndroidWireCodec.downloadProgressEventFromJson({
        'job_id': 'j1',
        'phase': 'Downloading',
        'downloaded_bytes': 1024,
        'total_bytes': 4096,
        'is_total_estimated': false,
        'speed_bytes_per_sec': 512.0,
        'eta_seconds': 6,
      });
      expect(singleEvent.phase, DownloadPhase.downloading);
      expect(singleEvent.downloadedBytes, 1024);
      expect(singleEvent.totalBytes, 4096);
      expect(singleEvent.etaSeconds, 6);

      final playlistEvent = AndroidWireCodec.playlistProgressEventFromJson({
        'session_id': 's1',
        'kind': 'PlaylistItemCompleted',
        'item_index': 2,
        'item_status': 'Completed',
        'item_downloaded_bytes': 8192,
        'item_total_bytes': 8192,
        'item_is_total_estimated': false,
        'completed_count': 2,
        'failed_count': 0,
        'skipped_count': 0,
        'total_count': 5,
      });
      expect(playlistEvent.kind, PlaylistEventKind.playlistItemCompleted);
      expect(playlistEvent.itemStatus, PlaylistItemStatus.completed);
      expect(playlistEvent.completedCount, 2);
    });

    test('AndroidFileLauncherDataSource delegates open/reveal/share methods', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(methodChannel, (call) async {
            recordedCalls.add(call);
            return true;
          });

      expect(await fileLauncher.openFile('/storage/emulated/0/a.mp4'), isTrue);
      expect(await fileLauncher.revealInFolder('/storage/emulated/0/a.mp4'), isTrue);
      expect(await fileLauncher.shareFile('/storage/emulated/0/a.mp4'), isTrue);
      expect(
        recordedCalls.map((c) => c.method).toList(),
        ['openFile', 'revealInFolder', 'shareFile'],
      );
    });

    test('MediaInspectionRepositoryImpl & AndroidSingleDownloadRepositoryImpl normalize Facebook URLs', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(methodChannel, (call) async {
            recordedCalls.add(call);
            if (call.method == 'extractRawInfo') {
              return jsonEncode({
                'id': '4595374484059655',
                'title': 'Facebook',
                'description': 'Public Facebook Reel on Android',
                'uploader': 'Deepinside',
                'webpage_url':
                    'https://m.facebook.com/watch/?v=4595374484059655&_rdr',
                'extractor_key': 'Facebook',
                'formats': [
                  {'format_id': 'sd', 'ext': 'mp4'},
                  {'format_id': 'hd', 'ext': 'mp4'},
                ],
              });
            }
            if (call.method == 'startDownload') {
              return 'android-fb-job-1';
            }
            return null;
          });

      final inspectRepo = MediaInspectionRepositoryImpl(
        androidDataSource: dataSource,
        isAndroidOverride: true,
      );
      final singleRepo = AndroidSingleDownloadRepositoryImpl(dataSource);

      final result = await inspectRepo.inspectUrl(
        'https://m.facebook.com/reel/4595374484059655/?mibextid=abc',
      );
      expect(result.kind, InspectionTargetKind.singleVideo);
      expect(result.video?.providerName, 'Facebook');
      expect(result.video?.title, 'Public Facebook Reel on Android');
      expect(result.video?.videoOptions.first.resolution, 'HD');

      final extractArgs = recordedCalls.first.arguments as Map;
      expect(extractArgs['isFacebook'], isTrue);
      expect(extractArgs['isInstagram'], isFalse);
      expect(
        extractArgs['url'],
        'https://www.facebook.com/reel/4595374484059655/',
      );

      final jobId = await singleRepo.startDownload(
        StartDownloadRequest(
          url: result.video!.webpageUrl,
          title: result.video!.title,
          selection: DownloadFormatSelection.single(
            result.video!.videoOptions.first.videoFormatId,
          ),
        ),
      );
      expect(jobId, 'android-fb-job-1');

      final startArgs = recordedCalls.last.arguments as Map;
      final requestMap =
          jsonDecode(startArgs['requestJson'] as String) as Map<String, dynamic>;
      expect(
        requestMap['url'],
        'https://www.facebook.com/watch/?v=4595374484059655',
      );
    });

    test('encodes subtitle_options and decodes subtitle phases with stage_progress', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(methodChannel, (call) async {
            recordedCalls.add(call);
            switch (call.method) {
              case 'getAppConfigDirectory':
                return '/data/user/0/com.hyperdownload/files/config';
              case 'probeVideoForSubtitles':
                return jsonEncode({
                  'width': 1080,
                  'height': 1920,
                  'duration_seconds': 42.5,
                  'has_audio': true,
                });
              case 'extractAudioForSubtitles':
                return '/data/staging/subtitle_audio.m4a';
              case 'burnSubtitlesAndExport':
                return jsonEncode({
                  'output_path': '/storage/emulated/0/HyperDownload/Videos/Demo.mp4',
                  'total_bytes': 123456,
                  'encoder': 'h264_mediacodec',
                });
              case 'finalizeWithoutSubtitles':
                return jsonEncode({
                  'output_path': '/storage/emulated/0/HyperDownload/Videos/Demo.mp4',
                  'total_bytes': 120000,
                });
              default:
                return null;
            }
          });

      final wirePayload = AndroidWireCodec.startDownloadRequestToJson(
        const StartDownloadRequest(
          url: 'https://www.youtube.com/watch?v=sub1',
          title: 'Sub Demo',
          selection: DownloadFormatSelection.single('18'),
          subtitleOptions: SubtitleOptions.translatedArabic(
            sourceLanguageHint: 'en',
          ),
        ),
      );
      expect(wirePayload['subtitle_options'], {
        'enabled': true,
        'mode': 'translated',
        'translation_style': 'standard_arabic',
        'keep_tech_terms_in_english': true,
        'source_language_hint': 'en',
        'target_language': 'ar',
      });

      final burnEvent = AndroidWireCodec.downloadProgressEventFromJson({
        'job_id': 'j-sub',
        'phase': 'BurningSubtitles',
        'downloaded_bytes': 5000,
        'total_bytes': 5000,
        'is_total_estimated': false,
        'stage_progress': 0.65,
        'output_path': '/data/staging/raw.mp4',
        'message': 'Burning subtitles into video (65%)...',
      });
      expect(burnEvent.phase, DownloadPhase.burningSubtitles);
      expect(burnEvent.stageProgress, closeTo(0.65, 0.0001));

      expect(
        await dataSource.getAppConfigDirectory(),
        '/data/user/0/com.hyperdownload/files/config',
      );
      final probed = await dataSource.probeVideoForSubtitles(
        jobId: 'j-sub',
        videoPath: '/data/staging/raw.mp4',
      );
      expect(probed['width'], 1080);
      expect(probed['height'], 1920);
      expect(
        await dataSource.extractAudioForSubtitles(
          jobId: 'j-sub',
          videoPath: '/data/staging/raw.mp4',
          bitrateKbps: 64,
        ),
        '/data/staging/subtitle_audio.m4a',
      );
      await dataSource.updateSubtitleProgress(
        jobId: 'j-sub',
        phase: DownloadPhase.translating,
        stageProgress: 0.5,
        message: 'Translating...',
      );
      final burned = await dataSource.burnSubtitlesAndExport(
        jobId: 'j-sub',
        inputVideoPath: '/data/staging/raw.mp4',
        assPath: '/data/staging/subtitles.ass',
        statusMessage: 'Done',
      );
      expect(burned['encoder'], 'h264_mediacodec');
      await dataSource.finalizeWithoutSubtitles(
        jobId: 'j-sub',
        statusMessage: 'No speech',
      );
      await dataSource.failSubtitleJob(
        jobId: 'j-sub',
        message: 'Quota exceeded',
      );
    });

    test('AndroidSingleDownloadRepositoryImpl runs subtitle post-processor on handoff and cancels cleanly', () async {
      final eventController = StreamController<DownloadProgressEvent>.broadcast();
      addTearDown(eventController.close);

      final mockDataSource = _FakeAndroidMethodDataSource(eventController.stream);
      final fakeProcessor = _FakeSubtitlePostProcessor();
      final repo = AndroidSingleDownloadRepositoryImpl(
        mockDataSource,
        subtitlePostProcessor: fakeProcessor,
      );
      addTearDown(repo.dispose);

      final seenEvents = <DownloadProgressEvent>[];
      final sub = repo.watchDownloadProgress().listen(seenEvents.add);
      addTearDown(sub.cancel);

      final jobId = await repo.startDownload(
        const StartDownloadRequest(
          url: 'https://www.youtube.com/watch?v=sub2',
          title: 'Subtitle Test',
          selection: DownloadFormatSelection.single('18'),
          subtitleOptions: SubtitleOptions.translatedArabic(),
        ),
      );
      expect(jobId, 'android-sub-1');
      expect(fakeProcessor.validatedOptions, isNotNull);

      eventController.add(
        const DownloadProgressEvent(
          jobId: 'android-sub-1',
          phase: DownloadPhase.transcribing,
          downloadedBytes: 2048,
          totalBytes: 2048,
          isTotalEstimated: false,
          stageProgress: 0.0,
          outputPath: '/tmp/staged_video.mp4',
          message: 'Preparing video for subtitle generation...',
        ),
      );

      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(fakeProcessor.processedPath, '/tmp/staged_video.mp4');
      expect(
        seenEvents.map((e) => e.phase),
        containsAll([
          DownloadPhase.transcribing,
          DownloadPhase.translating,
          DownloadPhase.burningSubtitles,
          DownloadPhase.completed,
        ]),
      );
      expect(mockDataSource.updatedPhases, contains(DownloadPhase.translating));
      expect(
        mockDataSource.updatedPhases,
        isNot(contains(DownloadPhase.burningSubtitles)),
      );

      // Verify cancellation triggers cancelSignal on an active subtitle job.
      final cancelReadyProcessor = _BlockingSubtitlePostProcessor();
      final cancelRepo = AndroidSingleDownloadRepositoryImpl(
        mockDataSource,
        subtitlePostProcessor: cancelReadyProcessor,
      );
      addTearDown(cancelRepo.dispose);
      final cancelSub = cancelRepo.watchDownloadProgress().listen((_) {});
      addTearDown(cancelSub.cancel);

      final cancelJobId = await cancelRepo.startDownload(
        const StartDownloadRequest(
          url: 'https://www.youtube.com/watch?v=sub3',
          title: 'Cancel Test',
          selection: DownloadFormatSelection.single('18'),
          subtitleOptions: SubtitleOptions.hardcodedOriginal(),
        ),
      );
      eventController.add(
        DownloadProgressEvent(
          jobId: cancelJobId,
          phase: DownloadPhase.transcribing,
          downloadedBytes: 1024,
          totalBytes: 1024,
          isTotalEstimated: false,
          stageProgress: 0.0,
          outputPath: '/tmp/staged_cancel.mp4',
          message: 'Preparing video for subtitle generation...',
        ),
      );
      await cancelReadyProcessor.started.future;
      await cancelRepo.cancelDownload(cancelJobId);
      expect(cancelReadyProcessor.canceled, isTrue);
    });
  });
}

class _FakeAndroidMethodDataSource extends AndroidMethodChannelDataSource {
  final Stream<DownloadProgressEvent> _events;
  final List<DownloadPhase> updatedPhases = [];

  _FakeAndroidMethodDataSource(this._events);

  @override
  Future<String> startDownload(StartDownloadRequest request) async =>
      'android-sub-1';

  @override
  Future<void> cancelDownload(String jobId) async {}

  @override
  Future<void> updateSubtitleProgress({
    required String jobId,
    required DownloadPhase phase,
    double? stageProgress,
    required String message,
  }) async {
    updatedPhases.add(phase);
  }

  @override
  Future<void> failSubtitleJob({
    required String jobId,
    required String message,
  }) async {}

  @override
  Stream<DownloadProgressEvent> watchDownloadProgress() => _events;
}

class _FakeSubtitlePostProcessor implements SubtitlePostProcessor {
  SubtitleOptions? validatedOptions;
  String? processedPath;

  @override
  bool get isSupported => true;

  @override
  void validateReady() {}

  @override
  Future<void> validateReadyFor(SubtitleOptions options) async {
    validatedOptions = options;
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
    processedPath = inputVideoPath;
    onProgress(
      const SubtitleProcessingProgress(
        phase: DownloadPhase.translating,
        progressFraction: 0.5,
        message: 'Translating...',
      ),
    );
    onProgress(
      const SubtitleProcessingProgress(
        phase: DownloadPhase.burningSubtitles,
        progressFraction: 0.7,
        message: 'Burning...',
      ),
    );
    return const SubtitleBurnResult(
      outputPath: '/storage/emulated/0/HyperDownload/Videos/Subtitle Test.mp4',
      subtitlesBurned: true,
      cueCount: 4,
      statusMessage: 'Download completed with hardcoded Standard Arabic subtitles.',
    );
  }
}

class _BlockingSubtitlePostProcessor implements SubtitlePostProcessor {
  final Completer<void> started = Completer<void>();
  bool canceled = false;

  @override
  bool get isSupported => true;

  @override
  void validateReady() {}

  @override
  Future<void> validateReadyFor(SubtitleOptions options) async {}

  @override
  Future<SubtitleBurnResult> processVideo({
    required String jobId,
    required String inputVideoPath,
    required SubtitleOptions options,
    required bool Function() isCancelRequested,
    required Future<void> cancelSignal,
    required void Function(SubtitleProcessingProgress progress) onProgress,
  }) async {
    if (!started.isCompleted) started.complete();
    await cancelSignal;
    canceled = isCancelRequested();
    throw Exception('Stopped by user');
  }
}
