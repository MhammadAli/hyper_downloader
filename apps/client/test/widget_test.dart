import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hyper_download_client/core/di/injection_container.dart';
import 'package:hyper_download_client/core/error/app_exception.dart';
import 'package:hyper_download_client/core/platform/platform_intent_service.dart';
import 'package:hyper_download_client/data/datasources/windows/windows_desktop_file_launcher.dart';
import 'package:hyper_download_client/domain/entities/download_entities.dart';
import 'package:hyper_download_client/domain/entities/media_entities.dart';
import 'package:hyper_download_client/domain/entities/playlist_entities.dart';
import 'package:hyper_download_client/domain/entities/subtitle_entities.dart';
import 'package:hyper_download_client/domain/entities/subtitle_settings.dart';
import 'package:hyper_download_client/domain/repositories/file_launcher_repository.dart';
import 'package:hyper_download_client/domain/repositories/media_inspection_repository.dart';
import 'package:hyper_download_client/domain/repositories/playlist_download_repository.dart';
import 'package:hyper_download_client/domain/repositories/playlist_session_repository.dart';
import 'package:hyper_download_client/domain/repositories/single_download_repository.dart';
import 'package:hyper_download_client/domain/repositories/subtitle_settings_repository.dart';
import 'package:hyper_download_client/domain/services/subtitle_post_processor.dart';
import 'package:hyper_download_client/main.dart';

class _TestInspectionRepo implements MediaInspectionRepository {
  Future<UrlInspectionResult> Function(String url)? onInspectUrl;

  @override
  Future<UrlInspectionResult> inspectUrl(String url) async {
    if (onInspectUrl != null) return onInspectUrl!(url);
    throw const InvalidUrlException('Unconfigured inspection stub');
  }

  @override
  Future<MediaInspection> inspectMedia(String url) => throw UnimplementedError();

  @override
  Future<PlaylistInspection> inspectPlaylist(String url) =>
      throw UnimplementedError();

  @override
  bool isRegisteredAudioOnlyFormat(String url, String formatId) => false;
}

class _TestSessionRepo implements PlaylistSessionRepository {
  PlaylistSessionSnapshot? saved;

  @override
  Future<PlaylistSessionSnapshot?> loadSavedSession({
    required String playlistId,
    String? outputDirectory,
  }) async => saved;

  @override
  Future<void> saveSession({
    required String playlistDirectory,
    required PlaylistSessionSnapshot snapshot,
  }) async {
    saved = snapshot;
  }
}

class _TestSingleDownloadRepo implements SingleDownloadRepository {
  final StreamController<DownloadProgressEvent> controller =
      StreamController<DownloadProgressEvent>.broadcast();
  StartDownloadRequest? lastRequest;
  String? canceledJobId;
  String? resumedJobId;

  @override
  Future<String> startDownload(StartDownloadRequest request) async {
    lastRequest = request;
    return 'dl-1';
  }

  @override
  Future<void> cancelDownload(String jobId) async {
    canceledJobId = jobId;
    controller.add(
      DownloadProgressEvent(
        jobId: jobId,
        phase: DownloadPhase.canceled,
        downloadedBytes: 52428800,
        totalBytes: 104857600,
        isTotalEstimated: false,
      ),
    );
  }

  @override
  Future<String> resumeDownload(String jobId) async {
    resumedJobId = jobId;
    return jobId;
  }

  @override
  Stream<DownloadProgressEvent> watchDownloadProgress() => controller.stream;
}

class _TestPlaylistDownloadRepo implements PlaylistDownloadRepository {
  final StreamController<PlaylistProgressEvent> progressController =
      StreamController<PlaylistProgressEvent>.broadcast();
  final StreamController<PlaylistSizeEstimate> sizeController =
      StreamController<PlaylistSizeEstimate>.broadcast();

  StartPlaylistDownloadRequest? lastRequest;
  PlaylistSessionSnapshot? snapshotToReturn;
  PlaylistSizeEstimate? estimateToReturn;
  String? pausedSessionId;
  String? resumedSessionId;

  @override
  Future<PlaylistSessionSnapshot> startPlaylistDownload(
    StartPlaylistDownloadRequest request,
  ) async {
    lastRequest = request;
    return snapshotToReturn!;
  }

  @override
  Future<void> pausePlaylistDownload(String sessionId) async {
    pausedSessionId = sessionId;
  }

  @override
  Future<PlaylistSessionSnapshot> resumePlaylistDownload(
    String sessionId,
  ) async {
    resumedSessionId = sessionId;
    return snapshotToReturn!;
  }

  @override
  Future<void> cancelPlaylistDownload(String sessionId) async {}

  @override
  Future<PlaylistSessionSnapshot> retryFailedPlaylistItems(
    String sessionId,
  ) async => snapshotToReturn!;

  @override
  Stream<PlaylistProgressEvent> watchPlaylistProgress() =>
      progressController.stream;

  @override
  Future<PlaylistSizeEstimate> estimatePlaylistSize(
    EstimatePlaylistSizeRequest request,
  ) async => estimateToReturn!;

  @override
  Future<void> cancelPlaylistSizeEstimation(String estimationId) async {}

  @override
  Stream<PlaylistSizeEstimate> watchPlaylistSizeEstimate() =>
      sizeController.stream;
}

class _TestFileLauncher implements FileLauncherRepository {
  String? openedPath;
  String? revealedPath;

  @override
  Future<bool> openFile(String path) async {
    openedPath = path;
    return true;
  }

  @override
  Future<bool> revealInFolder(String path) async {
    revealedPath = path;
    return true;
  }

  @override
  Future<bool> shareFile(String path) async => true;
}

class _TestSubtitleSettingsRepo implements SubtitleSettingsRepository {
  SubtitleSettings current = const SubtitleSettings();

  @override
  Future<SubtitleSettings> load() async => current;

  @override
  Future<void> save(SubtitleSettings settings) async {
    current = settings;
  }
}

Future<void> _pumpApp(
  WidgetTester tester, {
  required MediaInspectionRepository inspectRepo,
  required PlaylistSessionRepository sessionRepo,
  required SingleDownloadRepository singleRepo,
  required PlaylistDownloadRepository playlistRepo,
  required FileLauncherRepository launcher,
  bool? isAndroidOverride,
  SubtitlePostProcessor? subtitlePostProcessorOverride,
  SubtitleSettingsRepository? subtitleSettingsRepositoryOverride,
  Future<String?> Function()? getInitialSharedUrl,
  Stream<String>? sharedUrls,
}) async {
  await initDependencies(
    isAndroidOverride: isAndroidOverride,
    inspectionRepositoryOverride: inspectRepo,
    playlistSessionRepositoryOverride: sessionRepo,
    singleDownloadRepositoryOverride: singleRepo,
    playlistDownloadRepositoryOverride: playlistRepo,
    fileLauncherRepositoryOverride: launcher,
    subtitlePostProcessorOverride: subtitlePostProcessorOverride,
    subtitleSettingsRepositoryOverride:
        subtitleSettingsRepositoryOverride ?? _TestSubtitleSettingsRepo(),
    platformIntentServiceOverride: PlatformIntentService(
      getInitialSharedUrl: getInitialSharedUrl ?? () async => null,
      sharedUrls: sharedUrls ?? const Stream.empty(),
    ),
  );
  addTearDown(() => sl.reset());
  await tester.pumpWidget(const HyperDownloadApp());
  await tester.pumpAndSettle();
}

MediaInspection _videoInspection({
  String id = 'vid1',
  String title = 'Flutter Clean Architecture Demo',
  String provider = 'YouTube',
  bool silent = false,
}) {
  return MediaInspection(
    id: id,
    title: title,
    uploader: 'Hyper Channel',
    durationSeconds: 185,
    webpageUrl: 'https://www.youtube.com/watch?v=$id',
    providerName: provider,
    videoOptions: [
      VideoQualityOption(
        resolution: '1080p',
        height: 1080,
        container: 'mp4',
        displaySize: '120.0 MB',
        fileSizeBytes: 125829120,
        sizeAccuracy: FileSizeAccuracy.exact,
        videoFormatId: '137',
        selectedAudioFormatId: silent ? null : '140',
        formatSelectionStrategy: silent
            ? FormatSelectionStrategy.combinedAudioVideo
            : FormatSelectionStrategy.pairVideoAndAudioWithFfmpeg,
      ),
    ],
    audioOptions: silent
        ? const []
        : const [
            AudioQualityOption(
              qualityLabel: '128 kbps',
              container: 'm4a',
              bitrateKbps: 128,
              displaySize: '5.0 MB',
              fileSizeBytes: 5242880,
              sizeAccuracy: FileSizeAccuracy.exact,
              formatId: '140',
            ),
          ],
    formats: const [],
  );
}

void main() {
  testWidgets('single video analyze, download, pause, resume, and complete', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1100, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final inspectRepo = _TestInspectionRepo();
    final sessionRepo = _TestSessionRepo();
    final singleRepo = _TestSingleDownloadRepo();
    final playlistRepo = _TestPlaylistDownloadRepo();
    final launcher = _TestFileLauncher();
    addTearDown(() async {
      await singleRepo.controller.close();
      await playlistRepo.progressController.close();
      await playlistRepo.sizeController.close();
    });

    inspectRepo.onInspectUrl = (_) async => UrlInspectionResult(
      kind: InspectionTargetKind.singleVideo,
      video: _videoInspection(),
    );

    await _pumpApp(
      tester,
      inspectRepo: inspectRepo,
      sessionRepo: sessionRepo,
      singleRepo: singleRepo,
      playlistRepo: playlistRepo,
      launcher: launcher,
    );

    await tester.enterText(
      find.byKey(const Key('url_input_field')),
      'https://www.youtube.com/watch?v=vid1',
    );
    await tester.tap(find.byKey(const Key('analyze_url_button')));
    await tester.pumpAndSettle();

    expect(find.text('Flutter Clean Architecture Demo'), findsOneWidget);
    expect(find.text('1080p'), findsOneWidget);

    final startBtn = find.byKey(const Key('start_download_button'));
    await tester.ensureVisible(startBtn);
    await tester.pumpAndSettle();
    await tester.tap(startBtn);
    await tester.pump();
    expect(singleRepo.lastRequest, isNotNull);

    singleRepo.controller.add(
      const DownloadProgressEvent(
        jobId: 'dl-1',
        phase: DownloadPhase.downloading,
        downloadedBytes: 52428800,
        totalBytes: 104857600,
        isTotalEstimated: false,
        speedBytesPerSec: 2097152,
        etaSeconds: 25,
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));

    expect(find.byKey(const Key('download_progress_bar')), findsOneWidget);
    expect(find.text('50%'), findsOneWidget);

    await tester.tap(find.byKey(const Key('pause_download_button')));
    await tester.pump();
    expect(singleRepo.canceledJobId, 'dl-1');

    await tester.tap(find.byKey(const Key('resume_download_button')));
    await tester.pump();
    expect(singleRepo.resumedJobId, 'dl-1');

    singleRepo.controller.add(
      const DownloadProgressEvent(
        jobId: 'dl-1',
        phase: DownloadPhase.completed,
        downloadedBytes: 104857600,
        totalBytes: 104857600,
        isTotalEstimated: false,
        outputPath: r'C:\Downloads\Demo.mp4',
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('100%'), findsOneWidget);
    expect(find.text('Download Again'), findsOneWidget);
  });

  testWidgets('narrow 460px Arabic RTL layout and error banner render cleanly', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(460, 840));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final inspectRepo = _TestInspectionRepo();
    final sessionRepo = _TestSessionRepo();
    final singleRepo = _TestSingleDownloadRepo();
    final playlistRepo = _TestPlaylistDownloadRepo();
    final launcher = _TestFileLauncher();
    addTearDown(() async {
      await singleRepo.controller.close();
      await playlistRepo.progressController.close();
      await playlistRepo.sizeController.close();
    });

    inspectRepo.onInspectUrl = (url) async {
      if (url.contains('bad')) {
        throw const InvalidUrlException('Invalid media link provided.');
      }
      return UrlInspectionResult(
        kind: InspectionTargetKind.singleVideo,
        video: _videoInspection(
          id: 'rtl1',
          title: 'شرح معمارية التطبيقات النظيفة بالكامل',
          silent: true,
        ),
      );
    };

    await _pumpApp(
      tester,
      inspectRepo: inspectRepo,
      sessionRepo: sessionRepo,
      singleRepo: singleRepo,
      playlistRepo: playlistRepo,
      launcher: launcher,
    );

    await tester.enterText(
      find.byKey(const Key('url_input_field')),
      'https://bad.example.com/x',
    );
    await tester.tap(find.byKey(const Key('analyze_url_button')));
    await tester.pumpAndSettle();
    expect(find.text('Invalid media link provided.'), findsOneWidget);

    await tester.enterText(
      find.byKey(const Key('url_input_field')),
      'https://www.youtube.com/watch?v=rtl1',
    );
    await tester.tap(find.byKey(const Key('analyze_url_button')));
    await tester.pumpAndSettle();

    expect(
      find.text('شرح معمارية التطبيقات النظيفة بالكامل'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'Instagram loading state can cancel and warm-start shared URL works',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1000, 860));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final inspectRepo = _TestInspectionRepo();
      final sessionRepo = _TestSessionRepo();
      final singleRepo = _TestSingleDownloadRepo();
      final playlistRepo = _TestPlaylistDownloadRepo();
      final launcher = _TestFileLauncher();
      final sharedController = StreamController<String>.broadcast();
      final completer = Completer<UrlInspectionResult>();

      addTearDown(() async {
        await sharedController.close();
        await singleRepo.controller.close();
        await playlistRepo.progressController.close();
        await playlistRepo.sizeController.close();
      });

      inspectRepo.onInspectUrl = (url) {
        if (url.contains('instagram.com')) return completer.future;
        return Future.value(
          UrlInspectionResult(
            kind: InspectionTargetKind.singleVideo,
            video: _videoInspection(id: 'shared1', title: 'Shared Video'),
          ),
        );
      };

      await _pumpApp(
        tester,
        inspectRepo: inspectRepo,
        sessionRepo: sessionRepo,
        singleRepo: singleRepo,
        playlistRepo: playlistRepo,
        launcher: launcher,
        sharedUrls: sharedController.stream,
      );

      await tester.enterText(
        find.byKey(const Key('url_input_field')),
        'https://www.instagram.com/reel/C8x123/',
      );
      await tester.tap(find.byKey(const Key('analyze_url_button')));
      await tester.pump();

      expect(find.byKey(const Key('analysis_status_text')), findsOneWidget);
      await tester.tap(find.byKey(const Key('cancel_analysis_button')));
      await tester.pump();
      completer.completeError(const ProcessExecutionException('canceled'));
      await tester.pumpAndSettle();

      sharedController.add('https://www.youtube.com/watch?v=shared1');
      await tester.pumpAndSettle();
      expect(find.text('Shared Video'), findsOneWidget);
    },
  );

  testWidgets('playlist inspection triggers size estimation and batch download', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1100, 920));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final inspectRepo = _TestInspectionRepo();
    final sessionRepo = _TestSessionRepo();
    final singleRepo = _TestSingleDownloadRepo();
    final playlistRepo = _TestPlaylistDownloadRepo();
    final launcher = _TestFileLauncher();
    addTearDown(() async {
      await singleRepo.controller.close();
      await playlistRepo.progressController.close();
      await playlistRepo.sizeController.close();
    });

    const playlist = PlaylistInspection(
      id: 'PL_UI',
      title: 'Architecture Series',
      webpageUrl: 'https://www.youtube.com/playlist?list=PL_UI',
      providerName: 'YouTube',
      totalItemCount: 1,
      entries: [
        PlaylistEntrySummary(
          orderIndex: 1,
          videoId: 'v1',
          title: 'Part 1 - Domain',
          url: 'https://www.youtube.com/watch?v=v1',
          availability: PlaylistEntryAvailability.available,
        ),
      ],
    );

    playlistRepo.estimateToReturn = const PlaylistSizeEstimate(
      estimationId: 'est-ui',
      playlistId: 'PL_UI',
      mediaMode: PlaylistMediaMode.videoWithSound,
      qualityCap: PlaylistQualityCap.bestAvailable,
      status: PlaylistSizeStatus.exact,
      knownTotalBytes: 10485760,
      totalEntriesCount: 1,
      unavailableCount: 0,
      eligibleCount: 1,
      inspectedCount: 1,
      exactCount: 1,
      estimatedCount: 0,
      unknownCount: 0,
      failedCount: 0,
      displaySummary: '10.0 MB exact across 1 item',
      itemSizes: [],
    );

    playlistRepo.snapshotToReturn = const PlaylistSessionSnapshot(
      sessionId: 'sess-ui',
      playlistId: 'PL_UI',
      playlistTitle: 'Architecture Series',
      playlistUrl: 'https://www.youtube.com/playlist?list=PL_UI',
      outputDirectory: r'C:\Downloads\Architecture Series',
      mediaMode: PlaylistMediaMode.videoWithSound,
      qualityCap: PlaylistQualityCap.bestAvailable,
      isRunning: true,
      isPaused: false,
      completedCount: 0,
      failedCount: 0,
      skippedCount: 0,
      totalCount: 1,
      items: [
        PlaylistItemState(
          orderIndex: 1,
          videoId: 'v1',
          title: 'Part 1 - Domain',
          url: 'https://www.youtube.com/watch?v=v1',
          status: PlaylistItemStatus.pending,
          downloadedBytes: 0,
          isTotalEstimated: false,
        ),
      ],
    );

    inspectRepo.onInspectUrl = (_) async => const UrlInspectionResult(
      kind: InspectionTargetKind.playlist,
      playlist: playlist,
    );

    await _pumpApp(
      tester,
      inspectRepo: inspectRepo,
      sessionRepo: sessionRepo,
      singleRepo: singleRepo,
      playlistRepo: playlistRepo,
      launcher: launcher,
    );

    await tester.enterText(
      find.byKey(const Key('url_input_field')),
      'https://www.youtube.com/playlist?list=PL_UI',
    );
    await tester.tap(find.byKey(const Key('analyze_url_button')));
    await tester.pumpAndSettle();

    expect(find.text('Architecture Series'), findsOneWidget);
    expect(find.byKey(const Key('playlist_size_summary_card')), findsOneWidget);
    expect(find.text('10.0 MB exact across 1 item'), findsOneWidget);

    await tester.tap(find.byKey(const Key('start_playlist_button')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('playlist_overall_progress')), findsOneWidget);
    await tester.tap(find.byKey(const Key('pause_playlist_button')));
    await tester.pump();
    expect(playlistRepo.pausedSessionId, 'sess-ui');
  });

  if (Platform.isWindows) {
    test('Win32 PIDL helper handles existing and missing paths cleanly', () async {
      final tempDir = await Directory.systemTemp.createTemp('hyperdl_pidl_');
      addTearDown(() => tempDir.delete(recursive: true));
      final existing = File('${tempDir.path}\\sample.txt');
      await existing.writeAsString('ok');

      expect(canCreateShellItemIdListForFile(existing.path), isTrue);
      expect(
        canCreateShellItemIdListForFile('${tempDir.path}\\missing.txt'),
        isFalse,
      );
    });
  }

  testWidgets('Windows shows optional subtitle toggle and transcription/burn phases', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1100, 960));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final inspectRepo = _TestInspectionRepo();
    final sessionRepo = _TestSessionRepo();
    final singleRepo = _TestSingleDownloadRepo();
    final playlistRepo = _TestPlaylistDownloadRepo();
    final launcher = _TestFileLauncher();
    addTearDown(() async {
      await singleRepo.controller.close();
      await playlistRepo.progressController.close();
      await playlistRepo.sizeController.close();
    });

    inspectRepo.onInspectUrl = (_) async => UrlInspectionResult(
      kind: InspectionTargetKind.singleVideo,
      video: _videoInspection(),
    );

    await _pumpApp(
      tester,
      isAndroidOverride: false,
      inspectRepo: inspectRepo,
      sessionRepo: sessionRepo,
      singleRepo: singleRepo,
      playlistRepo: playlistRepo,
      launcher: launcher,
    );

    await tester.enterText(
      find.byKey(const Key('url_input_field')),
      'https://www.youtube.com/watch?v=vid1',
    );
    await tester.tap(find.byKey(const Key('analyze_url_button')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('burn_subtitles_toggle')), findsOneWidget);
    expect(find.byKey(const Key('translate_subtitles_toggle')), findsOneWidget);

    await tester.tap(find.text('Audio Only'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('burn_subtitles_toggle')), findsNothing);
    expect(find.byKey(const Key('translate_subtitles_toggle')), findsNothing);

    await tester.tap(find.text('Video with Sound'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('subtitle_lang_ar')), findsNothing);
    expect(find.byKey(const Key('subtitle_style_ar_msa')), findsNothing);

    await tester.tap(find.byKey(const Key('burn_subtitles_toggle')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('subtitle_lang_ar')), findsOneWidget);
    expect(find.byKey(const Key('subtitle_style_ar_msa')), findsNothing);
    expect(find.byKey(const Key('keep_tech_terms_toggle')), findsNothing);

    await tester.tap(find.byKey(const Key('subtitle_lang_ar')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('translate_subtitles_toggle')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('subtitle_style_ar_msa')), findsNothing);
    expect(find.byKey(const Key('subtitle_style_ar_eg')), findsNothing);
    expect(find.byKey(const Key('keep_tech_terms_toggle')), findsNothing);

    final startBtn = find.byKey(const Key('start_download_button'));
    await tester.ensureVisible(startBtn);
    await tester.pumpAndSettle();
    await tester.tap(startBtn);
    await tester.pump();
    expect(singleRepo.lastRequest?.subtitleOptions.enabled, isTrue);
    expect(singleRepo.lastRequest?.subtitleOptions.mode, SubtitleMode.translated);
    expect(singleRepo.lastRequest?.subtitleOptions.sourceLanguageHint, 'ar');
    expect(
      singleRepo.lastRequest?.subtitleOptions.translationStyle,
      SubtitleTranslationStyle.standardArabic,
    );
    expect(singleRepo.lastRequest?.subtitleOptions.keepTechTermsInEnglish, isTrue);

    // Rapid phase transitions (Connecting -> Downloading -> Connecting -> Transcribing -> Translating -> Burning)
    // must never trigger AnimatedSwitcher duplicate-key ErrorWidget overflows.
    singleRepo.controller.add(
      const DownloadProgressEvent(
        jobId: 'dl-1',
        phase: DownloadPhase.downloading,
        downloadedBytes: 0,
        totalBytes: 1000,
        isTotalEstimated: false,
      ),
    );
    await tester.pump(const Duration(milliseconds: 20));
    singleRepo.controller.add(
      const DownloadProgressEvent(
        jobId: 'dl-1',
        phase: DownloadPhase.downloading,
        downloadedBytes: 250,
        totalBytes: 1000,
        isTotalEstimated: false,
      ),
    );
    await tester.pump(const Duration(milliseconds: 20));
    singleRepo.controller.add(
      const DownloadProgressEvent(
        jobId: 'dl-1',
        phase: DownloadPhase.downloading,
        downloadedBytes: 0,
        totalBytes: 1000,
        isTotalEstimated: false,
      ),
    );
    await tester.pump(const Duration(milliseconds: 20));
    expect(tester.takeException(), isNull);

    singleRepo.controller.add(
      const DownloadProgressEvent(
        jobId: 'dl-1',
        phase: DownloadPhase.transcribing,
        downloadedBytes: 1000,
        totalBytes: 1000,
        isTotalEstimated: false,
        stageProgress: 0.45,
        message: 'Transcribing audio with Whisper (45%)...',
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('Transcribing'), findsOneWidget);
    expect(find.text('45%'), findsOneWidget);

    singleRepo.controller.add(
      const DownloadProgressEvent(
        jobId: 'dl-1',
        phase: DownloadPhase.translating,
        downloadedBytes: 1000,
        totalBytes: 1000,
        isTotalEstimated: false,
        stageProgress: 0.6,
        message: 'Translating subtitles to Standard Arabic (1/1)...',
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('Translating'), findsOneWidget);
    expect(find.text('60%'), findsOneWidget);

    singleRepo.controller.add(
      const DownloadProgressEvent(
        jobId: 'dl-1',
        phase: DownloadPhase.burningSubtitles,
        downloadedBytes: 1000,
        totalBytes: 1000,
        isTotalEstimated: false,
        stageProgress: 0.8,
        message: 'Burning subtitles into video (80%)...',
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('Burning Subtitles'), findsOneWidget);
    expect(find.text('80%'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'Android shows optional subtitle toggle, translates, and tracks burn phases',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1100, 960));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final inspectRepo = _TestInspectionRepo();
      final sessionRepo = _TestSessionRepo();
      final singleRepo = _TestSingleDownloadRepo();
      final playlistRepo = _TestPlaylistDownloadRepo();
      final launcher = _TestFileLauncher();
      final settingsRepo = _TestSubtitleSettingsRepo();
      addTearDown(() async {
        await singleRepo.controller.close();
        await playlistRepo.progressController.close();
        await playlistRepo.sizeController.close();
      });

      inspectRepo.onInspectUrl = (_) async => UrlInspectionResult(
        kind: InspectionTargetKind.singleVideo,
        video: _videoInspection(),
      );

      await _pumpApp(
        tester,
        isAndroidOverride: true,
        inspectRepo: inspectRepo,
        sessionRepo: sessionRepo,
        singleRepo: singleRepo,
        playlistRepo: playlistRepo,
        launcher: launcher,
        subtitleSettingsRepositoryOverride: settingsRepo,
      );
      await tester.enterText(
        find.byKey(const Key('url_input_field')),
        'https://www.youtube.com/watch?v=vid1',
      );
      await tester.tap(find.byKey(const Key('analyze_url_button')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('burn_subtitles_toggle')), findsOneWidget);
      expect(
        find.byKey(const Key('translate_subtitles_toggle')),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const Key('translate_subtitles_toggle')));
      await tester.pumpAndSettle();

      final startBtn = find.byKey(const Key('start_download_button'));
      await tester.ensureVisible(startBtn);
      await tester.pumpAndSettle();
      await tester.tap(startBtn);
      await tester.pump();
      expect(singleRepo.lastRequest?.subtitleOptions.enabled, isTrue);
      expect(
        singleRepo.lastRequest?.subtitleOptions.mode,
        SubtitleMode.translated,
      );
      expect(
        singleRepo.lastRequest?.subtitleOptions.translationStyle,
        SubtitleTranslationStyle.standardArabic,
      );

      singleRepo.controller.add(
        const DownloadProgressEvent(
          jobId: 'dl-1',
          phase: DownloadPhase.transcribing,
          downloadedBytes: 1000,
          totalBytes: 1000,
          isTotalEstimated: false,
          stageProgress: 0.35,
          message: 'Transcribing audio in cloud (Whisper large-v3)...',
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('Transcribing'), findsOneWidget);

      singleRepo.controller.add(
        const DownloadProgressEvent(
          jobId: 'dl-1',
          phase: DownloadPhase.burningSubtitles,
          downloadedBytes: 1000,
          totalBytes: 1000,
          isTotalEstimated: false,
          stageProgress: 0.85,
          message: 'Burning subtitles into video (85%)...',
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('Burning Subtitles'), findsOneWidget);
      expect(find.text('85%'), findsOneWidget);
    },
  );

  testWidgets(
    'SubtitleSettingsDialog on Android hides Offline mode selector and persists custom keys',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(412, 860));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final inspectRepo = _TestInspectionRepo();
      final sessionRepo = _TestSessionRepo();
      final singleRepo = _TestSingleDownloadRepo();
      final playlistRepo = _TestPlaylistDownloadRepo();
      final launcher = _TestFileLauncher();
      final settingsRepo = _TestSubtitleSettingsRepo()
        ..current = const SubtitleSettings(
          freeProxyBaseUrl: 'https://proxy.example.workers.dev',
        );
      addTearDown(() async {
        await singleRepo.controller.close();
        await playlistRepo.progressController.close();
        await playlistRepo.sizeController.close();
      });

      await _pumpApp(
        tester,
        isAndroidOverride: true,
        inspectRepo: inspectRepo,
        sessionRepo: sessionRepo,
        singleRepo: singleRepo,
        playlistRepo: playlistRepo,
        launcher: launcher,
        subtitleSettingsRepositoryOverride: settingsRepo,
      );

      await tester.tap(find.byKey(const Key('open_settings_button')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('subtitle_settings_dialog')), findsOneWidget);
      expect(find.byKey(const Key('engine_preference_selector')), findsNothing);
      expect(find.byKey(const Key('proxy_url_field')), findsNothing);

      await tester.tap(find.byKey(const Key('custom_api_keys_switch')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('groq_api_key_field')),
        'gsk_mobile_key',
      );
      await tester.tap(find.byKey(const Key('save_subtitle_settings_button')));
      await tester.pumpAndSettle();

      expect(settingsRepo.current.useCustomApiKeys, isTrue);
      expect(settingsRepo.current.customGroqApiKey, 'gsk_mobile_key');
      expect(
        settingsRepo.current.freeProxyBaseUrl,
        'https://proxy.example.workers.dev',
      );
    },
  );

  testWidgets('SubtitleSettingsDialog saves custom Groq and Gemini keys', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1100, 960));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final inspectRepo = _TestInspectionRepo();
    final sessionRepo = _TestSessionRepo();
    final singleRepo = _TestSingleDownloadRepo();
    final playlistRepo = _TestPlaylistDownloadRepo();
    final launcher = _TestFileLauncher();
    final settingsRepo = _TestSubtitleSettingsRepo()
      ..current = const SubtitleSettings(
        freeProxyBaseUrl: 'https://proxy.example.workers.dev',
      );
    addTearDown(() async {
      await singleRepo.controller.close();
      await playlistRepo.progressController.close();
      await playlistRepo.sizeController.close();
    });

    await _pumpApp(
      tester,
      isAndroidOverride: false,
      inspectRepo: inspectRepo,
      sessionRepo: sessionRepo,
      singleRepo: singleRepo,
      playlistRepo: playlistRepo,
      launcher: launcher,
      subtitleSettingsRepositoryOverride: settingsRepo,
    );

    await tester.tap(find.byKey(const Key('open_settings_button')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('subtitle_settings_dialog')), findsOneWidget);
    expect(find.byKey(const Key('proxy_url_field')), findsNothing);

    await tester.tap(find.byKey(const Key('custom_api_keys_switch')));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byKey(const Key('groq_api_key_field')),
      'gsk_user_key',
    );
    await tester.enterText(
      find.byKey(const Key('gemini_api_key_field')),
      'AIza_user_key',
    );
    await tester.tap(find.byKey(const Key('save_subtitle_settings_button')));
    await tester.pumpAndSettle();

    expect(
      settingsRepo.current.freeProxyBaseUrl,
      'https://proxy.example.workers.dev',
    );
    expect(settingsRepo.current.useCustomApiKeys, isTrue);
    expect(settingsRepo.current.customGroqApiKey, 'gsk_user_key');
    expect(settingsRepo.current.customGeminiApiKey, 'AIza_user_key');
  });

  testWidgets('SubtitleSettingsDialog loads pre-saved Groq and Gemini keys on launch', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1100, 960));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final inspectRepo = _TestInspectionRepo();
    final sessionRepo = _TestSessionRepo();
    final singleRepo = _TestSingleDownloadRepo();
    final playlistRepo = _TestPlaylistDownloadRepo();
    final launcher = _TestFileLauncher();
    final settingsRepo = _TestSubtitleSettingsRepo()
      ..current = const SubtitleSettings(
        enginePreference: SubtitleEnginePreference.cloud,
        useCustomApiKeys: true,
        customGroqApiKey: 'gsk_persisted',
        customGeminiApiKey: 'AIza_persisted',
      );
    addTearDown(() async {
      await singleRepo.controller.close();
      await playlistRepo.progressController.close();
      await playlistRepo.sizeController.close();
    });

    await _pumpApp(
      tester,
      isAndroidOverride: false,
      inspectRepo: inspectRepo,
      sessionRepo: sessionRepo,
      singleRepo: singleRepo,
      playlistRepo: playlistRepo,
      launcher: launcher,
      subtitleSettingsRepositoryOverride: settingsRepo,
    );

    await tester.tap(find.byKey(const Key('open_settings_button')));
    await tester.pumpAndSettle();

    final groqField = tester.widget<TextField>(
      find.byKey(const Key('groq_api_key_field')),
    );
    final geminiField = tester.widget<TextField>(
      find.byKey(const Key('gemini_api_key_field')),
    );
    expect(groqField.controller?.text, 'gsk_persisted');
    expect(geminiField.controller?.text, 'AIza_persisted');
  });

  testWidgets(
    'SubtitleSettingsDialog hides built-in default keys and preserves them when user replaces or resets',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(412, 860));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final inspectRepo = _TestInspectionRepo();
      final sessionRepo = _TestSessionRepo();
      final singleRepo = _TestSingleDownloadRepo();
      final playlistRepo = _TestPlaylistDownloadRepo();
      final launcher = _TestFileLauncher();
      final settingsRepo = _TestSubtitleSettingsRepo()
        ..current = const SubtitleSettings(
          enginePreference: SubtitleEnginePreference.cloud,
          defaultGroqApiKey: 'gsk_secret_builtin',
          defaultGeminiApiKey: 'AQ.secret_builtin',
        );
      addTearDown(() async {
        await singleRepo.controller.close();
        await playlistRepo.progressController.close();
        await playlistRepo.sizeController.close();
      });

      await _pumpApp(
        tester,
        isAndroidOverride: true,
        inspectRepo: inspectRepo,
        sessionRepo: sessionRepo,
        singleRepo: singleRepo,
        playlistRepo: playlistRepo,
        launcher: launcher,
        subtitleSettingsRepositoryOverride: settingsRepo,
      );

      await tester.tap(find.byKey(const Key('open_settings_button')));
      await tester.pumpAndSettle();

      // Built-in default keys must never be exposed in UI text fields or text.
      expect(find.textContaining('gsk_secret_builtin'), findsNothing);
      expect(find.textContaining('AQ.secret_builtin'), findsNothing);
      expect(
        find.text('Optional: replace the built-in keys with your own.'),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const Key('custom_api_keys_switch')));
      await tester.pumpAndSettle();

      final groqField = tester.widget<TextField>(
        find.byKey(const Key('groq_api_key_field')),
      );
      final geminiField = tester.widget<TextField>(
        find.byKey(const Key('gemini_api_key_field')),
      );
      expect(groqField.controller?.text, isEmpty);
      expect(geminiField.controller?.text, isEmpty);

      await tester.enterText(
        find.byKey(const Key('groq_api_key_field')),
        'gsk_user_custom',
      );
      await tester.enterText(
        find.byKey(const Key('gemini_api_key_field')),
        'AQ.user_custom',
      );
      await tester.tap(find.byKey(const Key('save_subtitle_settings_button')));
      await tester.pumpAndSettle();

      expect(settingsRepo.current.useCustomApiKeys, isTrue);
      expect(settingsRepo.current.effectiveGroqApiKey, 'gsk_user_custom');
      expect(settingsRepo.current.effectiveGeminiApiKey, 'AQ.user_custom');
      expect(settingsRepo.current.defaultGroqApiKey, 'gsk_secret_builtin');
      expect(settingsRepo.current.defaultGeminiApiKey, 'AQ.secret_builtin');
    },
  );
}
