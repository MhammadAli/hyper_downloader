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
      child: _SubtitleSettingsDialog(initialSettings: cubit.state.settings),
    ),
  );
}

class _SubtitleSettingsDialog extends StatefulWidget {
  final SubtitleSettings initialSettings;

  const _SubtitleSettingsDialog({required this.initialSettings});

  @override
  State<_SubtitleSettingsDialog> createState() =>
      _SubtitleSettingsDialogState();
}

class _SubtitleSettingsDialogState extends State<_SubtitleSettingsDialog> {
  late SubtitleEnginePreference _engine;
  late bool _useCustomKeys;
  late final TextEditingController _proxyUrlController;
  late final TextEditingController _groqKeyController;
  late final TextEditingController _geminiKeyController;
  bool _obscureGroq = true;
  bool _obscureGemini = true;
  String? _proxyUrlError;

  @override
  void initState() {
    super.initState();
    _engine = widget.initialSettings.enginePreference;
    _useCustomKeys = widget.initialSettings.useCustomApiKeys;
    _proxyUrlController = TextEditingController(
      text: widget.initialSettings.freeProxyBaseUrl,
    );
    _groqKeyController = TextEditingController(
      text: widget.initialSettings.customGroqApiKey,
    );
    _geminiKeyController = TextEditingController(
      text: widget.initialSettings.customGeminiApiKey,
    );
  }

  @override
  void dispose() {
    _proxyUrlController.dispose();
    _groqKeyController.dispose();
    _geminiKeyController.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final proxyText = _proxyUrlController.text.trim();
    if (proxyText.isNotEmpty) {
      final parsed = Uri.tryParse(proxyText);
      final validScheme =
          parsed != null &&
          (parsed.scheme == 'http' || parsed.scheme == 'https') &&
          parsed.host.trim().isNotEmpty;
      if (!validScheme) {
        setState(() {
          _proxyUrlError =
              'Enter a valid http:// or https:// URL (paste API keys under Custom API Keys below).';
        });
        return;
      }
    }
    if (_proxyUrlError != null) {
      setState(() => _proxyUrlError = null);
    }

    final updated = SubtitleSettings(
      enginePreference: _engine,
      freeProxyBaseUrl: proxyText,
      useCustomApiKeys: _useCustomKeys,
      customGroqApiKey: _groqKeyController.text.trim(),
      customGeminiApiKey: _geminiKeyController.text.trim(),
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
          Text('Subtitle & API Settings'),
        ],
      ),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 500),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'Transcription Engine',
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
                    label: Text('Cloud (Groq)'),
                  ),
                  ButtonSegment(
                    value: SubtitleEnginePreference.localOffline,
                    label: Text('Offline (Local)'),
                  ),
                ],
                selected: {_engine},
                onSelectionChanged: (sel) {
                  if (sel.isNotEmpty) {
                    setState(() => _engine = sel.first);
                  }
                },
              ),
              const SizedBox(height: 16),
              TextField(
                key: const Key('proxy_url_field'),
                controller: _proxyUrlController,
                onChanged: (_) {
                  if (_proxyUrlError != null) {
                    setState(() => _proxyUrlError = null);
                  }
                },
                decoration: InputDecoration(
                  labelText: 'Free Proxy URL (Optional)',
                  hintText: 'https://your-worker.workers.dev',
                  helperText:
                      'Optional Cloudflare Worker URL (https://...) for sharing without exposing your keys (15-min cap). Leave empty when using Custom API Keys below.',
                  helperMaxLines: 3,
                  errorText: _proxyUrlError,
                  errorMaxLines: 2,
                  border: const OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 14),
              SwitchListTile(
                key: const Key('custom_api_keys_switch'),
                contentPadding: EdgeInsets.zero,
                value: _useCustomKeys,
                onChanged: (val) => setState(() => _useCustomKeys = val),
                title: const Text('Use Custom API Keys'),
                subtitle: const Text(
                  'Removes the 15-minute video limit and calls APIs directly from your device.',
                ),
              ),
              if (_useCustomKeys) ...[
                const SizedBox(height: 10),
                TextField(
                  key: const Key('groq_api_key_field'),
                  controller: _groqKeyController,
                  obscureText: _obscureGroq,
                  decoration: InputDecoration(
                    labelText: 'Groq API Key (Whisper large-v3)',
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
                    labelText: 'Gemini API Key (Optional, Arabic Translation)',
                    hintText: 'AIza...',
                    helperText:
                        'Free at aistudio.google.com · No credit card · Falls back to Groq LLM if empty',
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
                'Keys are stored locally on your device only.',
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
