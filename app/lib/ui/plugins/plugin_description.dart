import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../diagnostics/secret_mask.dart';
import '../../l10n/l10n.dart';
import '../../state/cot_translation_state.dart';
import '../../state/engine_error_text.dart';
import '../../state/hosts_state.dart';
import '../theme/app_icons.dart';

/// A plugin can describe itself but can't request a paid translation.
class PluginDescription extends ConsumerWidget {
  const PluginDescription(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final style = Theme.of(context).textTheme.bodyMedium?.copyWith(height: 1.7);
    final limits = ref.watch(cotTranslationProvider).asData?.value;
    final translate = ref.watch(reasoningTranslatorProvider);
    if (limits == null || translate == null || text.trim().isEmpty) return SelectableText(text, style: style);
    final host = ref.watch(activeHostProvider);
    final target = limits.targetFor(Localizations.localeOf(context).languageCode);
    final provider = limits.provider;
    final l10n = context.l10n;
    final label = switch (provider) {
      'deepseek-account' => l10n.engineTranslationAccountPaid,
      'deepseek-official' => l10n.engineTranslationApiPaid,
      'bing' => 'Bing',
      'google' => 'Google',
      _ => provider,
    };
    final scope = jsonEncode([host.kind.name, host.id, provider, target, text]);
    final key = 'plugin.translation.${sha256.convert(utf8.encode(scope))}';
    return _Translation(
      cacheKey: key,
      original: text,
      style: style,
      provider: label,
      translate: translate,
      limits: CotTranslationLimits(maxTextChars: limits.maxTextChars, provider: provider, targetLanguage: target),
    );
  }
}

class _Translation extends StatefulWidget {
  _Translation({
    required this.cacheKey,
    required this.original,
    required this.style,
    required this.provider,
    required this.translate,
    required this.limits,
  }) : super(key: ValueKey(cacheKey));

  final String cacheKey;
  final String original;
  final TextStyle? style;
  final String provider;
  final ReasoningTranslator translate;
  final CotTranslationLimits limits;

  @override
  State<_Translation> createState() => _TranslationState();
}

class _TranslationState extends State<_Translation> {
  // Avoid charging again for completed paragraphs after a partial failure.
  final _parts = <String, String>{};
  String? _translated;
  String? _error;
  bool _showOriginal = false;
  bool _loading = true;
  bool _pending = false;

  @override
  void initState() {
    super.initState();
    unawaited(_restore());
  }

  Future<void> _restore() async {
    String? saved;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!mounted) return;
      saved = prefs.getString(widget.cacheKey);
    } catch (_) {
      // A cache miss leaves manual translation available.
    }
    if (!mounted) return;
    setState(() {
      _translated = saved;
      _loading = false;
    });
  }

  Future<void> _translate() async {
    setState(() {
      _pending = true;
      _error = null;
    });
    final translate = widget.translate;
    final limits = widget.limits;
    final out = StringBuffer();
    try {
      final source = maskSecrets(widget.original);
      for (final part in reasoningFragments(source, running: false, maxTextChars: limits.maxTextChars)) {
        var text = part.text;
        if (part.complete && text.trim().isNotEmpty) {
          text = _parts[part.text] ?? await translate(text, limits: limits);
          if (!mounted) return;
          if (text.trim().isEmpty) throw const FormatException();
          _parts[part.text] = text;
        }
        out.write(text);
        out.write(part.suffix);
      }
    } catch (error) {
      if (!mounted) return;
      final l10n = context.l10n;
      setState(() {
        _pending = false;
        _error = switch (error) {
          DshHttpException(:final statusCode) => '${l10n.chatTranslationUnavailable} · HTTP $statusCode',
          TimeoutException() => l10n.workshopErrorTimeout,
          _ => engineErrorReason(error) ?? l10n.chatTranslationUnavailable,
        };
      });
      return;
    }
    _parts.clear();
    final key = widget.cacheKey;
    final text = out.toString();
    setState(() {
      _pending = false;
      _translated = text;
    });
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(key, text);
    } catch (_) {
      // Keep the completed translation visible even if local storage is full.
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final translated = _translated != null;
    final String label;
    final VoidCallback? onPressed;
    if (_pending) {
      label = l10n.chatTranslating;
      onPressed = null;
    } else if (translated) {
      label = _showOriginal ? l10n.chatViewTranslation : l10n.chatViewOriginal;
      onPressed = () => setState(() => _showOriginal = !_showOriginal);
    } else {
      label = _error != null ? l10n.commonRetry : l10n.chatTranslate;
      onPressed = _translate;
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SelectableText(!_showOriginal && translated ? _translated! : widget.original, style: widget.style),
        if (!_loading)
          Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              TextButton.icon(icon: const Icon(AppIcons.translate, size: 16), onPressed: onPressed, label: Text(label)),
              Text(widget.provider, style: Theme.of(context).textTheme.bodySmall),
            ],
          ),
        if (_error case final error?) Text(error, style: Theme.of(context).textTheme.bodySmall),
      ],
    );
  }
}
