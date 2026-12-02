import 'dart:convert';
import 'dart:io';

import 'package:hyper_download_client/domain/entities/subtitle_settings.dart';

/// Atomic JSON persistence for [SubtitleSettings] under `%LOCALAPPDATA%\HyperDownload\`
/// (or `$HOME/.config/HyperDownload` on non-Windows hosts).
class JsonSubtitleSettingsLocalDataSource {
  static const String settingsFilename = 'subtitle_settings.json';
  static const String envProxyUrlKey = 'HYPERDL_SUBTITLE_PROXY_URL';
  static const String _compiledProxyUrl = String.fromEnvironment(
    envProxyUrlKey,
  );

  final Directory? directoryOverride;

  const JsonSubtitleSettingsLocalDataSource({this.directoryOverride});

  Directory resolveSettingsDirectory() {
    if (directoryOverride != null) return directoryOverride!;
    final sep = Platform.pathSeparator;
    if (Platform.isWindows) {
      final localAppData = Platform.environment['LOCALAPPDATA']?.trim();
      if (localAppData != null && localAppData.isNotEmpty) {
        return Directory('$localAppData${sep}HyperDownload');
      }
    }
    final home =
        Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'];
    if (home != null && home.trim().isNotEmpty) {
      return Directory('${home.trim()}$sep.hyperdownload');
    }
    return Directory('${Directory.current.path}${sep}config');
  }

  Future<SubtitleSettings> load() async {
    final runtimeProxy = Platform.environment[envProxyUrlKey]?.trim() ?? '';
    final envProxy = runtimeProxy.isNotEmpty
        ? runtimeProxy
        : _compiledProxyUrl.trim();
    final dir = resolveSettingsDirectory();
    final file = File(
      '${dir.path}${Platform.pathSeparator}$settingsFilename',
    );
    if (!await file.exists()) {
      return SubtitleSettings(freeProxyBaseUrl: envProxy);
    }

    try {
      final raw = await file.readAsString();
      final decoded = jsonDecode(raw);
      if (decoded is! Map) {
        return SubtitleSettings(freeProxyBaseUrl: envProxy);
      }
      final loaded = SubtitleSettings.fromJson(
        Map<String, dynamic>.from(decoded),
      );
      if (!loaded.hasProxyUrl && envProxy.isNotEmpty) {
        return loaded.copyWith(freeProxyBaseUrl: envProxy);
      }
      return loaded;
    } catch (_) {
      return SubtitleSettings(freeProxyBaseUrl: envProxy);
    }
  }

  Future<void> save(SubtitleSettings settings) async {
    final dir = resolveSettingsDirectory();
    await dir.create(recursive: true);
    final sep = Platform.pathSeparator;
    final target = File('${dir.path}$sep$settingsFilename');
    final temp = File('${dir.path}$sep$settingsFilename.tmp');
    const encoder = JsonEncoder.withIndent('  ');
    await temp.writeAsString(encoder.convert(settings.toJson()), flush: true);
    if (await target.exists()) {
      try {
        await target.delete();
      } catch (_) {}
    }
    await temp.rename(target.path);
  }
}
