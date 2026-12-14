import 'dart:convert';
import 'dart:io';

import 'package:hyper_download_client/domain/entities/subtitle_settings.dart';

/// Atomic JSON persistence for [SubtitleSettings] under `%LOCALAPPDATA%\HyperDownload\`,
/// app-private `filesDir` on Android (via [directoryOverride]), or `$HOME/.hyperdownload`.
class JsonSubtitleSettingsLocalDataSource {
  static const String settingsFilename = 'subtitle_settings.json';
  static const String envProxyUrlKey = 'HYPERDL_SUBTITLE_PROXY_URL';
  static const String envDefaultGroqKey = 'HYPERDL_DEFAULT_GROQ_API_KEY';
  static const String envDefaultGeminiKey = 'HYPERDL_DEFAULT_GEMINI_API_KEY';
  static const String _compiledProxyUrl = String.fromEnvironment(
    envProxyUrlKey,
  );
  static const String _compiledDefaultGroqKey = String.fromEnvironment(
    envDefaultGroqKey,
  );
  static const String _compiledDefaultGeminiKey = String.fromEnvironment(
    envDefaultGeminiKey,
  );

  final Directory? directoryOverride;
  final String defaultGroqApiKey;
  final String defaultGeminiApiKey;
  final String defaultProxyBaseUrl;

  const JsonSubtitleSettingsLocalDataSource({
    this.directoryOverride,
    this.defaultGroqApiKey = '',
    this.defaultGeminiApiKey = '',
    this.defaultProxyBaseUrl = '',
  });

  Directory resolveSettingsDirectory() {
    if (directoryOverride != null) return directoryOverride!;
    final sep = Platform.pathSeparator;
    if (Platform.isWindows) {
      final localAppData = Platform.environment['LOCALAPPDATA']?.trim();
      if (localAppData != null && localAppData.isNotEmpty) {
        return Directory('$localAppData${sep}HyperDownload');
      }
    }
    if (Platform.isAndroid) {
      return Directory('${Directory.systemTemp.path}${sep}hyperdownload_config');
    }
    final home =
        Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'];
    if (home != null && home.trim().isNotEmpty) {
      return Directory('${home.trim()}$sep.hyperdownload');
    }
    return Directory('${Directory.current.path}${sep}config');
  }

  Future<SubtitleSettings> load() async {
    final resolvedProxy = _resolveDefault(
      envKey: envProxyUrlKey,
      compiledValue: _compiledProxyUrl,
      fallbackValue: defaultProxyBaseUrl,
    );
    final resolvedDefaultGroq = _resolveDefault(
      envKey: envDefaultGroqKey,
      compiledValue: _compiledDefaultGroqKey,
      fallbackValue: defaultGroqApiKey,
    );
    final resolvedDefaultGemini = _resolveDefault(
      envKey: envDefaultGeminiKey,
      compiledValue: _compiledDefaultGeminiKey,
      fallbackValue: defaultGeminiApiKey,
    );
    final dir = resolveSettingsDirectory();
    final file = File(
      '${dir.path}${Platform.pathSeparator}$settingsFilename',
    );
    if (!await file.exists()) {
      return SubtitleSettings(
        freeProxyBaseUrl: resolvedProxy,
        defaultGroqApiKey: resolvedDefaultGroq,
        defaultGeminiApiKey: resolvedDefaultGemini,
      );
    }

    try {
      final raw = await file.readAsString();
      final decoded = jsonDecode(raw);
      if (decoded is! Map) {
        return SubtitleSettings(
          freeProxyBaseUrl: resolvedProxy,
          defaultGroqApiKey: resolvedDefaultGroq,
          defaultGeminiApiKey: resolvedDefaultGemini,
        );
      }
      final loaded = SubtitleSettings.fromJson(
        Map<String, dynamic>.from(decoded),
      );
      return loaded.copyWith(
        freeProxyBaseUrl: loaded.hasProxyUrl
            ? loaded.freeProxyBaseUrl
            : resolvedProxy,
        defaultGroqApiKey: resolvedDefaultGroq,
        defaultGeminiApiKey: resolvedDefaultGemini,
      );
    } catch (_) {
      return SubtitleSettings(
        freeProxyBaseUrl: resolvedProxy,
        defaultGroqApiKey: resolvedDefaultGroq,
        defaultGeminiApiKey: resolvedDefaultGemini,
      );
    }
  }

  static String _resolveDefault({
    required String envKey,
    required String compiledValue,
    required String fallbackValue,
  }) {
    final runtime = Platform.environment[envKey]?.trim() ?? '';
    if (runtime.isNotEmpty) return runtime;
    final compiled = compiledValue.trim();
    if (compiled.isNotEmpty) return compiled;
    return fallbackValue.trim();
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
