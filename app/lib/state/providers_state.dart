import 'dart:async';
import 'dart:convert';
import 'dart:io' show InternetAddress;
import 'dart:math';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../l10n/l10n.dart';
import '../phone/operator/phone_operator_credentials.dart';
import 'read_list_cache.dart';
import 'read_list_identity.dart';
import 'read_list_epoch.dart';
import 'engine_error_text.dart';
import 'models_state.dart';
import 'format_units.dart' show formatTokens;
import 'provider_backend.dart';
import 'settings_state.dart';

export 'package:dsh_client/dsh_client.dart'
    show
        CredentialStatus,
        DiscoveredModel,
        ProviderApi,
        ProviderLimitEdit,
        ProviderModelSpec,
        ProviderProfile,
        deriveProviderKeyRef,
        piAiDefaultContextWindow,
        piAiDefaultMaxTokens,
        piAiThinkingLevels;

export 'format_units.dart' show formatTokens;
export 'provider_backend.dart';

// ── Model ────────────────────────────────────────────────────────────────────

String? _configuredKeyRef(ProviderProfile profile) =>
    profile.apiKeyEnv?.trim().isNotEmpty == true ? profile.apiKeyEnv : null;

/// A route the subscription sign-in bridge declared (`openai-codex`,
/// `anthropic`), authenticated by the stored grant, no key reference. Shown
/// with the subscriptions, not as a custom provider. A same-named route with
/// a key reference is an ordinary key-based provider.
bool isSubscriptionRoute(ProviderProfile profile) =>
    Subscription.fromWire(profile.route) != null && _configuredKeyRef(profile) == null;

/// 协议在界面上的名字。
String protocolLabel(ProviderApi api) => switch (api) {
  ProviderApi.openaiCompletions => appL10n.stateProviderOpenAi,
  ProviderApi.anthropicMessages => appL10n.stateProviderAnthropic,
  ProviderApi.openaiResponses => 'Responses',
  ProviderApi.googleVertex => 'Vertex AI',
};

/// A custom provider (自定义渠道) as the app shows it: one `llm-pi-ai` route
/// of the **active** engine. The engine's settings are the source of truth;
/// this is a read-back, rebuilt on every change.
class CustomProvider {
  const CustomProvider({
    required this.id,
    required this.displayName,
    this.api,
    this.baseUrl = '',
    this.models = const [],
    this.headers = const {},
    this.apiKeyEnv,
    this.useSystemRole = false,
    this.editable = true,
    this.removable = true,
    this.defaults = const ModelDefaults(),
    this.retryPolicy,
  });

  factory CustomProvider.fromProfile(ProviderProfile profile, {bool removable = true}) => CustomProvider(
    id: profile.route,
    displayName: profile.label,
    api: profile.protocol,
    baseUrl: profile.baseUrl ?? '',
    models: profile.models,
    headers: profile.headers,
    apiKeyEnv: _configuredKeyRef(profile),
    useSystemRole: profile.useSystemRole,
    editable: profile.handDeclared,
    removable: removable,
    defaults: ModelDefaults.of(profile),
    retryPolicy: profile.retryPolicy,
  );

  /// Route id: `custom-<slug>` for the ones this app creates; any id for a
  /// route declared elsewhere (the web Models page, a settings file).
  final String id;
  final String displayName;
  final ProviderApi? api;
  final String baseUrl;
  final List<ProviderModelSpec> models;

  /// Extra request headers read back from the engine.
  final Map<String, String> headers;

  /// Credential reference the key lives under; null for a keyless route.
  final String? apiKeyEnv;
  final bool useSystemRole;

  /// Endpoint, protocol and models are all declared in the profile, so the
  /// form can edit it. A catalog route narrowed in the web page is not.
  final bool editable;

  /// In the user layer only (a home patch would bring it back).
  final bool removable;

  /// What the engine assumes for a model that leaves a field empty.
  final ModelDefaults defaults;

  final Map<String, Object?>? retryPolicy;
  bool get canEditRetries => retryPolicy == null || retryPolicy?['mode'] == 'normal';
  int? get maxRetries => switch (retryPolicy?['maxRetries']) {
    final int count => count,
    _ => null,
  };

  /// Where a newly typed key goes.
  String get keyRef => apiKeyEnv ?? deriveProviderKeyRef(id);

  /// `gw.example.com` from the Base URL.
  String get host => Uri.tryParse(baseUrl)?.host ?? baseUrl;
}

/// What a route assumes for a model entry that leaves a field empty: the
/// route's `defaultContextWindow` / `defaultMaxTokens` / `defaultInput`, else
/// the adapter's own (1M, 128K, text only).
class ModelDefaults {
  const ModelDefaults({
    this.contextWindow = piAiDefaultContextWindow,
    this.maxTokens = piAiDefaultMaxTokens,
    this.input = const ['text'],
  });

  factory ModelDefaults.of(ProviderProfile profile) => ModelDefaults(
    contextWindow: profile.defaultContextWindow ?? piAiDefaultContextWindow,
    maxTokens: profile.defaultMaxTokens ?? piAiDefaultMaxTokens,
    input: (profile.defaultInput?.isNotEmpty ?? false) ? profile.defaultInput! : const ['text'],
  );

  final int contextWindow;
  final int maxTokens;
  final List<String> input;
}

enum ProviderHealth {
  /// Registered, key stored.
  ready,

  /// The profile names a key the engine does not have.
  missingKey,

  /// The engine reports a configuration problem.
  misconfigured,

  /// Not registered (another adapter owns the route, or it is still loading).
  inactive,
}

/// The custom providers of the active engine, with what the engine knows
/// about each: stored key, registration, diagnostics.
class ProvidersSnapshot {
  const ProvidersSnapshot({
    required this.supported,
    this.writable = true,
    this.revision = 0,
    this.providers = const [],
    this.credentials = const {},
    this.registered,
    this.diagnostics = const {},
    this.local = true,
    this._hostLabel,
  });

  /// The engine mounts the pi-ai adapter.
  final bool supported;

  /// The engine's settings accept writes.
  final bool writable;

  /// Revision of the pi-ai section, sent back on edits.
  final int revision;
  final List<CustomProvider> providers;

  /// `credentials/describe` by reference.
  final Map<String, CredentialStatus> credentials;

  /// Registered routes; null when unknown.
  final Set<String>? registered;

  /// Configuration diagnostics by route.
  final Map<String, String> diagnostics;
  final bool local;
  final String? _hostLabel;
  String get hostLabel => _hostLabel ?? appL10n.commonThisPhone;

  CustomProvider? byId(String id) {
    for (final p in providers) {
      if (p.id == id) return p;
    }
    return null;
  }

  Set<String> get takenIds => {for (final p in providers) p.id};

  ProviderHealth healthOf(CustomProvider p) {
    if (diagnostics[p.id] != null) return ProviderHealth.misconfigured;
    final ref = p.apiKeyEnv;
    if (ref != null && credentials[ref]?.configured != true) return ProviderHealth.missingKey;
    final registered = this.registered;
    if (registered != null && !registered.contains(p.id)) return ProviderHealth.inactive;
    return ProviderHealth.ready;
  }

  bool keyStored(CustomProvider p) => p.apiKeyEnv != null && credentials[p.apiKeyEnv]?.configured == true;
}

/// What the add / edit form submits.
class ProviderDraft {
  const ProviderDraft({
    required this.name,
    required this.api,
    required this.baseUrl,
    this.apiKey = '',
    this.useSystemRole,
    this.defaultContextWindow,
    this.defaultMaxTokens,
    this.maxRetries,
    this.models = const [],
    this.headers,
  });

  /// Empty: the Base URL's host is used.
  final String name;
  final ProviderApi api;

  /// Already normalized ([normalizeBaseUrl]).
  final String baseUrl;

  /// Empty when editing: keep the stored key.
  final String apiKey;
  final bool? useSystemRole;
  final ProviderLimitEdit? defaultContextWindow;
  final ProviderLimitEdit? defaultMaxTokens;
  final ProviderLimitEdit? maxRetries;
  final List<ProviderModelSpec> models;

  /// Null keeps the stored map; an empty map explicitly clears it.
  final Map<String, String>? headers;

  String get effectiveName {
    final trimmed = name.trim();
    if (trimmed.isNotEmpty) return trimmed;
    return Uri.tryParse(baseUrl)?.host ?? baseUrl;
  }
}

// ── Validation ───────────────────────────────────────────────────────────────

/// The engine supplies request attribution; the form does not edit it.
bool isReservedProviderHeader(String name) => name.toLowerCase() == 'user-agent';

/// HTTP field names and values accepted by the engine's Fetch client.
/// Empty rows are ignored; empty values are valid. Names are case-insensitive.
String? providerHeadersError(Iterable<MapEntry<String, String>> rows) {
  final names = <String>{};
  for (final row in rows) {
    final name = row.key.trim();
    if (name.isEmpty && row.value.isEmpty) continue;
    if (!RegExp(r"^[!#$%&'*+.^_`|~0-9A-Za-z-]+$").hasMatch(name)) {
      return appL10n.engineProviderHeaderInvalidName;
    }
    if (isReservedProviderHeader(name)) return appL10n.engineProviderHeaderReserved;
    if (!names.add(name.toLowerCase())) return appL10n.engineProviderHeaderDuplicate;
    if (row.value.codeUnits.any((unit) => unit != 9 && (unit < 32 || unit == 127 || unit > 255))) {
      return appL10n.engineProviderHeaderInvalidValue;
    }
  }
  return null;
}

/// A Vertex collection may also be a gateway or a project in a specific
/// location. Only expand a bare project ID; preserve the user's full URL.
String vertexBaseUrl(String raw) {
  final value = raw.trim();
  return RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9-]*$').hasMatch(value)
      ? 'https://aiplatform.googleapis.com/v1beta1/projects/$value/locations/global'
      : value;
}

/// After [baseUrlError] succeeds, trims and removes one matching protocol endpoint.
/// Trailing slashes are dropped first.
/// Otherwise Anthropic drops a trailing `/v1`, as its SDK appends `/v1/messages`.
/// Other base paths are kept; OpenAI-style endpoints are not given a `/v1`.
String normalizeBaseUrl(String raw, ProviderApi api) {
  final url = raw.trim().replaceFirst(RegExp(r'/+$'), '');
  final uri = Uri.parse(url);
  final pattern = switch (api) {
    ProviderApi.openaiCompletions => r'/chat/completions$',
    ProviderApi.openaiResponses => r'/responses$',
    ProviderApi.anthropicMessages => r'/(?:v1/)?messages$',
    ProviderApi.googleVertex => null,
  };
  if (pattern == null) return vertexBaseUrl(url);
  final endpoint = RegExp(pattern, caseSensitive: false).firstMatch(uri.path)?.group(0);
  // Match the path, never the authority; retain the original escaped prefix.
  if (endpoint != null && url.toLowerCase().endsWith(endpoint.toLowerCase())) {
    return url.substring(0, url.length - endpoint.length);
  }
  if (api == ProviderApi.anthropicMessages && uri.path.endsWith('/v1') && url.endsWith('/v1')) {
    return url.substring(0, url.length - 3);
  }
  return url;
}

/// Field error for a Base URL, or null.
String? baseUrlError(String raw) {
  final url = raw.trim();
  if (url.isEmpty) return appL10n.stateProviderUrlRequired;
  final uri = Uri.tryParse(url);
  if (uri == null ||
      url.contains(RegExp(r'\s')) ||
      !(uri.isScheme('http') || uri.isScheme('https')) ||
      uri.host.isEmpty) {
    return appL10n.stateProviderUrlInvalid;
  }
  if (uri.hasQuery || uri.hasFragment) return appL10n.stateProviderUrlSuffix;
  return null;
}

/// Whitespace a paste may have picked up; keys never contain any.
String normalizeProviderKey(String raw) => raw.replaceAll(RegExp(r'\s'), '');

/// A pasted service account includes a private key. After whitespace
/// normalization it can look like a valid bearer key to a gateway.
String? serviceAccountKeyError(String key) =>
    key.startsWith('{') && key.contains('"type":"service_account"') ? appL10n.stateProviderKeyServiceAccount : null;

/// Field error for an already normalized key, or null. Mirrors the official
/// page's checks: printable ASCII only, not a `NAME=value` line, not quoted.
String? providerKeyError(String key, {required bool required}) {
  if (key.isEmpty) return required ? appL10n.stateProviderKeyRequired : null;
  if (RegExp(r'^[A-Z][A-Z0-9_]*=[^=]').hasMatch(key)) return appL10n.stateProviderKeyOnly;
  if (serviceAccountKeyError(key) case final error?) return error;
  final first = key[0];
  if ((first == '"' || first == "'" || first == '`') && key.length > 1 && key.endsWith(first)) {
    return appL10n.stateProviderKeyQuotes;
  }
  if (!RegExp(r'^[\x21-\x7E]+$').hasMatch(key)) return appL10n.stateProviderKeyInvalid;
  return null;
}

/// Field error for a model id typed by hand, or null.
String? modelIdError(String raw, Iterable<String> taken) {
  final id = raw.trim();
  if (id.isEmpty) return appL10n.stateProviderModelRequired;
  if (id.contains(RegExp(r'\s'))) return appL10n.stateProviderModelSpaces;
  if (taken.contains(id)) return appL10n.stateProviderAlreadyAdded;
  return null;
}

/// Lower-case ASCII letters and digits of [text], runs joined by `-`, at most
/// [max] characters: `My GW (测试) 2` → `my-gw-2`; all-Chinese text → ``.
String providerSlug(String text, {int max = 24}) {
  final words = RegExp(r'[a-z0-9]+').allMatches(text.toLowerCase()).map((m) => m.group(0)!);
  var slug = words.join('-');
  if (slug.length > max) slug = slug.substring(0, max).replaceFirst(RegExp(r'-+$'), '');
  return slug;
}

/// A fresh route id `custom-<slug>`: from the name, else the Base URL's host
/// (without `api.` / `www.` and the top-level domain), else four random
/// characters; `-2`, `-3` … when taken. Always matches
/// [providerRoutePattern].
String newProviderId({required String name, required String baseUrl, required Set<String> taken, Random? random}) {
  var slug = providerSlug(name);
  if (slug.isEmpty) {
    final host = Uri.tryParse(baseUrl)?.host ?? '';
    final labels = host.split('.').where((l) => l.isNotEmpty).toList();
    if (labels.length > 1 && !RegExp(r'^\d+$').hasMatch(labels.last)) labels.removeLast();
    if (labels.length > 1 && (labels.first == 'api' || labels.first == 'www')) labels.removeAt(0);
    slug = providerSlug(labels.join('-'));
  }
  if (slug.isEmpty) {
    final rng = random ?? Random.secure();
    const letters = 'abcdefghijkmnpqrstuvwxyz23456789';
    slug = List.generate(4, (_) => letters[rng.nextInt(letters.length)]).join();
  }
  final base = 'custom-$slug';
  var id = base;
  for (var n = 2; taken.contains(id); n++) {
    id = '$base-$n';
  }
  return id;
}

// An imported profile can already use the name derived from another route.
// Only choose a fresh name when a route does not yet have an explicit reference.
String _availableKeyRef(String id, Iterable<String?> references) {
  final taken = references.toSet();
  var key = deriveProviderKeyRef(id);
  for (var n = 2; taken.contains(key); n++) {
    key = deriveProviderKeyRef('$id-$n');
  }
  return key;
}

/// An editable count must round-trip. For example, the compact label for
/// 65536 is 64K, but the token parser reads that as exactly 64000.
String editableTokenCount(int value) {
  final label = formatTokens(value);
  return parseTokenCount(label) == value ? label : value.toString();
}

/// A token count as typed: `131072`, `128K`, `1.5M`, `200k` (K is 1000, M a
/// million, as model capacities are quoted; separators and spaces ignored).
/// Null when empty, not a count, or not a whole positive number.
int? parseTokenCount(String raw) {
  final text = raw.replaceAll(RegExp(r'[\s,_]'), '');
  final match = RegExp(r'^(\d+(?:\.\d+)?)([kKmM])?$').firstMatch(text);
  if (match == null) return null;
  final scale = switch (match.group(2)?.toLowerCase()) {
    'k' => 1000,
    'm' => 1000000,
    _ => 1,
  };
  final scaled = double.parse(match.group(1)!) * scale;
  final rounded = scaled.round();
  if ((scaled - rounded).abs() > 1e-6 || rounded <= 0) return null;
  return rounded;
}

/// Field error for a token count, or null (empty is fine: the default).
String? tokenCountError(String raw) {
  if (raw.trim().isEmpty) return null;
  return parseTokenCount(raw) == null ? appL10n.stateProviderTokenCountInvalid : null;
}

// ── Errors ───────────────────────────────────────────────────────────────────

/// A failure already worded for the user.
class ProviderFailure implements Exception {
  const ProviderFailure(this.message, {this.savedId, this.savedKeyRef});

  final String message;

  /// The profile was written. The form can retry the unfinished credential
  /// write without creating another route.
  final String? savedId;
  final String? savedKeyRef;

  @override
  String toString() => message;
}

// Use the configured endpoint, never a host echoed in an engine failure. No DNS lookup.
bool _lanEndpoint(String? url) {
  if (url == null) return false;
  final host = Uri.tryParse(url)?.host;
  if (host == null || host.isEmpty) return false;
  if (host.endsWith('.local')) return true;
  final address = InternetAddress.tryParse(host);
  if (address == null) return false;
  if (address.isLinkLocal) return true;
  final bytes = address.rawAddress;
  if (bytes.length == 16) return bytes.first & 0xfe == 0xfc;
  return bytes[0] == 10 ||
      (bytes[0] == 172 && bytes[1] >= 16 && bytes[1] <= 31) ||
      (bytes[0] == 192 && bytes[1] == 168);
}

/// A short explanation of an error from the engine or the endpoint behind it.
String describeProviderError(Object error, {String? baseUrl}) {
  if (error is ProviderFailure) return error.message;
  if (error is DshRemoteException) {
    final message = error.message;
    final code = error.code;
    if (code == 'settings/conflict') return appL10n.stateProviderConflict;
    if (code == 'settings/rejected') {
      if (RegExp(r'\b(EACCES|EROFS|EPERM)\b').hasMatch(message)) return appL10n.statePluginConfigReadOnly;
      if (message.contains('llm-pi-ai:')) return appL10n.stateProviderConfigRejected;
      return appL10n.stateProviderWriteRejected;
    }
    if (code == 'credential/rejected') return credentialRejectionReason(message);
    if (code == 'MISSING_CREDENTIAL') return appL10n.stateMissingProviderCredential;
    if (code == 'gateway/method-not-found' || code == 'gateway/not-found' || code == 'METHOD_NOT_FOUND') {
      return appL10n.stateProviderUnsupported;
    }
    if (error.isGatewayError) {
      final reason = engineErrorReason(error);
      if (reason != null) return reason;
    }
    final status = RegExp(r'answered (\d{3})').firstMatch(message)?.group(1);
    if (status != null) {
      return switch (int.parse(status)) {
        401 || 403 => appL10n.stateProviderKeyRejected,
        404 => appL10n.stateProviderModelsMissing,
        429 => appL10n.stateProviderRateLimited,
        >= 500 => appL10n.stateProviderServiceUnavailable(int.parse(status)),
        _ => appL10n.stateProviderServiceStatus(int.parse(status)),
      };
    }
    if (message.contains('answered with more than')) return appL10n.stateProviderResponseTooLarge;
    if (message.contains('could not reach')) {
      return _lanEndpoint(baseUrl) ? appL10n.stateProviderLanUnreachable : appL10n.stateProviderUnreachable;
    }
    if (message.contains('did not answer with JSON') || message.contains('neither a "data" array')) {
      return appL10n.stateProviderModelsUnreadable;
    }
    if (message.contains('has no model listing')) return appL10n.stateProviderManualModels;
    if (message.contains('API key is blank') || message.contains('no HTTP header can carry')) {
      return appL10n.stateProviderKeyInvalid;
    }
    if (message.contains('aborted')) return appL10n.commonCancelled;
    if (message.contains('llm-pi-ai:')) return appL10n.stateProviderConfigRejected;
    return appL10n.commonFailedTryAgain;
  }
  if (engineUnreachable(error)) return appL10n.commonEngineUnreachable;
  if (error is DshHttpException) return appL10n.stateEngineHttpRejected(error.statusCode);
  return appL10n.commonFailedTryAgain;
}

// ── Providers ────────────────────────────────────────────────────────────────

/// The active engine as a [ProviderBackend]; null while not connected.
final providerBackendProvider = Provider<ProviderBackend?>((ref) {
  final conn = ref.watch(readListLiveConnectionProvider);
  if (conn == null) return null;
  return ClientProviderBackend(conn.client, isLocal: conn.isLocal, hostLabel: conn.label);
});

/// The active engine's custom providers, re-read whenever the engine says
/// the pi-ai section, a credential or the route set changed. Null while not
/// connected.
final customProvidersProvider = FutureProvider.autoDispose<ProvidersSnapshot?>((ref) async {
  final backend = ref.watch(providerBackendProvider);
  if (backend == null) return null;
  final identity = ref.watch(readListIdentityProvider);
  final cache = ref.read(readListCacheProvider);
  ProvidersSnapshot finish(ProvidersSnapshot value) {
    if (ref.mounted) {
      cache.stamp(value, identity, backend is ClientProviderBackend ? backend.client : backend);
      cache.put(readListKey(identity, ReadListKind.providers), value, () => CachedProviders(value));
    }
    return value;
  }

  final sub = backend.changes.listen((_) => ref.invalidateSelf());
  ref.onDispose(() => unawaited(sub.cancel()));

  final settings = await backend.read();
  if (settings == null) {
    return finish(ProvidersSnapshot(supported: false, local: backend.isLocal, hostLabel: backend.hostLabel));
  }
  final refs = {for (final p in settings.profiles) ?_configuredKeyRef(p)}.toList();
  // Best effort: the list still shows without them.
  final (credentials, registered, diagnostics) = await (
    refs.isEmpty
        ? Future.value(const <String, CredentialStatus>{})
        : backend.credentials(refs).catchError((Object _) => const <String, CredentialStatus>{}),
    backend.registeredRoutes().then<Set<String>?>((r) => r).catchError((Object _) => null),
    backend.diagnostics().catchError((Object _) => const <String, String>{}),
  ).wait;
  return finish(
    ProvidersSnapshot(
      supported: true,
      writable: settings.writable,
      revision: settings.revision,
      providers: [
        for (final p in settings.profiles)
          if (!isSubscriptionRoute(p)) CustomProvider.fromProfile(p, removable: settings.removable(p.route)),
      ],
      credentials: credentials,
      registered: registered,
      diagnostics: diagnostics,
      local: backend.isLocal,
      hostLabel: backend.hostLabel,
    ),
  );
});

/// Display DTOs have no headers, URLs, key references or write revision.
/// The current raw snapshot remains the only edit/add authority.
final providerListViewProvider = Provider.autoDispose<ReadListView<CachedProviders>>((ref) {
  final source = ref.watch(customProvidersProvider);
  final identity = ref.watch(readListIdentityProvider);
  final backend = ref.watch(providerBackendProvider);
  final connection = ref.watch(readListLiveConnectionProvider);
  final client = backend is ClientProviderBackend ? connection?.client : backend;
  final cache = ref.watch(readListCacheProvider);
  ref.watch(readListCacheChangesProvider);
  final raw = source.value;
  final current = raw != null && cache.current(raw, identity, client);
  final ready = current && !source.isLoading && !source.hasError;
  final status = source.hasError
      ? ReadListStatus.failed
      : client == null
      ? ReadListStatus.offline
      : ReadListStatus.updating;
  // Keep rows visible during a refresh. An unsupported response has no
  // rows and only describes the live host that answered, not its replacement.
  if (ready || (current && raw.supported)) {
    return ReadListView(authoritative: true, readOnly: !ready, status: ready ? ReadListStatus.current : status);
  }
  final last = cache.get<CachedProviders>(readListKey(identity, ReadListKind.providers));
  return ReadListView(
    value: last?.supported == true ? last : null,
    readOnly: true,
    status: status,
  );
});

// A settings push updates the write revision while a form is open. Reapply
// only the fields edited in that form to the models at the new revision.
List<ProviderModelSpec> _mergeModelEdits(
  List<ProviderModelSpec> original,
  List<ProviderModelSpec> edited,
  List<ProviderModelSpec> latest,
) {
  if (identical(original, latest)) return edited;
  Never conflict() => throw ProviderFailure(appL10n.stateProviderConflict);
  if (original.length != latest.length) conflict();
  final result = [...edited];
  for (var i = 0; i < original.length; i++) {
    final old = original[i];
    final current = latest[i];
    if (old.id != current.id) conflict();
    if (identical(old, current) || jsonEncode(old) == jsonEncode(current)) continue;
    final index = result.indexWhere((m) => m.id == old.id);
    if (index < 0) conflict(); // Removed here, edited elsewhere.
    if (identical(result[index], old)) {
      result[index] = current;
      continue;
    }
    final before = old.toJson();
    final after = result[index].toJson();
    final merged = current.toJson();
    for (final field in {...before.keys, ...after.keys}) {
      final was = jsonEncode(before[field]);
      final next = jsonEncode(after[field]);
      if (was == next) continue;
      final now = jsonEncode(merged[field]);
      if (now != was && now != next) conflict();
      if (after.containsKey(field)) {
        merged[field] = after[field];
      } else {
        merged.remove(field);
      }
    }
    result[index] = ProviderModelSpec.fromJson(merged)!;
  }
  return result;
}

/// Writes go to the active engine (wherever the chat is pointed). Keys typed
/// while the local engine is active are also kept on the phone for
/// self-heal; keys for a remote host stay on that host only.
class ProviderActions {
  ProviderActions(this._ref, {this._bindingStore = const PhoneOperatorCredentialStore()});

  final PhoneOperatorCredentialStore _bindingStore;

  final Ref _ref;

  ProviderBackend get _backend =>
      _ref.read(providerBackendProvider) ?? (throw ProviderFailure(appL10n.stateProviderOffline));

  ProvidersSnapshot? get _snapshot => _ref.read(customProvidersProvider).value;

  CustomProvider _editTarget(CustomProvider original, ProvidersSnapshot? snapshot) {
    if (snapshot == null || !snapshot.supported) return original;
    final current = snapshot.byId(original.id);
    if (current == null ||
        current.apiKeyEnv != original.apiKeyEnv ||
        current.baseUrl != original.baseUrl ||
        current.api != original.api) {
      throw ProviderFailure(appL10n.stateProviderConflict);
    }
    return current;
  }

  /// Asks the endpoint for its models. An OpenAI-style Base URL without a
  /// path that answers 404 is tried once more with `/v1` appended; the URL
  /// that worked comes back with the models.
  Future<({List<DiscoveredModel> models, String baseUrl})> discover({
    required ProviderApi api,
    required String baseUrl,
    String apiKey = '',
    String? existingId,
    Map<String, String>? headers,
  }) async {
    final backend = _backend;
    Future<List<DiscoveredModel>> ask(String url) => backend.discover(
      provider: existingId,
      baseUrl: url,
      api: api,
      apiKey: apiKey.isEmpty ? null : apiKey,
      headers: headers,
    );
    try {
      return (models: await ask(baseUrl), baseUrl: baseUrl);
    } on DshRemoteException catch (error) {
      final uri = Uri.tryParse(baseUrl);
      final bare = uri != null && (uri.path.isEmpty || uri.path == '/');
      final notFound = RegExp(r'answered 404').hasMatch(error.message);
      if (api == ProviderApi.anthropicMessages || !bare || !notFound) rethrow;
      final withV1 = '$baseUrl/v1';
      return (models: await ask(withV1), baseUrl: withV1);
    }
  }

  /// Creates (no [existing]) or updates a provider on the active engine and
  /// stores its key. The profile is written first, then the key, as the
  /// official page does; if only the key fails, the [ProviderFailure] carries
  /// the new id.
  Future<String> save(ProviderDraft draft, {CustomProvider? existing}) async {
    final backend = _backend;
    final firstKey = existing != null && existing.apiKeyEnv == null && draft.apiKey.isNotEmpty;
    final before = _snapshot ?? (firstKey ? await _ref.read(customProvidersProvider.future) : null);
    final target = existing == null ? null : _editTarget(existing, before);
    final models = existing == null ? draft.models : _mergeModelEdits(existing.models, draft.models, target!.models);
    _ref.read(readListCredentialEpochProvider.notifier).advance();
    final name = draft.effectiveName;
    final String id;
    final String keyRef;
    if (existing == null) {
      // Read back first: the id must not land on a route someone just added.
      final current = await backend.read();
      if (current == null) throw ProviderFailure(appL10n.stateProviderUnsupported);
      if (!current.writable) throw ProviderFailure(appL10n.engineProvidersReadOnly);
      id = newProviderId(
        name: draft.name,
        baseUrl: draft.baseUrl,
        taken: {...current.profiles.map((p) => p.route), ...?before?.takenIds},
      );
      keyRef = _availableKeyRef(id, current.profiles.map(_configuredKeyRef));
      await backend.create(
        ProviderProfile(
          route: id,
          displayName: name,
          api: draft.api.wire,
          baseUrl: draft.baseUrl,
          apiKeyEnv: draft.apiKey.isEmpty ? null : keyRef,
          useSystemRole: draft.useSystemRole ?? false,
          defaultContextWindow: draft.defaultContextWindow?.value,
          defaultMaxTokens: draft.defaultMaxTokens?.value,
          retryPolicy: switch (draft.maxRetries?.value) {
            final count? => {'mode': 'normal', 'maxRetries': count},
            null => null,
          },
          models: models,
          headers: draft.headers ?? const {},
        ),
        // The profile write replaces the entire route. Use the revision that
        // chose its name so a concurrent addition cannot be overwritten.
        expectedRevision: current.revision,
      );
    } else {
      id = existing.id;
      final current = target!;
      keyRef = current.apiKeyEnv ?? _availableKeyRef(id, before?.providers.map((p) => p.apiKeyEnv) ?? const []);
      // A push can refresh a channel while its editor stays open. Keep fields
      // the user left alone and flag conflicting edits before writing any key.
      T merge<T>(T was, T edited, T now) {
        if (was == edited) return now;
        if (was != now && edited != now) throw ProviderFailure(appL10n.stateProviderConflict);
        return edited;
      }

      ProviderLimitEdit? limit(ProviderLimitEdit? edit, int was, int now, int fallback) {
        if (edit == null || was == now) return edit;
        merge(was, edit.value ?? fallback, now);
        return null;
      }

      final retries = draft.maxRetries;
      if (retries != null &&
          (!current.canEditRetries ||
              (existing.maxRetries != current.maxRetries && retries.value != current.maxRetries))) {
        throw ProviderFailure(appL10n.stateProviderConflict);
      }
      if (draft.headers != null &&
          !mapEquals(existing.headers, current.headers) &&
          !mapEquals(draft.headers, current.headers)) {
        throw ProviderFailure(appL10n.stateProviderConflict);
      }
      await backend.update(
        id,
        displayName: merge(existing.displayName, name, current.displayName),
        api: draft.api,
        baseUrl: draft.baseUrl,
        // A keyless route gets its reference once a key is typed.
        apiKeyEnv: current.apiKeyEnv == null && draft.apiKey.isNotEmpty ? keyRef : null,
        useSystemRole: draft.useSystemRole,
        defaultContextWindow: limit(
          draft.defaultContextWindow,
          existing.defaults.contextWindow,
          current.defaults.contextWindow,
          piAiDefaultContextWindow,
        ),
        defaultMaxTokens: limit(
          draft.defaultMaxTokens,
          existing.defaults.maxTokens,
          current.defaults.maxTokens,
          piAiDefaultMaxTokens,
        ),
        models: models,
        headers: draft.headers,
        maxRetries: retries?.value == current.maxRetries ? null : retries,
        expectedRevision: before?.revision,
      );
      if (backend.isLocal) {
        await _ref
            .read(settingsProvider.notifier)
            .followProvider(id, api: draft.api, baseUrl: draft.baseUrl, headers: draft.headers);
      }
    }
    try {
      if (draft.apiKey.isNotEmpty) {
        try {
          await backend.storeKey(keyRef, draft.apiKey);
        } catch (error) {
          throw ProviderFailure(
            appL10n.stateProviderKeySaveFailed(describeProviderError(error)),
            savedId: id,
            savedKeyRef: keyRef,
          );
        }
        if (backend.isLocal) {
          final bindsOperator = !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
          try {
            await _ref.read(settingsProvider.notifier).saveProviderKey(id, draft.apiKey);
            if (bindsOperator) {
              await _bindingStore.save(
                id,
                api: draft.api,
                baseUrl: draft.baseUrl,
                keyRef: keyRef,
                key: draft.apiKey,
                headers: draft.headers ?? before?.byId(id)?.headers ?? existing?.headers ?? const {},
              );
            }
          } catch (_) {
            if (bindsOperator) {
              throw ProviderFailure(
                '${appL10n.commonThisPhone} · ${appL10n.shellSaveTryAgain}',
                savedId: id,
                savedKeyRef: keyRef,
              );
            }
            // On other platforms this local copy is only a best-effort self-heal.
          }
        }
      }
    } finally {
      _ref
        ..invalidate(customProvidersProvider)
        // Model edits keep the route set as it was, so the engine announces no
        // adapter change; the picker re-reads its thinking levels now.
        ..invalidate(modelCatalogProvider);
    }
    return id;
  }

  /// Replaces one model of [provider] (matched by id) with [model]: only the
  /// `models` list is written, so nothing else of the profile changes.
  Future<void> saveModel(CustomProvider provider, ProviderModelSpec model) async {
    final backend = _backend;
    final snapshot = _snapshot;
    final current = _editTarget(provider, snapshot);
    List<ProviderModelSpec> matching(CustomProvider p) => p.models.where((m) => m.id == model.id).toList();
    final updated = _mergeModelEdits(matching(provider), [model], matching(current)).single;
    _ref.read(readListCredentialEpochProvider.notifier).advance();
    await backend.update(
      provider.id,
      models: [for (final m in current.models) m.id == model.id ? updated : m],
      expectedRevision: snapshot?.revision,
    );
    _ref
      ..invalidate(customProvidersProvider)
      ..invalidate(modelCatalogProvider);
  }

  /// Removes the route and, when no other route shares it, the key it named
  /// (the official page does the same for keys it manages).
  Future<void> delete(CustomProvider provider) async {
    final backend = _backend;
    final snapshot = _snapshot;
    final current = _editTarget(provider, snapshot);
    _ref.read(readListCredentialEpochProvider.notifier).advance();
    await backend.remove(provider.id, expectedRevision: snapshot?.revision);
    final ref = current.apiKeyEnv;
    final shared = snapshot?.providers.any((p) => p.id != provider.id && p.apiKeyEnv == ref) ?? false;
    if (ref != null && !shared && snapshot?.credentials[ref]?.writable != false) {
      try {
        await backend.clearKey(ref);
      } catch (_) {
        // The route is gone; a leftover credential is harmless.
      }
    }
    if (backend.isLocal) {
      try {
        await _ref.read(settingsProvider.notifier).removeProviderKey(provider.id);
        if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
          await _bindingStore.delete(provider.id);
        }
      } catch (_) {}
    }
    _ref
      ..invalidate(customProvidersProvider)
      ..invalidate(modelCatalogProvider);
  }

  /// A cheap health check: the endpoint's model listing with the stored key
  /// (`GET /models`, no tokens spent). Returns how many models it lists.
  Future<int> test(CustomProvider provider) async {
    final models = await _backend.discover(provider: provider.id, baseUrl: provider.baseUrl, api: provider.api);
    return models.length;
  }
}

final providerActionsProvider = Provider<ProviderActions>(ProviderActions.new);
