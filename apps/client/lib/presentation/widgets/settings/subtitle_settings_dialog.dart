import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:hyper_download_client/domain/entities/subtitle_settings.dart';
import 'package:hyper_download_client/presentation/cubits/subtitle_settings_cubit.dart';

Future<void> showSubtitleSettingsDialog(BuildContext context) async {
  final cubit = context.read<SubtitleSettingsCubit>();
  await cubit.initialize();
  if (!context.mounted) return;
  return showDialog<void>(
    context: context,
    builder: (dialogContext) => BlocProvider.value(
      value: cubit,
      child: _SubtitleSettingsDialog(
        initialSettings: cubit.state.settings,
        supportsOfflineMode: cubit.supportsOfflineMode,
      ),
    ),
  );
}

class _SubtitleSettingsDialog extends StatefulWidget {
  final SubtitleSettings initialSettings;
  final bool supportsOfflineMode;

  const _SubtitleSettingsDialog({
    required this.initialSettings,
    required this.supportsOfflineMode,
  });

  @override
  State<_SubtitleSettingsDialog> createState() =>
      _SubtitleSettingsDialogState();
}

class _SubtitleSettingsDialogState extends State<_SubtitleSettingsDialog> {
  late SubtitleEnginePreference _engine;
  late bool _useCustomKeys;
  late final TextEditingController _groqKeyController;
  late final TextEditingController _geminiKeyController;
  bool _obscureGroq = true;
  bool _obscureGemini = true;

  @override
  void initState() {
    super.initState();
    _engine = !widget.supportsOfflineMode &&
            widget.initialSettings.enginePreference ==
                SubtitleEnginePreference.localOffline
        ? SubtitleEnginePreference.cloud
        : widget.initialSettings.enginePreference;
    _useCustomKeys = widget.initialSettings.useCustomApiKeys;
    _groqKeyController = TextEditingController(
      text: widget.initialSettings.customGroqApiKey,
    );
    _geminiKeyController = TextEditingController(
      text: widget.initialSettings.customGeminiApiKey,
    );
  }

  @override
  void dispose() {
    _groqKeyController.dispose();
    _geminiKeyController.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final updated = SubtitleSettings(
      enginePreference: _engine,
      freeProxyBaseUrl: widget.initialSettings.freeProxyBaseUrl,
      useCustomApiKeys: _useCustomKeys,
      customGroqApiKey: _groqKeyController.text.trim(),
      customGeminiApiKey: _geminiKeyController.text.trim(),
      defaultGroqApiKey: widget.initialSettings.defaultGroqApiKey,
      defaultGeminiApiKey: widget.initialSettings.defaultGeminiApiKey,
    );
    final ok = await context.read<SubtitleSettingsCubit>().saveSettings(updated);
    if (ok && mounted) {
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final isSaving = context.select(
      (SubtitleSettingsCubit c) => c.state.isSaving,
    );

    return AlertDialog(
      key: const Key('subtitle_settings_dialog'),
      title: const Row(
        children: [
          Icon(Icons.tune_rounded, size: 22),
          SizedBox(width: 10),
          Expanded(
            child: Text(
              'Subtitle Settings',
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 500),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (widget.supportsOfflineMode) ...[
                Text(
                  'Subtitle Mode',
                  style: textTheme.labelLarge?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 8),
                SegmentedButton<SubtitleEnginePreference>(
                  key: const Key('engine_preference_selector'),
                  segments: const [
                    ButtonSegment(
                      value: SubtitleEnginePreference.auto,
                      label: Text('Auto'),
                    ),
                    ButtonSegment(
                      value: SubtitleEnginePreference.cloud,
                      label: Text('Online'),
                    ),
                    ButtonSegment(
                      value: SubtitleEnginePreference.localOffline,
                      label: Text('Offline'),
                    ),
                  ],
                  selected: {_engine},
                  onSelectionChanged: (sel) {
                    if (sel.isNotEmpty) {
                      setState(() => _engine = sel.first);
                    }
                  },
                ),
                const SizedBox(height: 14),
              ],
              SwitchListTile(
                key: const Key('custom_api_keys_switch'),
                contentPadding: EdgeInsets.zero,
                value: _useCustomKeys,
                onChanged: (val) => setState(() => _useCustomKeys = val),
                title: const Text('Use My Own Keys'),
                subtitle: Text(
                  widget.initialSettings.hasBuiltInDefaultKeys
                      ? 'Optional: replace the built-in keys with your own.'
                      : 'Removes the 15-minute video limit for longer videos.',
                ),
              ),
              if (_useCustomKeys) ...[
                const SizedBox(height: 10),
                TextField(
                  key: const Key('groq_api_key_field'),
                  controller: _groqKeyController,
                  obscureText: _obscureGroq,
                  decoration: InputDecoration(
                    labelText: 'Groq Key (Speech Recognition)',
                    hintText: 'gsk_...',
                    helperText: 'Free at console.groq.com · No credit card',
                    border: const OutlineInputBorder(),
                    suffixIcon: IconButton(
                      icon: Icon(
                        _obscureGroq
                            ? Icons.visibility_outlined
                            : Icons.visibility_off_outlined,
                      ),
                      onPressed: () =>
                          setState(() => _obscureGroq = !_obscureGroq),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  key: const Key('gemini_api_key_field'),
                  controller: _geminiKeyController,
                  obscureText: _obscureGemini,
                  decoration: InputDecoration(
                    labelText: 'Gemini Key (Optional · Arabic Translation)',
                    hintText: 'AQ... or AIza...',
                    helperText:
                        'Free at aistudio.google.com · No credit card · Optional',
                    helperMaxLines: 2,
                    border: const OutlineInputBorder(),
                    suffixIcon: IconButton(
                      icon: Icon(
                        _obscureGemini
                            ? Icons.visibility_outlined
                            : Icons.visibility_off_outlined,
                      ),
                      onPressed: () =>
                          setState(() => _obscureGemini = !_obscureGemini),
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 8),
              Text(
                'Saved privately on your device only.',
                style: textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: isSaving ? null : () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          key: const Key('save_subtitle_settings_button'),
          onPressed: isSaving ? null : _save,
          child: isSaving
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Text('Save'),
        ),
      ],
    );
  }
}
