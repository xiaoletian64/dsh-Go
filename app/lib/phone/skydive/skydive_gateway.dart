import 'dart:convert';

import '../../secrets/secure_storage.dart';

/// A separate Skydive-v1 WebRTC peer, never an OAuth token exchange URL.
/// Store the key, its only destination and the account selection together.
class SkydiveGateway {
  const SkydiveGateway._(this.endpoint, this._apiKey, this.model, this.enabled);

  final Uri endpoint;
  final String _apiKey;
  final String? model;
  final bool enabled;

  static SkydiveGateway? configure({
    required String address,
    required String key,
    String? model,
    SkydiveGateway? saved,
  }) {
    final input = address.trim();
    final url = Uri.tryParse(input);
    if (url == null ||
        !input.startsWith('https://') ||
        input.contains(RegExp(r'[\s\\@]')) ||
        url.host.isEmpty ||
        url.hasQuery ||
        url.hasFragment ||
        url.userInfo.isNotEmpty ||
        url.port < 1 ||
        url.port > 65535) {
      return null;
    }
    // An edit must never forward the saved secret to a different receiver.
    final secret = key.trim().isEmpty && saved?.endpoint == url ? saved!._apiKey : key.trim();
    if (!RegExp(r'^[!-~]+$').hasMatch(secret)) return null;
    final slug = model?.trim() ?? '';
    if (slug.isNotEmpty && !RegExp(r'^[a-z0-9][a-z0-9_-]{0,63}$').hasMatch(slug)) return null;
    return SkydiveGateway._(url, secret, slug.isEmpty ? null : slug, true);
  }

  SkydiveGateway disabled() => SkydiveGateway._(endpoint, _apiKey, model, false);

  Map<String, String> get channelFields => {'gatewayUrl': endpoint.toString(), 'gatewayKey': _apiKey, 'model': ?model};

  @override
  String toString() => 'SkydiveGateway(${endpoint.host}, enabled: $enabled)';
}

class SkydiveGatewayStore {
  const SkydiveGatewayStore([this._storage = const AppSecureStorage()]);

  static const _key = 'dsh_skydive_gateway_v1';
  final AppSecureStorage _storage;

  Future<SkydiveGateway?> read() async {
    final raw = await _storage.read(key: _key);
    if (raw == null) return null;
    final saved = jsonDecode(raw) as Map<String, dynamic>;
    final gateway = SkydiveGateway.configure(
      address: saved['gatewayUrl'] as String,
      key: saved['gatewayKey'] as String,
      model: saved['model'] as String?,
    );
    if (gateway == null) throw const FormatException('Invalid saved Skydive service');
    return (saved['enabled'] as bool) ? gateway : gateway.disabled();
  }

  Future<void> save(SkydiveGateway? gateway) => gateway == null
      ? _storage.delete(key: _key)
      : _storage.write(key: _key, value: jsonEncode({...gateway.channelFields, 'enabled': gateway.enabled}));
}
