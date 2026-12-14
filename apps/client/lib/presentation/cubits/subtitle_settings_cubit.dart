import 'package:bloc/bloc.dart';
import 'package:equatable/equatable.dart';
import 'package:hyper_download_client/domain/entities/subtitle_settings.dart';
import 'package:hyper_download_client/domain/repositories/subtitle_settings_repository.dart';

class SubtitleSettingsState extends Equatable {
  final SubtitleSettings settings;
  final bool isLoading;
  final bool isSaving;
  final String? errorMessage;

  const SubtitleSettingsState({
    this.settings = const SubtitleSettings(),
    this.isLoading = false,
    this.isSaving = false,
    this.errorMessage,
  });

  SubtitleSettingsState copyWith({
    SubtitleSettings? settings,
    bool? isLoading,
    bool? isSaving,
    String? errorMessage,
    bool clearError = false,
  }) {
    return SubtitleSettingsState(
      settings: settings ?? this.settings,
      isLoading: isLoading ?? this.isLoading,
      isSaving: isSaving ?? this.isSaving,
      errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
    );
  }

  @override
  List<Object?> get props => [settings, isLoading, isSaving, errorMessage];
}

class SubtitleSettingsCubit extends Cubit<SubtitleSettingsState> {
  final SubtitleSettingsRepository _repository;
  final bool supportsOfflineMode;

  SubtitleSettingsCubit(
    this._repository, {
    this.supportsOfflineMode = true,
  }) : super(const SubtitleSettingsState());

  Future<void> initialize() async {
    emit(state.copyWith(isLoading: true, clearError: true));
    try {
      final loaded = await _repository.load();
      if (isClosed) return;
      emit(state.copyWith(settings: loaded, isLoading: false));
    } catch (err) {
      if (isClosed) return;
      emit(state.copyWith(isLoading: false, errorMessage: err.toString()));
    }
  }

  Future<bool> saveSettings(SubtitleSettings updated) async {
    emit(state.copyWith(isSaving: true, clearError: true));
    try {
      await _repository.save(updated);
      if (isClosed) return false;
      emit(state.copyWith(settings: updated, isSaving: false));
      return true;
    } catch (err) {
      if (isClosed) return false;
      emit(state.copyWith(isSaving: false, errorMessage: err.toString()));
      return false;
    }
  }
}
