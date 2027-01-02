// The channel form's models and its connection test. Models are asked of the
// service in one tap (an existing channel is asked with its saved key), then
// picked; a relay that will not list them is typed into by hand, so saving is
// never stuck on /models. The test asks the service, through the Host, whether
// it answers and how fast, right here before anything is saved.
//
// ```
//   模型                           选择  拉取模型
//   ( deepseek-chat ) ( deepseek-reasoner )
//   [ 手动添加模型名，回车添加            ]
//   测试连接                              测试
//   ✓ 128 ms · /models 返回 12 个模型
// ```

import 'dart:async';
import 'dart:convert';

import 'package:dsh_client/dsh_client.dart' hide SettingsSection;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../feel/feel.dart';
import '../../../l10n/l10n.dart';
import '../../../state/model_channels_state.dart';
import '../../common/capsule_chip.dart';
import '../../providers/provider_form_page.dart' show discoveredModelSummary, showModelPicker;
import '../../providers/provider_widgets.dart';
import '../../settings/settings_widgets.dart';
import '../../theme/app_icons.dart';
import '../../theme/theme.dart';
import '../agent_sign_in_page.dart' show AgentRowSpinner;
import 'channel_bits.dart';
import 'channel_draft.dart';

class ChannelModelsSection extends ConsumerStatefulWidget {
  const ChannelModelsSection({
    super.key,
    required this.draft,
    required this.enabled,
    this.channelId,
    this.modelError,
    required this.onModelsEdited,
  });

  final ChannelDraft draft;
  final bool enabled;

  /// The saved channel, whose key the Host uses while none is typed.
  final String? channelId;
  final String? modelError;
  final VoidCallback onModelsEdited;

  @override
  ConsumerState<ChannelModelsSection> createState() => _ChannelModelsSectionState();
}

class _ChannelModelsSectionState extends ConsumerState<ChannelModelsSection> {
  final _typed = TextEditingController();

  /// What the service listed last; null before it was asked.
  ChannelModelCatalog? _listed;
  String? _listFailure;
  var _listing = false;

  ModelChannelTestResult? _probe;
  String? _probeFailure;
  var _probing = false;

  ChannelDraft get _draft => widget.draft;

  @override
  void dispose() {
    _typed.dispose();
    super.dispose();
  }

  /// The key to ask with, or the saved channel's when none is typed.
  ({String? key, String? channelId}) get _credentials {
    final key = _draft.typedKey;
    return (key: key.isEmpty ? null : key, channelId: key.isEmpty ? widget.channelId : null);
  }

  /// Always sent whole: an empty map means none, where null would let the
  /// Host fall back to the saved channel's.
  Map<String, String> get _headers => ChannelDraft.pairsOf(_draft.headers);

  // A host reply belongs to the address and credentials it was asked with.
  Object get _connection => (jsonEncode(_draft.endpointMap), _credentials, _draft.authHeader, jsonEncode(_headers));
  String? get _probeModel => _draft.slotMap['default'] ?? _draft.models.firstOrNull;

  // Editing back to the same address can start a second request before the first returns.
  ({Object source, Object request})? _listedFor;
  ({Object source, Object request})? _testedFor;

  @override
  void didUpdateWidget(ChannelModelsSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    final connection = _connection;
    if (_listedFor != null && _listedFor!.source != connection) {
      _listedFor = null;
      _listing = false;
      _listed = null;
      _listFailure = null;
    }
    if (_testedFor != null && _testedFor!.source != (connection, _probeModel)) {
      _testedFor = null;
      _probing = false;
      _probe = null;
      _probeFailure = null;
    }
  }

  String? get _requestError {
    if (_draft.keyError case final error?) return error;
    if (_draft.badEndpoint != null || (_credentials.key == null && _credentials.channelId == null)) {
      return context.l10n.channelNeedsAddressAndKey;
    }
    return null;
  }

  Future<void> _list() async {
    final source = _listedFor = (source: _connection, request: Object());
    if (_requestError case final error?) {
      setState(() => _listFailure = error);
      return;
    }
    setState(() {
      _listing = true;
      _listed = null;
      _listFailure = null;
    });
    final (:key, :channelId) = _credentials;
    try {
      final listed = await ref
          .read(modelChannelActionsProvider)
          .models(_draft.endpointMap, key: key, channelId: channelId, authHeader: _draft.authHeader, headers: _headers);
      if (!mounted || _listedFor != source) return;
      setState(() {
        _listing = false;
        _listed = listed;
      });
      if (widget.enabled) await _choose();
    } on DshException catch (error) {
      if (mounted && _listedFor == source) {
        setState(() {
          _listing = false;
          _listFailure = error.message;
        });
      }
    }
  }

  Future<void> _choose() async {
    final source = _listedFor;
    final before = _draft.models;
    final details = {..._draft.modelDetails};
    if (_listed case final catalog?) {
      // The latest declaration replaces the old one, even if the service
      // now lists only an ID. Keep saved entries outside this response.
      for (final id in catalog.models) {
        details.remove(id);
      }
      details.addAll(catalog.modelDetails);
    }
    final chosen = await showModelPicker(
      context,
      // What was typed by hand stays choosable.
      candidates: [
        for (final id in {...before, ...?_listed?.models}) details[id] ?? DiscoveredModel(id: id),
      ],
      added: const {},
      picked: {...before},
      unlisted: _listed == null ? const {} : before.toSet().difference(_listed!.models.toSet()),
      confirmLabel: context.l10n.modelChannelModelsUse,
    );
    if (chosen == null || !mounted || !widget.enabled || source != _listedFor) return;
    final ids = [for (final model in chosen.models) model.id];
    // What was chosen before keeps its place, so the default stays first.
    _draft.edit(() {
      _draft.models = [...before.where(ids.contains), ...ids.where((id) => !before.contains(id))];
      _draft.modelDetails = {for (final id in ids) id: ?details[id]};
      final primary = _draft.slotMap['default'];
      if (before.contains(primary) && !ids.contains(primary)) _draft.slots['default']!.clear();
    });
    widget.onModelsEdited();
  }

  void _addTyped() {
    final names = {
      for (final part in _typed.text.split(RegExp(r'[,，\s]+')))
        if (part.isNotEmpty && !_draft.models.contains(part)) part,
    };
    _typed.clear();
    if (names.isEmpty) return;
    Feel.tick();
    _draft.edit(() => _draft.models = [..._draft.models, ...names]);
    widget.onModelsEdited();
  }

  Future<void> _test() async {
    final l10n = context.l10n;
    final source = _testedFor = (source: (_connection, _probeModel), request: Object());
    final endpoint = _draft.endpoints.where((e) => e.url.text.trim().isNotEmpty || e.protocol == 'gemini').firstOrNull;
    final error = _requestError;
    if (endpoint == null || error != null) {
      setState(() {
        _probe = null;
        _probeFailure = error ?? l10n.channelNeedsAddressAndKey;
      });
      return;
    }
    setState(() {
      _probing = true;
      _probe = null;
      _probeFailure = null;
    });
    final (:key, :channelId) = _credentials;
    try {
      final result = await ref
          .read(modelChannelActionsProvider)
          .test(
            channelId: channelId,
            protocol: endpoint.protocol,
            baseUrl: endpoint.url.text.trim(),
            key: key,
            model: _probeModel,
            authHeader: _draft.authHeader,
            headers: _headers,
          );
      if (!mounted || _testedFor != source) return;
      result.ok ? Feel.finished() : Feel.thud();
      setState(() {
        _probing = false;
        _probe = result;
      });
    } on DshException catch (error) {
      if (mounted && _testedFor == source) {
        setState(() {
          _probing = false;
          _probeFailure = error.message;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    final models = _draft.models;
    final enabled = widget.enabled;
    final quiet = theme.textTheme.bodyMedium?.copyWith(color: colors.textTertiary);
    return SettingsSection(
      title: l10n.agentEndpointModels,
      children: [
        FormFieldGroup(
          children: [
            FormFieldBlock(
              label: l10n.agentEndpointModels,
              error: widget.modelError,
              helper: _listFailure != null
                  ? l10n.modelChannelModelsManual(_listFailure!)
                  : models.length > 1
                  ? l10n.modelChannelModelsDefaultHint
                  : l10n.channelModelsHint,
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (models.isNotEmpty || _listed != null)
                    FormSmallButton(
                      label: l10n.modelChannelModelsChoose,
                      onPressed: enabled && !_listing ? () => unawaited(_choose()) : null,
                    ),
                  FormSmallButton(
                    key: const ValueKey('channel-models-fetch'),
                    label: _listing ? l10n.engineProviderFetchingModels : l10n.channelModelsFetch,
                    onPressed: enabled && !_listing ? () => unawaited(_list()) : null,
                  ),
                ],
              ),
              below: TextField(
                key: const ValueKey('channel-model-typed'),
                controller: _typed,
                enabled: enabled,
                style: AppType.mono(size: 14, color: theme.colorScheme.onSurface, height: 1.4),
                autocorrect: false,
                textInputAction: TextInputAction.done,
                onSubmitted: (_) => _addTyped(),
                decoration: InputDecoration(
                  hintText: l10n.channelModelTypeHint,
                  suffixIcon: IconButton(
                    tooltip: l10n.channelModelAdd,
                    icon: const Icon(AppIcons.add, size: 20),
                    onPressed: enabled ? _addTyped : null,
                  ),
                ),
              ),
              child: models.isEmpty
                  ? Padding(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      child: _listing
                          ? Row(
                              spacing: 10,
                              children: [
                                const AgentRowSpinner(),
                                Text(l10n.engineProviderFetchingModels, style: quiet),
                              ],
                            )
                          : Text(l10n.channelModelsEmpty, style: quiet),
                    )
                  : Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        for (final id in models)
                          CapsuleChoiceChip(
                            key: ValueKey('channel-model-$id'),
                            label: id,
                            selected: id == _probeModel,
                            onSelected: () {
                              if (!enabled || id == _probeModel) return;
                              _draft.edit(() {
                                _draft.models = [id, ...models.where((each) => each != id)];
                                if (_draft.slotMap.containsKey('default')) _draft.slots['default']!.text = id;
                              });
                            },
                          ),
                      ],
                    ),
            ),
            if (_draft.modelDetails[_probeModel] case final detail?)
              Text(
                '${l10n.channelModelDeclared} · ${discoveredModelSummary(l10n, detail)}',
                key: const ValueKey('channel-model-details'),
                style: quiet,
              ),
            FormFieldBlock(
              label: l10n.channelProbeTitle,
              trailing: FormSmallButton(
                key: const ValueKey('channel-probe'),
                label: l10n.channelProbeRun,
                onPressed: enabled && !_probing ? () => unawaited(_test()) : null,
              ),
              child: _probeLine(context),
            ),
          ],
        ),
      ],
    );
  }

  Widget _probeLine(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    final (icon, color, text) = switch ((_probing, _probe, _probeFailure)) {
      (true, _, _) => (null, colors.textTertiary, l10n.channelProbing),
      (_, final result?, _) when result.ok => (AppIcons.success, colors.success, channelProbeLine(l10n, result)),
      (_, final result?, _) => (AppIcons.error, colors.danger, channelProbeLine(l10n, result)),
      (_, _, final failure?) => (AppIcons.error, colors.danger, failure),
      _ => (null, colors.textTertiary, l10n.channelProbeIdle),
    };
    return Semantics(
      liveRegion: true,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 8,
          children: [
            if (_probing)
              const AgentRowSpinner()
            else if (icon != null)
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: Icon(icon, size: 18, color: color),
              ),
            Expanded(
              key: const ValueKey('channel-probe-line'),
              child: Text(text, style: theme.textTheme.bodyMedium?.copyWith(color: color)),
            ),
          ],
        ),
      ),
    );
  }
}
