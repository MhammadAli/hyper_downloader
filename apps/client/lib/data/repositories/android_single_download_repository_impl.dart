import 'dart:async';
import 'dart:io';

import 'package:hyper_download_client/data/datasources/android/android_method_channel_datasource.dart';
import 'package:hyper_download_client/domain/entities/download_entities.dart';
import 'package:hyper_download_client/domain/entities/subtitle_entities.dart';
import 'package:hyper_download_client/domain/platforms/platform_registry.dart';
import 'package:hyper_download_client/domain/repositories/media_inspection_repository.dart';
import 'package:hyper_download_client/domain/repositories/single_download_repository.dart';
import 'package:hyper_download_client/domain/services/subtitle_post_processor.dart';

class _AndroidTrackedJob {
  final String jobId;
  final SubtitleOptions subtitleOptions;
  final bool isAudioOnly;
  bool cancelRequested = false;
  bool postProcessingStarted = false;
  bool terminalReceived = false;
  Completer<void> cancelSignal = Completer<void>();

  _AndroidTrackedJob({
    required this.jobId,
    required this.subtitleOptions,
    required this.isAudioOnly,
  });

  void resetForResume() {
    cancelRequested = false;
    postProcessingStarted = false;
    terminalReceived = false;
    if (cancelSignal.isCompleted) {
      cancelSignal = Completer<void>();
    }
  }
}

/// Android implementation of [SingleDownloadRepository] delegating active
/// downloads to Kotlin ForegroundService/Chaquopy and optional subtitle
/// transcription/translation/burn-in to [SubtitlePostProcessor].
class AndroidSingleDownloadRepositoryImpl implements SingleDownloadRepository {
  final AndroidMethodChannelDataSource _dataSource;
  final PlatformRegistry _platformRegistry;
  final MediaInspectionRepository? _inspectionRepository;
  final SubtitlePostProcessor _subtitlePostProcessor;

  final Map<String, _AndroidTrackedJob> _trackedJobs = {};
  late final StreamController<DownloadProgressEvent> _progressController =
      StreamController<DownloadProgressEvent>.broadcast(
        onListen: _ensureNativeSubscribed,
        onCancel: _maybeDetachNative,
      );
  StreamSubscription<DownloadProgressEvent>? _nativeSubscription;

  AndroidSingleDownloadRepositoryImpl(
    this._dataSource, {
    this._platformRegistry = const PlatformRegistry(),
    this._inspectionRepository,
    this._subtitlePostProcessor = const UnsupportedSubtitlePostProcessor(),
  });

  void _ensureNativeSubscribed() {
    _nativeSubscription ??= _dataSource.watchDownloadProgress().listen(
      _handleNativeEvent,
      onError: (Object err, StackTrace st) {
        if (!_progressController.isClosed) {
          _progressController.addError(err, st);
        }
      },
    );
  }

  Future<void> _maybeDetachNative() async {
    if (_progressController.hasListener || _trackedJobs.isNotEmpty) return;
    final sub = _nativeSubscription;
    _nativeSubscription = null;
    await sub?.cancel();
  }

  @override
  Future<String> startDownload(StartDownloadRequest request) async {
    final classified = _platformRegistry.classifyAndNormalize(request.url);
    final isAudioOnly = _requestIsAudioOnly(
      normalizedUrl: classified.normalizedUrl,
      originalUrl: request.url,
      selection: request.selection,
    );
    final effectiveSubtitleOptions =
        (request.subtitleOptions.enabled && !isAudioOnly)
        ? request.subtitleOptions
        : const SubtitleOptions.disabled();

    if (effectiveSubtitleOptions.enabled) {
      await _subtitlePostProcessor.validateReadyFor(effectiveSubtitleOptions);
      _ensureNativeSubscribed();
    }

    final normalizedRequest = StartDownloadRequest(
      url: classified.normalizedUrl,
      title: request.title,
      selection: request.selection,
      outputDirectory: request.outputDirectory,
      subtitleOptions: effectiveSubtitleOptions,
    );
    final jobId = await _dataSource.startDownload(normalizedRequest);
    if (effectiveSubtitleOptions.enabled) {
      _trackedJobs[jobId] = _AndroidTrackedJob(
        jobId: jobId,
        subtitleOptions: effectiveSubtitleOptions,
        isAudioOnly: isAudioOnly,
      );
    }
    return jobId;
  }

  @override
  Future<void> cancelDownload(String jobId) async {
    final job = _trackedJobs[jobId];
    if (job != null) {
      job.cancelRequested = true;
      if (!job.cancelSignal.isCompleted) {
        job.cancelSignal.complete();
      }
    }
    await _dataSource.cancelDownload(jobId);
  }

  @override
  Future<String> resumeDownload(String jobId) async {
    final job = _trackedJobs[jobId];
    if (job != null && job.subtitleOptions.enabled && !job.isAudioOnly) {
      await _subtitlePostProcessor.validateReadyFor(job.subtitleOptions);
      job.resetForResume();
      _ensureNativeSubscribed();
    }
    return _dataSource.resumeDownload(jobId);
  }

  @override
  Stream<DownloadProgressEvent> watchDownloadProgress() =>
      _progressController.stream;

  void _handleNativeEvent(DownloadProgressEvent event) {
    final job = _trackedJobs[event.jobId];
    if (job == null) {
      if (!_progressController.isClosed) {
        _progressController.add(event);
      }
      return;
    }

    if (event.phase == DownloadPhase.canceled) {
      job.cancelRequested = true;
      job.terminalReceived = true;
      if (!job.cancelSignal.isCompleted) {
        job.cancelSignal.complete();
      }
    } else if (event.phase == DownloadPhase.completed ||
        event.phase == DownloadPhase.failed) {
      job.terminalReceived = true;
    }

    if (!_progressController.isClosed) {
      _progressController.add(event);
    }

    if (event.phase == DownloadPhase.transcribing &&
        !job.postProcessingStarted &&
        !job.cancelRequested &&
        event.outputPath != null &&
        event.outputPath!.isNotEmpty) {
      job.postProcessingStarted = true;
      unawaited(
        _runSubtitlePipeline(
          job: job,
          stagedVideoPath: event.outputPath!,
          downloadedBytes: event.downloadedBytes,
        ),
      );
    }
  }

  Future<void> _runSubtitlePipeline({
    required _AndroidTrackedJob job,
    required String stagedVideoPath,
    required int downloadedBytes,
  }) async {
    DownloadPhase? lastNotifiedPhase;
    var lastNotifyMs = 0;

    try {
      final result = await _subtitlePostProcessor.processVideo(
        jobId: job.jobId,
        inputVideoPath: stagedVideoPath,
        options: job.subtitleOptions,
        isCancelRequested: () => job.cancelRequested,
        cancelSignal: job.cancelSignal.future,
        onProgress: (subProgress) {
          if (job.cancelRequested) return;
          if (!_progressController.isClosed) {
            _progressController.add(
              DownloadProgressEvent(
                jobId: job.jobId,
                phase: subProgress.phase,
                downloadedBytes: downloadedBytes,
                totalBytes: downloadedBytes,
                isTotalEstimated: false,
                stageProgress: subProgress.progressFraction,
                outputPath: stagedVideoPath,
                message: subProgress.message,
              ),
            );
          }
          // Skip notification IPC during native burn-in since Kotlin updates
          // the foreground notification directly during burn progress.
          if (subProgress.phase != DownloadPhase.burningSubtitles) {
            final nowMs = DateTime.now().millisecondsSinceEpoch;
            if (lastNotifiedPhase != subProgress.phase ||
                nowMs - lastNotifyMs >= 450) {
              lastNotifiedPhase = subProgress.phase;
              lastNotifyMs = nowMs;
              unawaited(
                _dataSource
                    .updateSubtitleProgress(
                      jobId: job.jobId,
                      phase: subProgress.phase,
                      stageProgress: subProgress.progressFraction,
                      message: subProgress.message,
                    )
                    .catchError((_) {}),
              );
            }
          }
        },
      );

      // Give native EventChannel one event-loop turn if Kotlin emitted Completed.
      await Future<void>.delayed(const Duration(milliseconds: 20));
      if (!job.terminalReceived &&
          !job.cancelRequested &&
          !_progressController.isClosed) {
        final finalFile = File(result.outputPath);
        final finalBytes = await finalFile.exists()
            ? await finalFile.length()
            : downloadedBytes;
        _progressController.add(
          DownloadProgressEvent(
            jobId: job.jobId,
            phase: DownloadPhase.completed,
            downloadedBytes: finalBytes,
            totalBytes: finalBytes,
            isTotalEstimated: false,
            etaSeconds: 0,
            stageProgress: 1.0,
            outputPath: result.outputPath,
            message: result.statusMessage,
          ),
        );
      }
      _trackedJobs.remove(job.jobId);
    } catch (err) {
      if (job.cancelRequested) {
        if (!job.terminalReceived && !_progressController.isClosed) {
          _progressController.add(
            DownloadProgressEvent(
              jobId: job.jobId,
              phase: DownloadPhase.canceled,
              downloadedBytes: downloadedBytes,
              totalBytes: downloadedBytes,
              isTotalEstimated: false,
              outputPath: stagedVideoPath,
              message:
                  'Subtitle generation canceled. Downloaded video was preserved.',
            ),
          );
        }
        return;
      }

      final errMsg = err.toString().trim();
      var notifiedNativeFailure = false;
      try {
        await _dataSource.failSubtitleJob(jobId: job.jobId, message: errMsg);
        notifiedNativeFailure = true;
      } catch (_) {}

      await Future<void>.delayed(const Duration(milliseconds: 20));
      if ((!notifiedNativeFailure || !job.terminalReceived) &&
          !_progressController.isClosed) {
        _progressController.add(
          DownloadProgressEvent(
            jobId: job.jobId,
            phase: DownloadPhase.failed,
            downloadedBytes: downloadedBytes,
            totalBytes: downloadedBytes,
            isTotalEstimated: false,
            outputPath: stagedVideoPath,
            message: errMsg,
          ),
        );
      }
    }
  }

  bool _requestIsAudioOnly({
    required String normalizedUrl,
    required String originalUrl,
    required DownloadFormatSelection selection,
  }) {
    if (selection.kind == DownloadSelectionKind.videoAndAudio) return false;
    final fid = selection.formatId?.trim();
    if (fid == null || fid.isEmpty) return false;
    final repo = _inspectionRepository;
    if (repo == null) return false;
    return repo.isRegisteredAudioOnlyFormat(normalizedUrl, fid) ||
        repo.isRegisteredAudioOnlyFormat(originalUrl, fid);
  }

  Future<void> dispose() async {
    await _nativeSubscription?.cancel();
    _nativeSubscription = null;
    await _progressController.close();
  }
}
