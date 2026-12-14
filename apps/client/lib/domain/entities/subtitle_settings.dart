import 'package:equatable/equatable.dart';

/// Controls whether subtitle transcription prefers Cloud, Local Offline, or Auto.
enum SubtitleEnginePreference { auto, cloud, localOffline }

/// Persistent user preferences for cloud/local subtitle transcription and translation.
class SubtitleSettings extends Equatable {
  /// Generous 15-minute duration cap for built-in Free Proxy mode.
  static const int defaultFreeProxyMaxDurationSeconds = 900;

  final SubtitleEnginePreference enginePreference;
  final String freeProxyBaseUrl;
  final bool useCustomApiKeys;
  final String customGroqApiKey;
  final String customGeminiApiKey;
  final String defaultGroqApiKey;
  final String defaultGeminiApiKey;

  const SubtitleSettings({
    this.enginePreference = SubtitleEnginePreference.auto,
    this.freeProxyBaseUrl = '',
    this.useCustomApiKeys = false,
    this.customGroqApiKey = '',
    this.customGeminiApiKey = '',
    this.defaultGroqApiKey = '',
    this.defaultGeminiApiKey = '',
  });

  bool get hasCustomGroqKey =>
      useCustomApiKeys && customGroqApiKey.trim().isNotEmpty;

  bool get hasCustomGeminiKey =>
      useCustomApiKeys && customGeminiApiKey.trim().isNotEmpty;

  bool get hasDefaultGroqKey => defaultGroqApiKey.trim().isNotEmpty;

  bool get hasDefaultGeminiKey => defaultGeminiApiKey.trim().isNotEmpty;

  bool get hasBuiltInDefaultKeys => hasDefaultGroqKey || hasDefaultGeminiKey;

  String get effectiveGroqApiKey =>
      hasCustomGroqKey ? customGroqApiKey.trim() : defaultGroqApiKey.trim();

  String get effectiveGeminiApiKey => hasCustomGeminiKey
      ? customGeminiApiKey.trim()
      : (hasCustomGroqKey ? '' : defaultGeminiApiKey.trim());

  bool get hasProxyUrl => freeProxyBaseUrl.trim().isNotEmpty;

  bool get hasCloudTranscriptionConfig =>
      hasCustomGroqKey || hasDefaultGroqKey || hasProxyUrl;

  bool get hasCloudTranslationConfig =>
      hasCustomGeminiKey ||
      hasCustomGroqKey ||
      hasDefaultGeminiKey ||
      hasDefaultGroqKey ||
      hasProxyUrl;

  bool get isDurationRestricted =>
      !hasCustomGroqKey && !hasDefaultGroqKey && hasProxyUrl;

  SubtitleSettings copyWith({
    SubtitleEnginePreference? enginePreference,
    String? freeProxyBaseUrl,
    bool? useCustomApiKeys,
    String? customGroqApiKey,
    String? customGeminiApiKey,
    String? defaultGroqApiKey,
    String? defaultGeminiApiKey,
  }) {
    return SubtitleSettings(
      enginePreference: enginePreference ?? this.enginePreference,
      freeProxyBaseUrl: freeProxyBaseUrl ?? this.freeProxyBaseUrl,
      useCustomApiKeys: useCustomApiKeys ?? this.useCustomApiKeys,
      customGroqApiKey: customGroqApiKey ?? this.customGroqApiKey,
      customGeminiApiKey: customGeminiApiKey ?? this.customGeminiApiKey,
      defaultGroqApiKey: defaultGroqApiKey ?? this.defaultGroqApiKey,
      defaultGeminiApiKey: defaultGeminiApiKey ?? this.defaultGeminiApiKey,
    );
  }

  Map<String, dynamic> toJson() => {
    'engine_preference': switch (enginePreference) {
      SubtitleEnginePreference.auto => 'auto',
      SubtitleEnginePreference.cloud => 'cloud',
      SubtitleEnginePreference.localOffline => 'local_offline',
    },
    'free_proxy_base_url': freeProxyBaseUrl,
    'use_custom_api_keys': useCustomApiKeys,
    'custom_groq_api_key': customGroqApiKey,
    'custom_gemini_api_key': customGeminiApiKey,
  };

  factory SubtitleSettings.fromJson(Map<String, dynamic> json) {
    final rawEngine = json['engine_preference']?.toString().trim();
    final engine = switch (rawEngine) {
      'cloud' => SubtitleEnginePreference.cloud,
      'local_offline' => SubtitleEnginePreference.localOffline,
      _ => SubtitleEnginePreference.auto,
    };
    return SubtitleSettings(
      enginePreference: engine,
      freeProxyBaseUrl: json['free_proxy_base_url']?.toString() ?? '',
      useCustomApiKeys: json['use_custom_api_keys'] == true,
      customGroqApiKey: json['custom_groq_api_key']?.toString() ?? '',
      customGeminiApiKey: json['custom_gemini_api_key']?.toString() ?? '',
    );
  }

  @override
  List<Object?> get props => [
    enginePreference,
    freeProxyBaseUrl,
    useCustomApiKeys,
    customGroqApiKey,
    customGeminiApiKey,
    defaultGroqApiKey,
    defaultGeminiApiKey,
  ];
}
