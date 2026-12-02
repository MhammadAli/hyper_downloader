import 'package:hyper_download_client/domain/entities/subtitle_settings.dart';

/// Persistence contract for loading and saving subtitle engine & API key preferences.
abstract interface class SubtitleSettingsRepository {
  Future<SubtitleSettings> load();

  Future<void> save(SubtitleSettings settings);
}
