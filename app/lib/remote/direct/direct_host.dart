import 'dart:io';
import 'dart:math';

/// A running DSH Web instance. The endpoint is immutable for a host id so
/// drafts, cached conversations and authentication never move to a new server.
class DirectHost {
  const DirectHost({required this.id, required this.name, required this.url, this.loginRevision = 0});

  factory DirectHost.create(String name, Uri url) {
    final random = Random.secure();
    final id = List.generate(12, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
    return DirectHost(id: 'direct-$id', name: name, url: url);
  }

  final String id;
  final String name;
  final Uri url;
  // The endpoint id survives a new login. Offline copies belong to one login.
  final int loginRevision;

  static Uri? parseUrl(String input) {
    try {
      final uri = Uri.parse(input.trim());
      if (uri.host.isEmpty || uri.userInfo.isNotEmpty || uri.hasQuery || uri.hasFragment) return null;
      if (uri.port < 1 || uri.port > 65535) return null;
      final loopback = uri.host == 'localhost' || InternetAddress.tryParse(uri.host)?.isLoopback == true;
      if (uri.scheme != 'https' && !(uri.scheme == 'http' && loopback)) return null;
      return uri.replace(path: uri.path.replaceFirst(RegExp(r'/+$'), ''));
    } on FormatException {
      return null;
    }
  }

  Map<String, Object> toJson() => {
    'id': id,
    'name': name,
    'url': url.toString(),
    if (loginRevision != 0) 'loginRevision': loginRevision,
  };

  static DirectHost? fromJson(Object? raw) {
    if (raw case {'id': final String id, 'name': final String name, 'url': final String address}) {
      final url = parseUrl(address);
      if (url != null) {
        return DirectHost(id: id, name: name, url: url, loginRevision: raw['loginRevision'] as int? ?? 0);
      }
    }
    return null;
  }
}
