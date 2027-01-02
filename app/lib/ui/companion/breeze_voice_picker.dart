import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;

import '../../companion/companion_voice.dart';
import '../../companion/companion_voice_source.dart';
import '../../l10n/l10n.dart';

/// Saved voice names stay on this page. Only the chosen ID is persisted.
class BreezeVoicePicker extends ConsumerStatefulWidget {
  const BreezeVoicePicker({super.key, required this.apiKey, required this.selected, required this.onSelected});

  final String apiKey;
  final String selected;
  final ValueChanged<String> onSelected;

  @override
  ConsumerState<BreezeVoicePicker> createState() => _BreezeVoicePickerState();
}

class _BreezeVoicePickerState extends ConsumerState<BreezeVoicePicker> {
  http.Client? _client;
  final _voices = <String, String>{};
  String? _next;
  bool _loaded = false;
  bool _failed = false;

  @override
  void didUpdateWidget(BreezeVoicePicker oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.apiKey == oldWidget.apiKey) return;
    _client?.close();
    _client = null;
    _voices.clear();
    _loaded = _failed = false;
    _next = null;
  }

  @override
  void dispose() {
    _client?.close();
    super.dispose();
  }

  Future<void> _load() async {
    final client = ref.read(companionVoiceClientProvider)();
    setState(() {
      _client = client;
      _failed = false;
    });
    try {
      final result = await fetchBreezeVoices(client, widget.apiKey, next: _next);
      if (!mounted || _client != client) return;
      _voices.addAll(result.names);
      _next = result.next;
      _loaded = true;
    } catch (_) {
      if (mounted && _client == client) _failed = true;
    } finally {
      if (mounted && _client == client) {
        client.close();
        setState(() => _client = null);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        for (final voice in _voices.entries)
          ChoiceChip(
            label: Text(voice.value, overflow: TextOverflow.ellipsis),
            tooltip: voice.key,
            selected: widget.selected == voice.key,
            onSelected: (_) => widget.onSelected(voice.key),
          ),
        if (_failed) Text(l10n.speechVoiceBreezeError),
        if (_loaded && _voices.isEmpty) Text(l10n.speechVoiceBreezeEmpty),
        if (_client != null)
          const SizedBox.square(dimension: 20, child: CircularProgressIndicator(strokeWidth: 2))
        else if (!_loaded || _next != null)
          TextButton(
            onPressed: widget.apiKey.isEmpty ? null : _load,
            child: Text(
              _failed
                  ? l10n.commonRetry
                  : _loaded
                  ? l10n.commonMore
                  : l10n.speechVoiceBreezeLoad,
            ),
          ),
      ],
    );
  }
}
