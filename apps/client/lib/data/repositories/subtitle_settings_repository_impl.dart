import 'package:hyper_download_client/data/datasources/local/json_subtitle_settings_local_datasource.dart';
import 'package:hyper_download_client/domain/entities/subtitle_settings.dart';
import 'package:hyper_download_client/domain/repositories/subtitle_settings_repository.dart';

class SubtitleSettingsRepositoryImpl implements SubtitleSettingsRepository {
  final JsonSubtitleSettingsLocalDataSource _localDataSource;

  const SubtitleSettingsRepositoryImpl(this._localDataSource);

  @override
  Future<SubtitleSettings> load() => _localDataSource.load();

  @override
  Future<void> save(SubtitleSettings settings) =>
      _localDataSource.save(settings);
}
