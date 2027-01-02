// 添加 / 编辑渠道: name, protocol, Base URL, API Key, optional headers, then models —
// fetched from the endpoint (`llm/discoverModels`) and picked in a sheet, or
// added by hand. One pinned 「保存」.

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show mapEquals, setEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/draft_store.dart' show chatDraftOwnerProvider;
import '../../state/providers_state.dart';
import '../common/app_sheet.dart';
import '../common/capsule_chip.dart';
import '../common/discard_guard.dart';
import '../common/expand_reveal.dart';
import '../common/field_paste.dart';
import '../common/sheet_title_bar.dart';
import '../common/smooth_size.dart';
import '../engine_settings/field_sheets.dart' show FieldSheetFrame, SheetActions, SheetHelper, showFieldSheet;
import '../settings/settings_widgets.dart';
import '../shell/page_frame.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import 'provider_model_page.dart';
import 'provider_widgets.dart';

part 'provider_model_refresh.dart';

/// What a model added here starts as: most current models take images and
/// think. 模型设置 keeps both editable per model.
const List<String> _newModelInput = ['text', 'image'];
const Map<String, String?> _newModelEfforts = {'off': null, 'low': 'low', 'medium': 'medium', 'high': 'high'};

/// [spec] with the defaults above for what it leaves unsaid (an endpoint's
/// own input list wins).
ProviderModelSpec _withModelDefaults(ProviderModelSpec spec) => ProviderModelSpec(
  id: spec.id,
  name: spec.name,
  contextWindow: spec.contextWindow,
  maxTokens: spec.maxTokens,
  input: (spec.input?.isEmpty ?? true) ? _newModelInput : spec.input!,
  extra: spec.extra.containsKey('reasoningEfforts')
      ? spec.extra
      : {...spec.extra, 'reasoningEfforts': _newModelEfforts},
);

/// Protocol choices, in the adapter's order. 「兼容」 lives in the field label
/// so the choices can use short names.
const _protocols = [
  PillSegment(ProviderApi.openaiCompletions, 'OpenAI'),
  PillSegment(ProviderApi.anthropicMessages, 'Anthropic'),
  PillSegment(ProviderApi.openaiResponses, 'Responses'),
  PillSegment(ProviderApi.googleVertex, 'Vertex'),
];

/// Pops with the provider id once saved.
class ProviderFormPage extends ConsumerStatefulWidget {
  const ProviderFormPage({super.key, this.existing});

  /// Null to add a new provider.
  final CustomProvider? existing;

  @override
  ConsumerState<ProviderFormPage> createState() => _ProviderFormPageState();
}

/// The fields that can carry an error, in page order.
enum _F { baseUrl, key, headers, context, maxOutput, retries, models }

class _HeaderDraft {
  _HeaderDraft(this.name, this.value, {this.locked = false});

  final key = UniqueKey();
  final bool locked;
  String name;
  String value;
}

class _ProviderFormPageState extends ConsumerState<ProviderFormPage> with FieldPaste<ProviderFormPage> {
  late final _name = TextEditingController(text: widget.existing?.displayName ?? '');
  late final _baseUrl = TextEditingController(text: widget.existing?.baseUrl ?? '');
  final _key = TextEditingController();
  late ProviderApi _api = widget.existing?.api ?? ProviderApi.openaiCompletions;
  late List<ProviderModelSpec> _models = [...?widget.existing?.models];
  late final _headers = [
    for (final entry in (widget.existing?.headers ?? const <String, String>{}).entries)
      _HeaderDraft(entry.key, entry.value, locked: isReservedProviderHeader(entry.key)),
  ];
  late bool _useSystemRole = widget.existing?.useSystemRole ?? false;
  bool _headersOpen = false;
  bool _limitsOpen = false;
  late final _defaultContext = TextEditingController(
    text: _original.contextWindow == piAiDefaultContextWindow ? '' : editableTokenCount(_original.contextWindow),
  );
  late final _defaultOutput = TextEditingController(
    text: _original.maxTokens == piAiDefaultMaxTokens ? '' : _original.maxTokens.toString(),
  );

  late final _retries = TextEditingController(text: _editing?.maxRetries?.toString() ?? '');
  bool get _canEditRetries => _editing?.canEditRetries ?? true;

  ModelDefaults get _original => _editing?.defaults ?? const ModelDefaults();
  ModelDefaults get _defaults => ModelDefaults(
    contextWindow: parseTokenCount(_defaultContext.text) ?? piAiDefaultContextWindow,
    maxTokens: parseTokenCount(_defaultOutput.text) ?? piAiDefaultMaxTokens,
    input: _original.input,
  );

  ProviderLimitEdit? _limitEdit(TextEditingController field, int current, int fallback) {
    final value = parseTokenCount(field.text);
    if ((value ?? fallback) == current) return null;
    return (value: value);
  }

  void _changeLimit(_F field, TextEditingController controller, [int? preset]) {
    setState(() {
      if (preset != null) {
        final text = field == _F.context ? editableTokenCount(preset) : preset.toString();
        controller.text = parseTokenCount(controller.text) == preset ? '' : text;
      }
      _errors = {..._errors}..remove(field);
      _formError = null;
    });
  }

  /// The provider being edited; set after a create whose key failed, so the
  /// next 「保存」 only retries what is missing.
  late final _owner = ref.read(chatDraftOwnerProvider);
  late CustomProvider? _editing = widget.existing;

  bool _obscure = true;
  bool _saving = false;
  bool _discovering = false;

  Map<_F, String> _errors = const {};

  /// Discovery's failure, under the models card.
  String? _modelsError;

  /// 「已补全为 …」 under the Base URL, after discovery added `/v1`.
  String? _baseUrlNote;
  String? _suggestedBaseUrl;

  /// A failure that isn't about one field.
  String? _formError;

  final _fieldKeys = {for (final f in _F.values) f: GlobalKey()};

  bool get _isEdit => _editing != null;

  void _changeProtocol(ProviderApi next) {
    final raw = _baseUrl.text.trim();
    final anthropic = next == ProviderApi.anthropicMessages;
    final l10n = context.l10n;
    setState(() {
      _api = next;
      _modelsError = null;
      _suggestedBaseUrl = null;
      _baseUrlNote = null;
      _errors = {..._errors}..remove(_F.baseUrl);
      if (next == ProviderApi.googleVertex || baseUrlError(raw) != null) return;
      _baseUrlNote = anthropic ? l10n.engineProviderSwitchAnthropic : l10n.engineProviderSwitchOpenAi;
      // A tenant's path can be intentional. Offer the edit, never rewrite a gateway automatically.
      final suffix = RegExp(
        r'/(?:chat/completions|responses|messages)/*$',
        caseSensitive: false,
      ).firstMatch(Uri.parse(raw).path);
      final endpoint = suffix?.group(0);
      final base = endpoint != null && raw.endsWith(endpoint) ? raw.substring(0, raw.length - endpoint.length) : raw;
      final suggested = normalizeBaseUrl(base, next);
      if (suggested != raw && baseUrlError(suggested) == null) _suggestedBaseUrl = suggested;
    });
  }

  /// A stored base is authoritative until its address or protocol is edited.
  String _baseUrlForRequest(String raw, ProviderApi api) {
    final existing = _editing;
    if (existing != null && existing.api == api && existing.baseUrl == raw) return raw;
    return normalizeBaseUrl(raw, api);
  }

  String _headersSignature() => jsonEncode([
    for (final header in _headers) [header.name, header.value],
  ]);

  bool get _headersEdited =>
      _headersSignature() !=
      jsonEncode([
        for (final entry in (_editing?.headers ?? const <String, String>{}).entries) [entry.key, entry.value],
      ]);

  String? _headersError() {
    // Existing settings can come from a newer or differently configured Host.
    // An unrelated edit must not rewrite or reject those stored fields.
    if (!_headersEdited) return null;
    return providerHeadersError([
      for (final header in _headers)
        if (!header.locked) MapEntry(header.name, header.value),
    ]);
  }

  Map<String, String>? _headersForRequest() {
    if (!_headersEdited) return null;
    final headers = {
      for (final header in _headers)
        if (header.name.trim().isNotEmpty) (header.locked ? header.name : header.name.trim()): header.value,
    };
    return mapEquals(headers, _editing?.headers ?? const {}) ? null : headers;
  }

  void _editHeaders(VoidCallback edit) => setState(() {
    edit();
    _errors = {..._errors}..remove(_F.headers);
    _formError = null;
    _modelsError = null;
  });

  late final Listenable _edits = Listenable.merge([_name, _baseUrl, _key, _defaultContext, _defaultOutput, _retries]);
  late String _clean;

  String _signature() => jsonEncode([
    _name.text,
    _baseUrl.text,
    _key.text,
    _api.name,
    _useSystemRole,
    _headersSignature(),
    _defaultContext.text,
    _defaultOutput.text,
    _retries.text,
    [for (final model in _models) model.toJson()],
  ]);

  @override
  void initState() {
    super.initState();
    _clean = _signature();
  }

  @override
  void dispose() {
    _name.dispose();
    _baseUrl.dispose();
    _key.dispose();
    _defaultContext.dispose();
    _defaultOutput.dispose();
    _retries.dispose();
    super.dispose();
  }

  void _edited(_F field) {
    if (_errors.containsKey(field) || _formError != null || _modelsError != null) {
      setState(() {
        _errors = {..._errors}..remove(field);
        _formError = null;
        _modelsError = null;
      });
    }
  }

  void _showErrors(Map<_F, String> errors) {
    setState(() {
      _errors = errors;
      if (errors.containsKey(_F.headers)) _headersOpen = true;
      if (errors.containsKey(_F.context) || errors.containsKey(_F.maxOutput) || errors.containsKey(_F.retries)) {
        _limitsOpen = true;
      }
    });
    if (errors.isEmpty) return;
    final first = _F.values.firstWhere(errors.containsKey);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final target = _fieldKeys[first]!.currentContext;
      if (target == null || !target.mounted) return;
      // Already in view between the top bar and the bottom bar: stay put.
      final box = target.findRenderObject();
      if (box is RenderBox && box.hasSize) {
        final media = MediaQuery.of(context);
        final top = box.localToGlobal(Offset.zero).dy;
        final bottom = top + box.size.height;
        final visibleBottom = media.size.height - media.viewInsets.bottom - FormBottomBar.height;
        if (top >= media.padding.top + 56 && bottom <= visibleBottom) return;
      }
      unawaited(
        Scrollable.ensureVisible(
          target,
          alignment: 0.3,
          duration: AppMotion.of(context, AppMotion.emphasized),
          curve: AppMotion.glide,
        ),
      );
    });
  }

  Future<void> _paste() async {
    final before = _key.text;
    final text = normalizeProviderKey(await readClipboard() ?? '');
    if (text.isEmpty || !mounted || _key.text != before || ref.read(chatDraftOwnerProvider) != _owner) return;
    _key.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
    _edited(_F.key);
  }

  Future<void> _discover() async {
    FocusManager.instance.primaryFocus?.unfocus();
    final key = normalizeProviderKey(_key.text);
    final keyError = !_isEdit && key.isEmpty
        ? context.l10n.engineProviderKeyFirst
        : providerKeyError(key, required: false);
    final errors = <_F, String>{
      _F.baseUrl: ?baseUrlError(_baseUrl.text),
      _F.key: ?keyError,
      _F.headers: ?_headersError(),
    };
    _showErrors(errors);
    if (errors.isNotEmpty) return;
    final backend = ref.read(providerBackendProvider);
    final api = _api;
    final expectedHeaders = _headersSignature();
    final headers = _headersForRequest();
    var expectedUrl = _baseUrl.text;
    final url = _baseUrlForRequest(expectedUrl, api);
    bool isCurrent() =>
        mounted &&
        identical(ref.read(providerBackendProvider), backend) &&
        _api == api &&
        _baseUrl.text == expectedUrl &&
        normalizeProviderKey(_key.text) == key &&
        _headersSignature() == expectedHeaders;
    setState(() {
      _discovering = true;
      _modelsError = null;
      _baseUrlNote = null;
      _suggestedBaseUrl = null;
    });
    try {
      final result = await ref
          .read(providerActionsProvider)
          .discover(api: api, baseUrl: url, apiKey: key, existingId: _editing?.id, headers: headers);
      if (!mounted || !isCurrent()) return;
      if (result.baseUrl != url) {
        _baseUrl.text = result.baseUrl;
        setState(() => _baseUrlNote = context.l10n.engineProviderCompletedUrl(result.baseUrl));
      }
      // Keep pasted endpoints intact: saving must normalize the original input
      // once, not strip a second suffix from discovery's normalized base.
      // An actual discovery fallback belongs to this request; later edits do not.
      expectedUrl = _baseUrl.text;
      if (result.models.isEmpty) {
        setState(() => _modelsError = context.l10n.engineProviderNoDiscoveredModels);
        return;
      }
      final byId = {for (final m in result.models) m.id: m};
      final picked = await showModelPicker(
        context,
        candidates: byId.values.toList(),
        defaults: _defaults,
        added: {for (final m in _models) m.id: m},
      );
      if (picked == null || !isCurrent()) return;
      final selected = {for (final m in picked.models) m.id: m};
      setState(() {
        _models = [
          for (final m in _models)
            if (!picked.removed.contains(m.id)) selected.remove(m.id) ?? m,
          for (final m in selected.values) _withModelDefaults(m),
        ];
        _errors = {..._errors}..remove(_F.models);
      });
    } catch (error) {
      if (isCurrent()) setState(() => _modelsError = describeProviderError(error, baseUrl: url));
    } finally {
      if (mounted) setState(() => _discovering = false);
    }
  }

  Future<void> _addByHand() async {
    final id = await showFieldSheet<String>(context, (_) => _ManualModelSheet(taken: {for (final m in _models) m.id}));
    if (id == null || !mounted) return;
    setState(() {
      _models = [..._models, _withModelDefaults(ProviderModelSpec(id: id))];
      _errors = {..._errors}..remove(_F.models);
    });
  }

  void _remove(ProviderModelSpec model) => setState(() => _models = [..._models]..remove(model));

  /// 模型设置; what comes back replaces the row and is saved with the form.
  Future<void> _editModel(ProviderModelSpec model) async {
    FocusManager.instance.primaryFocus?.unfocus();
    final edited = await Navigator.of(context).push(
      MaterialPageRoute<ProviderModelSpec>(
        builder: (_) => ProviderModelPage(model: model, defaults: _defaults),
      ),
    );
    if (edited == null || !mounted) return;
    setState(() => _models = [for (final m in _models) m.id == model.id ? edited : m]);
  }

  Future<void> _save() async {
    final retryText = _retries.text.trim();
    final retries = int.tryParse(retryText, radix: 10);
    FocusManager.instance.primaryFocus?.unfocus();
    final key = normalizeProviderKey(_key.text);
    final errors = <_F, String>{
      _F.baseUrl: ?baseUrlError(_api == ProviderApi.googleVertex ? vertexBaseUrl(_baseUrl.text) : _baseUrl.text),
      _F.key: ?providerKeyError(key, required: !_isEdit),
      _F.headers: ?_headersError(),
      _F.context: ?tokenCountError(_defaultContext.text),
      _F.maxOutput: ?tokenCountError(_defaultOutput.text),
      // The engine uses a non-negative JavaScript safe integer.
      if (_canEditRetries && retryText.isNotEmpty && (retries == null || retries < 0 || retries > 9007199254740991))
        _F.retries: context.l10n.engineProviderRetryInvalid,
      if (_models.isEmpty) _F.models: context.l10n.engineProviderNeedModel,
    };
    setState(() => _formError = null);
    _showErrors(errors);
    if (errors.isNotEmpty) return;
    final draft = ProviderDraft(
      name: _name.text,
      api: _api,
      baseUrl: _baseUrlForRequest(_baseUrl.text, _api),
      apiKey: key,
      useSystemRole:
          _api == ProviderApi.anthropicMessages ||
              _api == ProviderApi.googleVertex ||
              _useSystemRole == (_editing?.useSystemRole ?? false)
          ? null
          : _useSystemRole,
      defaultContextWindow: _limitEdit(_defaultContext, _original.contextWindow, piAiDefaultContextWindow),
      defaultMaxTokens: _limitEdit(_defaultOutput, _original.maxTokens, piAiDefaultMaxTokens),
      maxRetries: _canEditRetries && retries != _editing?.maxRetries ? (value: retries) : null,
      models: _models,
      headers: _headersForRequest(),
    );
    setState(() => _saving = true);
    try {
      final id = await ref.read(providerActionsProvider).save(draft, existing: _editing);
      if (mounted) closeProviderPage(context, id);
    } on ProviderFailure catch (failure) {
      if (!mounted) return;
      setState(() {
        _formError = failure.message;
        if (failure.savedId case final id?) {
          _editing = CustomProvider(
            id: id,
            displayName: draft.effectiveName,
            api: draft.api,
            baseUrl: draft.baseUrl,
            models: draft.models,
            defaults: _defaults,
            retryPolicy: draft.maxRetries == null
                ? _editing?.retryPolicy
                : {'mode': 'normal', 'maxRetries': ?draft.maxRetries?.value},
            headers: draft.headers ?? _editing?.headers ?? const {},
            apiKeyEnv: failure.savedKeyRef,
            useSystemRole: draft.useSystemRole ?? _editing?.useSystemRole ?? false,
          );
        }
      });
    } catch (error) {
      if (mounted) setState(() => _formError = context.l10n.engineProviderSaveFailed(describeProviderError(error)));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final colors = DshColors.of(context);
    final sameHost = ref.watch(chatDraftOwnerProvider) == _owner;
    final backend = ref.watch(providerBackendProvider);
    // Keeps the read-back alive: its revision guards the edit, its ids the create.
    final snapshot = sameHost ? ref.watch(customProvidersProvider).value : null;
    final keyStored = switch (_editing) {
      final p? => snapshot?.keyStored(p) ?? p.apiKeyEnv != null,
      null => false,
    };
    final anthropic = _api == ProviderApi.anthropicMessages;
    final vertex = _api == ProviderApi.googleVertex;
    final busy = _saving || _discovering || !sameHost;
    final formError = sameHost ? _formError : l10n.engineSettingsHostChanged;
    final modelsMessage = _errors[_F.models] ?? _modelsError;

    final page = AppPage.list(
      title: _isEdit ? l10n.engineProviderEdit : l10n.engineProviderAdd,
      // One column, not a lazy list: every field stays built so the first one
      // with a problem can be scrolled into view.
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SettingsSection(
              title: l10n.engineProviderBasicInfo,
              children: [
                FormFieldGroup(
                  children: [
                    FormFieldBlock(
                      label: l10n.commonName,
                      child: TextField(
                        controller: _name,
                        enabled: !_saving,
                        textInputAction: TextInputAction.next,
                        inputFormatters: [LengthLimitingTextInputFormatter(32)],
                        decoration: InputDecoration(hintText: l10n.engineProviderNameHint),
                      ),
                    ),
                    FormFieldBlock(
                      label: l10n.engineProviderCompatibleProtocol,
                      child: SegmentedPill<ProviderApi>(
                        segments: _protocols,
                        selected: _api,
                        onChanged: busy ? null : _changeProtocol,
                      ),
                    ),
                  ],
                ),
              ],
            ),
            SettingsSection(
              title: l10n.engineProviderConnection,
              children: [
                FormFieldGroup(
                  children: [
                    FormFieldBlock(
                      key: _fieldKeys[_F.baseUrl],
                      error: _errors[_F.baseUrl],
                      label: 'Base URL',
                      helper: _errors[_F.baseUrl] == null
                          ? (vertex ? l10n.engineProviderVertexHint : _baseUrlNote)
                          : null,
                      child: TextField(
                        controller: _baseUrl,
                        enabled: !_saving,
                        keyboardType: TextInputType.url,
                        autocorrect: false,
                        // Android adds a password variation when suggestions are disabled.
                        enableSuggestions: true,
                        textInputAction: TextInputAction.next,
                        onChanged: (_) {
                          if (_baseUrlNote != null) {
                            setState(() {
                              _baseUrlNote = null;
                              _suggestedBaseUrl = null;
                            });
                          }
                          _edited(_F.baseUrl);
                        },
                        decoration: InputDecoration(
                          suffixIcon: _suggestedBaseUrl == null
                              ? null
                              : TextButton(
                                  onPressed: busy
                                      ? null
                                      : () => setState(() {
                                          _baseUrl.text = _suggestedBaseUrl!;
                                          _suggestedBaseUrl = null;
                                        }),
                                  child: Text(l10n.engineProviderTrimEndpoint),
                                ),
                          hintText: vertex
                              ? 'my-project-id'
                              : anthropic
                              ? 'https://api.example.com'
                              : 'https://api.example.com/v1',
                          error: _errors[_F.baseUrl] == null ? null : const SizedBox.shrink(),
                        ),
                      ),
                    ),
                    FormFieldBlock(
                      key: _fieldKeys[_F.key],
                      error: _errors[_F.key],
                      label: 'API Key',
                      helper: _errors[_F.key] == null && keyStored ? l10n.engineProviderKeepStoredKey : null,
                      trailing: FormSmallButton(label: l10n.commonPaste, onPressed: busy ? null : _paste),
                      child: TextField(
                        controller: _key,
                        enabled: !_saving,
                        obscureText: _obscure,
                        obscuringCharacter: '•',
                        autocorrect: false,
                        enableSuggestions: false,
                        enableIMEPersonalizedLearning: false,
                        keyboardType: TextInputType.visiblePassword,
                        onChanged: (_) => _edited(_F.key),
                        decoration: InputDecoration(
                          hintText: keyStored ? '••••••••' : 'sk-…',
                          error: _errors[_F.key] == null ? null : const SizedBox.shrink(),
                          suffixIcon: IconButton(
                            tooltip: _obscure ? l10n.engineFieldShow : l10n.commonHide,
                            icon: Icon(_obscure ? AppIcons.showSecret : AppIcons.hideSecret, size: 20),
                            onPressed: () => setState(() => _obscure = !_obscure),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
            SettingsSection(
              children: [
                if (!anthropic && !vertex)
                  SettingsSwitchTile(
                    title: l10n.engineProviderSystemRole,
                    subtitle: l10n.engineProviderSystemRoleHint,
                    value: _useSystemRole,
                    onChanged: busy ? null : (value) => setState(() => _useSystemRole = value),
                  ),
                SettingsTile(
                  key: _fieldKeys[_F.headers],
                  title: l10n.engineProviderHeaders,
                  trailing: AnimatedRotation(
                    turns: _headersOpen ? 0.5 : 0,
                    duration: AppMotion.of(context, AppMotion.collapse),
                    curve: AppMotion.collapseCurve,
                    child: const Icon(AppIcons.expand, size: 18),
                  ),
                  onTap: () => setState(() => _headersOpen = !_headersOpen),
                ),
                ExpandReveal(
                  open: _headersOpen,
                  child: FormFieldGroup(
                    children: [
                      Padding(
                        padding: const EdgeInsets.only(bottom: 16),
                        child: Text(
                          l10n.engineProviderHeadersWarning,
                          style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary),
                        ),
                      ),
                      if (_errors[_F.headers] case final error?)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 16),
                          child: Text(error, style: theme.textTheme.bodySmall?.copyWith(color: colors.danger)),
                        ),
                      for (final (index, header) in _headers.indexed)
                        Column(
                          key: header.key,
                          children: [
                            FormFieldBlock(
                              label: l10n.engineProviderHeaderName,
                              helper: header.locked ? l10n.engineProviderHeaderLocked : null,
                              trailing: FormSmallButton(
                                label: l10n.commonDelete,
                                onPressed: _saving || header.locked
                                    ? null
                                    : () => _editHeaders(() => _headers.remove(header)),
                              ),
                              child: TextFormField(
                                key: ValueKey('provider-header-name-$index'),
                                initialValue: header.name,
                                enabled: !_saving,
                                readOnly: header.locked,
                                autocorrect: false,
                                enableSuggestions: true,
                                textInputAction: TextInputAction.next,
                                onChanged: header.locked ? null : (value) => _editHeaders(() => header.name = value),
                                decoration: const InputDecoration(hintText: 'x-opencode-session'),
                              ),
                            ),
                            FormFieldBlock(
                              label: l10n.engineProviderHeaderValue,
                              child: TextFormField(
                                key: ValueKey('provider-header-value-$index'),
                                initialValue: header.value,
                                enabled: !_saving,
                                readOnly: header.locked,
                                autocorrect: false,
                                enableSuggestions: true,
                                textInputAction: TextInputAction.next,
                                onChanged: header.locked ? null : (value) => _editHeaders(() => header.value = value),
                              ),
                            ),
                          ],
                        ),
                      Padding(
                        padding: const EdgeInsets.only(bottom: 16),
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: TextButton.icon(
                            onPressed: _saving ? null : () => _editHeaders(() => _headers.add(_HeaderDraft('', ''))),
                            icon: const Icon(AppIcons.add, size: 18),
                            label: Text(l10n.engineProviderHeaderAdd),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                SettingsTile(
                  title: l10n.engineProviderLimits,
                  trailing: AnimatedRotation(
                    turns: _limitsOpen ? 0.5 : 0,
                    duration: AppMotion.of(context, AppMotion.collapse),
                    curve: AppMotion.collapseCurve,
                    child: const Icon(AppIcons.expand, size: 18),
                  ),
                  onTap: () => setState(() => _limitsOpen = !_limitsOpen),
                ),
                ExpandReveal(
                  open: _limitsOpen,
                  child: FormFieldGroup(
                    children: [
                      Padding(
                        padding: const EdgeInsets.only(bottom: 16),
                        child: Text(
                          l10n.engineProviderLimitsHint,
                          style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary),
                        ),
                      ),
                      CapacityField(
                        key: _fieldKeys[_F.context],
                        label: l10n.engineModelContextLength,
                        enabled: !busy,
                        controller: _defaultContext,
                        fallback: piAiDefaultContextWindow,
                        presets: contextPresets,
                        value: parseTokenCount(_defaultContext.text),
                        error: _errors[_F.context],
                        onChanged: (_) => _changeLimit(_F.context, _defaultContext),
                        onPick: (preset) => _changeLimit(_F.context, _defaultContext, preset),
                      ),
                      CapacityField(
                        key: _fieldKeys[_F.maxOutput],
                        label: l10n.engineModelMaxOutput,
                        enabled: !busy,
                        controller: _defaultOutput,
                        fallback: piAiDefaultMaxTokens,
                        presets: maxOutputPresets,
                        exactPresets: true,
                        value: parseTokenCount(_defaultOutput.text),
                        error: _errors[_F.maxOutput],
                        onChanged: (_) => _changeLimit(_F.maxOutput, _defaultOutput),
                        onPick: (preset) => _changeLimit(_F.maxOutput, _defaultOutput, preset),
                      ),
                      FormFieldBlock(
                        key: _fieldKeys[_F.retries],
                        label: l10n.engineProviderRetryCount,
                        error: _errors[_F.retries],
                        helper: _canEditRetries ? l10n.engineProviderRetryNote : null,
                        child: _canEditRetries
                            ? TextField(
                                controller: _retries,
                                enabled: !busy,
                                keyboardType: TextInputType.number,
                                onChanged: (_) => _edited(_F.retries),
                                decoration: InputDecoration(
                                  hintText: l10n.commonDefault,
                                  error: _errors[_F.retries] == null ? null : const SizedBox.shrink(),
                                ),
                              )
                            : Text(l10n.engineProviderRetryManaged),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            Padding(
              key: _fieldKeys[_F.models],
              padding: kSettingsGroupMargin,
              child: _ModelsCard(
                models: _models,
                defaults: _defaults,
                manualOnly: vertex,
                discovering: _discovering,
                onDiscover: backend == null || busy ? null : _discover,
                onAdd: busy ? null : _addByHand,
                onOpen: busy ? null : _editModel,
                onRemove: busy ? null : _remove,
                message: modelsMessage,
              ),
            ),
            SmoothSize(
              duration: AppMotion.of(context, AppMotion.standard),
              curve: AppMotion.std,
              alignment: Alignment.topCenter,
              child: formError == null
                  ? const SizedBox(width: double.infinity)
                  : Padding(
                      padding: const EdgeInsets.fromLTRB(24, 0, 24, 16),
                      child: Text(formError, style: theme.textTheme.bodySmall?.copyWith(color: colors.danger)),
                    ),
            ),
            const SizedBox(height: FormBottomBar.height),
          ],
        ),
      ],
    );

    return DiscardGuard(
      listenable: _edits,
      isDirty: () => !_saving && _signature() != _clean,
      child: Stack(
        children: [
          page,
          Positioned(
            left: 0,
            right: 0,
            bottom: MediaQuery.viewInsetsOf(context).bottom,
            child: FormBottomBar(
              child: FilledButton(
                onPressed: backend == null || busy ? null : _save,
                child: _saving
                    ? Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          SizedBox.square(
                            dimension: 16,
                            child: CircularProgressIndicator(strokeWidth: 2, color: scheme.onPrimary),
                          ),
                          const SizedBox(width: 10),
                          Text(l10n.engineProviderSaving),
                        ],
                      )
                    : Text(backend == null ? l10n.engineProviderWaitingEngine : l10n.commonSave),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 「模型」: the fetch action, the chosen models (each opens its settings),
/// 「手动添加」; discovery's outcome right under the card.
class _ModelsCard extends StatelessWidget {
  const _ModelsCard({
    required this.models,
    required this.defaults,
    required this.manualOnly,
    required this.discovering,
    required this.onDiscover,
    required this.onAdd,
    required this.onOpen,
    required this.onRemove,
    this.message,
  });

  final List<ProviderModelSpec> models;
  final ModelDefaults defaults;
  final bool manualOnly;
  final bool discovering;
  final VoidCallback? onDiscover;
  final VoidCallback? onAdd;
  final ValueChanged<ProviderModelSpec>? onOpen;
  final ValueChanged<ProviderModelSpec>? onRemove;

  /// An error (danger colour).
  final String? message;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final colors = DshColors.of(context);
    return SettingsSection(
      title: models.isEmpty ? l10n.engineModelTitle : l10n.engineProviderModelCount(models.length),
      margin: EdgeInsets.zero,
      footer: message == null ? null : Text(message!, style: TextStyle(color: colors.danger)),
      children: [
        if (!manualOnly)
          SettingsTile(
            icon: AppIcons.fetchModels,
            tinted: false,
            title: discovering ? l10n.engineProviderFetchingModels : l10n.engineProviderFetchModels,
            chevron: false,
            trailing: discovering
                ? Padding(
                    padding: const EdgeInsets.only(right: SettingsMetrics.inset - SettingsMetrics.trailingPad),
                    child: SizedBox.square(
                      dimension: 18,
                      child: CircularProgressIndicator(strokeWidth: 2, color: colors.textTertiary),
                    ),
                  )
                : null,
            onTap: onDiscover,
          ),
        for (final model in models)
          _ModelRow(
            model: model,
            defaults: defaults,
            onTap: onOpen == null ? null : () => onOpen!(model),
            onRemove: onRemove == null ? null : () => onRemove!(model),
          ),
        SettingsTile(
          icon: AppIcons.add,
          tinted: false,
          title: l10n.engineProviderAddManually,
          chevron: false,
          onTap: onAdd,
        ),
      ],
    );
  }
}

class _ModelRow extends StatelessWidget {
  const _ModelRow({required this.model, required this.defaults, required this.onTap, required this.onRemove});

  final ProviderModelSpec model;
  final ModelDefaults defaults;
  final VoidCallback? onTap;
  final VoidCallback? onRemove;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final colors = DshColors.of(context);
    final subtitle = modelSummary(context, model, defaults: defaults);
    return SettingsTile(
      icon: AppIcons.modelItem,
      tinted: false,
      title: model.label,
      subtitle: subtitle.isEmpty ? null : subtitle,
      onTap: onTap,
      // The glyph's ink ends 16 from the card edge, like a chevron's.
      trailing: Transform.translate(
        offset: const Offset(SettingsMetrics.trailingPad + 10 - SettingsMetrics.inset, 0),
        child: IconButton(
          tooltip: l10n.engineFieldRemoveItem(model.id),
          visualDensity: VisualDensity.compact,
          color: colors.textTertiary,
          icon: const Icon(AppIcons.close, size: 20),
          onPressed: onRemove,
        ),
      ),
    );
  }
}

class _ManualModelSheet extends StatefulWidget {
  const _ManualModelSheet({required this.taken});

  final Set<String> taken;

  @override
  State<_ManualModelSheet> createState() => _ManualModelSheetState();
}

class _ManualModelSheetState extends State<_ManualModelSheet> {
  final _controller = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final error = modelIdError(_controller.text, widget.taken);
    if (error != null) {
      setState(() => _error = error);
      return;
    }
    Navigator.of(context).pop(_controller.text.trim());
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return DiscardGuard(
      listenable: _controller,
      isDirty: () => _controller.text.trim().isNotEmpty,
      child: FieldSheetFrame(
        title: l10n.engineProviderManualModel,
        actions: SheetActions(
          primary: FilledButton(onPressed: _submit, child: Text(l10n.commonAdd)),
        ),
        children: [
          TextField(
            controller: _controller,
            autofocus: true,
            autocorrect: false,
            enableSuggestions: false,
            onChanged: (_) {
              if (_error != null) setState(() => _error = null);
            },
            onSubmitted: (_) => _submit(),
            decoration: InputDecoration(hintText: l10n.engineProviderModelId),
          ),
          SheetHelper(error: _error),
        ],
      ),
    );
  }
}

// ── Model picker ─────────────────────────────────────────────────────────────

typedef ModelPickerResult = ({List<ProviderModelSpec> models, Set<String> removed});

/// Short lists start with new models ticked. Changes to existing models
/// always need an explicit choice, including when selecting all new models.
Future<ModelPickerResult?> showModelPicker(
  BuildContext context, {
  required List<DiscoveredModel> candidates,
  required Map<String, ProviderModelSpec> added,
  ModelDefaults defaults = const ModelDefaults(),
  Set<String>? picked,
  Set<String> unlisted = const {},
  String Function(int count)? confirmLabel,
}) => showAppSheet<ModelPickerResult>(
  context,
  dismissal: SheetDismissal.button,
  isScrollControlled: true,
  builder: (_) => ModelPickerSheet(
    candidates: candidates,
    added: added,
    defaults: defaults,
    picked: picked,
    unlisted: unlisted,
    confirmLabel: confirmLabel,
  ),
);

class ModelPickerSheet extends StatefulWidget {
  const ModelPickerSheet({
    super.key,
    required this.candidates,
    required this.added,
    this.defaults = const ModelDefaults(),
    this.picked,
    this.unlisted = const {},
    this.confirmLabel,
  });

  final ModelDefaults defaults;

  final List<DiscoveredModel> candidates;
  final Map<String, ProviderModelSpec> added;

  /// What starts ticked; null ticks a short list whole and a long one not at all.
  final Set<String>? picked;

  /// Saved channel IDs absent from the latest response. A partial catalog
  /// doesn't imply removal, so these start selected like other saved IDs.
  final Set<String> unlisted;

  /// The button's words for a choice of this many; null says they are being added.
  final String Function(int count)? confirmLabel;

  /// Up to this many start ticked; more get a search field.
  static const shortList = 8;

  @override
  State<ModelPickerSheet> createState() => _ModelPickerSheetState();
}

class _ModelPickerSheetState extends State<ModelPickerSheet> {
  late final Set<String> _picked = widget.picked != null
      ? {...widget.picked!}
      : widget.candidates.length <= ModelPickerSheet.shortList
      ? {
          for (final m in widget.candidates)
            if (!widget.added.containsKey(m.id)) m.id,
        }
      : {};
  final _updates = <String, Set<_ModelField>>{};
  final _removed = <String>{};
  // A provider can return a partial list. Search and “select all” must never
  // mark an existing route for removal.
  late final _omitted = widget.added.keys.toSet().difference({for (final m in widget.candidates) m.id});
  String _query = '';
  bool _onlyUnlisted = false;

  void _toggleField(String id, _ModelField field) => setState(() {
    final fields = _updates[id] ??= {};
    if (!fields.add(field)) fields.remove(field);
    if (fields.isEmpty) _updates.remove(id);
  });

  List<DiscoveredModel> get _visible {
    final q = _query.trim().toLowerCase();
    final models = _onlyUnlisted
        ? widget.candidates.where((m) => widget.unlisted.contains(m.id)).toList()
        : widget.candidates;
    if (q.isEmpty) return models;
    return [
      for (final m in models)
        if (m.id.toLowerCase().contains(q) ||
            (m.name?.toLowerCase().contains(q) ?? false) ||
            (widget.added[m.id]?.label.toLowerCase().contains(q) ?? false))
          m,
    ];
  }

  void _toggleRemoval(String id) => setState(() => _removed.contains(id) ? _removed.remove(id) : _removed.add(id));

  void _toggle(String id) => setState(() => _picked.contains(id) ? _picked.remove(id) : _picked.add(id));

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    const inset = SheetTitleBar.inset;
    final visible = _visible;
    final query = _query.trim().toLowerCase();
    final omitted = [
      for (final id in _omitted)
        if (id.toLowerCase().contains(query) || widget.added[id]!.label.toLowerCase().contains(query))
          widget.added[id]!,
    ];
    final selectable = [
      for (final m in visible)
        if (!widget.added.containsKey(m.id)) m.id,
    ];
    final allPicked = selectable.isNotEmpty && selectable.every(_picked.contains);
    final maxList = MediaQuery.sizeOf(context).height * 0.5;
    return SafeArea(
      top: false,
      child: Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SheetTitleBar(l10n.engineProviderSelectModels),
            if (widget.unlisted.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(inset, 0, inset, 8),
                child: Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: CapsuleChoiceChip(
                    label: '${l10n.engineModelsNotListed} (${widget.unlisted.length})',
                    selected: _onlyUnlisted,
                    onSelected: () => setState(() => _onlyUnlisted = !_onlyUnlisted),
                  ),
                ),
              ),
            if (widget.candidates.length + _omitted.length > ModelPickerSheet.shortList)
              Padding(
                padding: const EdgeInsets.fromLTRB(inset, 0, inset, 8),
                child: TextField(
                  autocorrect: false,
                  onChanged: (v) => setState(() => _query = v),
                  decoration: InputDecoration(
                    hintText: l10n.engineProviderSearchModels,
                    prefixIcon: const Icon(AppIcons.search, size: 20),
                  ),
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(inset, 0, inset - 6, 4),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      [
                        l10n.engineProviderCandidateCount(widget.candidates.length),
                        if (_removed.isNotEmpty) '${l10n.engineFieldRemove} ${_removed.length}',
                      ].join(' · '),
                      style: theme.textTheme.labelMedium?.copyWith(color: colors.textTertiary),
                    ),
                  ),
                  FormSmallButton(
                    label: allPicked ? l10n.engineProviderDeselectAll : l10n.engineProviderSelectAll,
                    onPressed: selectable.isEmpty
                        ? null
                        : () => setState(() => allPicked ? _picked.removeAll(selectable) : _picked.addAll(selectable)),
                  ),
                ],
              ),
            ),
            Flexible(
              child: ConstrainedBox(
                constraints: BoxConstraints(maxHeight: maxList),
                child: visible.isEmpty && omitted.isEmpty
                    ? Padding(
                        padding: const EdgeInsets.symmetric(vertical: 32),
                        child: Text(
                          l10n.engineProviderNoMatchingModels,
                          textAlign: TextAlign.center,
                          style: theme.textTheme.bodyMedium?.copyWith(color: colors.textTertiary),
                        ),
                      )
                    : ListView.builder(
                        shrinkWrap: true,
                        padding: const EdgeInsets.symmetric(horizontal: inset - SettingsMetrics.inset + 4),
                        itemCount: visible.length + (omitted.isEmpty ? 0 : 1),
                        itemBuilder: (context, i) {
                          if (omitted.isNotEmpty && i == 0) {
                            return _omittedRow(context, omitted, _removed, _toggleRemoval);
                          }
                          final m = visible[omitted.isEmpty ? i : i - 1];
                          final current = widget.added[m.id];
                          if (current != null) {
                            final row = _refreshRow(
                              context,
                              current,
                              widget.defaults,
                              m,
                              _updates[m.id] ?? const {},
                              (field) => _toggleField(m.id, field),
                            );
                            if (row != null) return row;
                          }
                          final added = current != null;
                          return _CandidateRow(
                            model: m,
                            checked: added || _picked.contains(m.id),
                            unlisted: widget.unlisted.contains(m.id),
                            added: added,
                            onTap: added ? null : () => _toggle(m.id),
                          );
                        },
                      ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(inset, 12, inset, 12),
              child: FilledButton(
                onPressed: _picked.isEmpty && _updates.isEmpty && _removed.isEmpty
                    ? null
                    : () => Navigator.of(context).pop<ModelPickerResult>((
                        models: [
                          for (final m in widget.candidates)
                            if (_picked.contains(m.id))
                              m.toSpec()
                            else if (_updates[m.id] case final fields?)
                              _refreshModel(widget.added[m.id]!, m, fields),
                        ],
                        removed: _removed,
                      )),
                child: Text(
                  _updates.isNotEmpty || _removed.isNotEmpty
                      ? l10n.commonConfirm
                      : _picked.isEmpty
                      ? l10n.commonAdd
                      : widget.confirmLabel?.call(_picked.length) ?? l10n.engineProviderAddModels(_picked.length),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Display the service's declarations without changing manual model limits.
String discoveredModelSummary(L10n l10n, DiscoveredModel model) {
  final levels = {...?model.efforts, ?model.defaultEffort};
  return [
    if (model.name != null && model.name != model.id) model.name!,
    if (model.contextWindow case final c?) l10n.engineProviderContext(formatTokens(c)),
    if (model.maxTokens case final max?) '${l10n.engineModelMaxOutput} ${formatTokens(max)}',
    if (model.inputModalities case final types? when types.isNotEmpty)
      '${l10n.engineModelInputType} ${types.join('/')}',
    if (model.outputModalities case final types? when types.isNotEmpty)
      '${l10n.channelModelOutputType} ${types.join('/')}',
    if (model.tools case final tools?) tools ? l10n.channelModelTools : l10n.channelModelNoTools,
    if (levels.isNotEmpty)
      '${l10n.viewModelEffort} ${levels.map((level) => level == model.defaultEffort ? '$level (${l10n.commonDefault})' : level).join('/')}',
  ].join(' · ');
}

class _CandidateRow extends StatelessWidget {
  const _CandidateRow({
    required this.model,
    required this.checked,
    required this.added,
    required this.unlisted,
    required this.onTap,
  });

  final DiscoveredModel model;
  final bool checked;
  final bool added;
  final bool unlisted;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    final subtitle = [
      if (unlisted) l10n.engineModelsNotListed,
      discoveredModelSummary(l10n, model),
    ].where((part) => part.isNotEmpty).join(' · ');
    return Semantics(
      checked: checked,
      enabled: onTap != null,
      label: subtitle.isEmpty ? model.id : '${model.id}, $subtitle',
      excludeSemantics: true,
      onTap: onTap,
      child: InkWell(
        onTap: onTap,
        borderRadius: AppShape.radiusMd,
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: subtitle.isEmpty ? 52 : 64),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Row(
              children: [
                SelectionTick(checked: checked, dimmed: added),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        model.id,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: settingsTitleStyle(context)
                            ?.copyWith(color: added ? colors.textTertiary : theme.colorScheme.onSurface),
                      ),
                      if (subtitle.isNotEmpty) ...[
                        const SizedBox(height: 1),
                        Text(subtitle, style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary)),
                      ],
                    ],
                  ),
                ),
                if (added) ...[
                  const SizedBox(width: 12),
                  Text(
                    l10n.engineProviderAlreadyAdded,
                    style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
