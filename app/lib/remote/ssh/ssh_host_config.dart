import 'dart:math' as math;

/// How an SSH host authenticates. The secret itself lives in the
/// [SecretStore] under [SshSecrets] keys, never in this config.
enum SshAuthMethod { password, privateKey, none }

const defaultDshHost = '127.0.0.1';

/// Whether the app owns the remote DSH process, attaches to one, or skips DSH
/// completely (pure agent-host mode over SSH).
enum SshDshMode {
  managed,
  attachOnly,
  none;

  /// A bare host as seen by sshd. The port and login token are separate fields.
  String? resolveRemoteHost(Object? value) {
    if (this != attachOnly || value == null) return defaultDshHost;
    if (value is! String) return null;
    final input = value.trim();
    if (input.isEmpty) return defaultDshHost;
    try {
      final host = Uri(host: input).host;
      return host.isEmpty || host.contains('%') ? null : host;
    } on FormatException {
      return null;
    }
  }

  /// Only attach mode needs a port. An unfinished entry in the hidden field
  /// must not make a managed or agent-only host impossible to restore.
  int? resolveRemotePort(Object? value) {
    if (value is int && value > 0 && value <= 65535) return value;
    return this == attachOnly ? null : 3080;
  }
}

/// The remote `dsh web` launch command used when none is configured.
const defaultDshLaunchCommand = 'dsh web';

/// One saved SSH host. Persisted as JSON in SharedPreferences (no secrets).
class SshHostConfig {
  const SshHostConfig({
    required this.id,
    required this.name,
    required this.host,
    this.port = 22,
    required this.user,
    this.auth = SshAuthMethod.password,
    this.launchCommand = defaultDshLaunchCommand,
    this.dshMode = SshDshMode.managed,
    this.remoteHost = defaultDshHost,
    this.remotePort = 3080,
    this.attachTokenFile,
    this.compression = true,
    this.joinHive = false,
    this.workingDirectory,
    this.hostKeyType,
    this.hostKeyFingerprint,
  });

  /// Stable id (`ssh-<hex>`); also the secret-store namespace.
  final String id;

  /// What the person calls it ("电脑", "家里的 Mac").
  final String name;
  final String host;
  final int port;
  final String user;
  final SshAuthMethod auth;
  final SshDshMode dshMode;

  /// Destination reached from the SSH host in attach-only mode.
  final String remoteHost;
  final int remotePort;

  String get _effectiveDshHost => dshMode == SshDshMode.attachOnly ? remoteHost : defaultDshHost;
  bool get customDshHost => _effectiveDshHost != defaultDshHost;

  /// Optional SFTP path on the SSH host, never the contents of that file.
  final String? attachTokenFile;

  /// Negotiate delayed SSH compression when supported by the server.
  final bool compression;

  /// Join cross-device Hive concurrently alongside other hosts (requires a pinned host key).
  final bool joinHive;

  /// Shell command that starts DSH's web server on the remote. dsh-app appends
  /// `--host 127.0.0.1 --port 0 --no-open`.
  final String launchCommand;

  /// Default cwd for new conversations on this host (and where `dsh web`
  /// starts). `~/…` is expanded on the remote. Null: DSH's own default.
  final String? workingDirectory;

  /// Pinned host key (trust on first use), e.g. `ssh-ed25519` and the
  /// OpenSSH `SHA256:…` fingerprint. Null until the person accepts it.
  final String? hostKeyType;
  final String? hostKeyFingerprint;

  String get address => port == 22 ? '$user@$host' : '$user@$host:$port';

  bool get usesDefaultCommand => launchCommand.trim() == defaultDshLaunchCommand;

  /// Fields that require a new SSH session when they change (name and the
  /// pinned key don't).
  String get connectionKey => [
    host,
    port,
    user,
    auth.name,
    dshMode.name,
    if (customDshHost) remoteHost,
    remotePort,
    compression,
    launchCommand.trim(),
    if (dshMode == SshDshMode.attachOnly && attachTokenFile != null) attachTokenFile,
  ].join('\u0000');

  /// Changing where we connect forgets the pinned key: it belonged to the old
  /// machine.
  SshHostConfig copyWith({
    String? name,
    String? host,
    int? port,
    String? user,
    SshAuthMethod? auth,
    String? launchCommand,
    SshDshMode? dshMode,
    String? remoteHost,
    int? remotePort,
    String? Function()? attachTokenFile,
    bool? compression,
    bool? joinHive,
    String? Function()? workingDirectory,
    String? Function()? hostKeyType,
    String? Function()? hostKeyFingerprint,
  }) {
    final moved = (host != null && host != this.host) || (port != null && port != this.port);
    return SshHostConfig(
      id: id,
      name: name ?? this.name,
      host: host ?? this.host,
      port: port ?? this.port,
      user: user ?? this.user,
      auth: auth ?? this.auth,
      launchCommand: launchCommand ?? this.launchCommand,
      dshMode: dshMode ?? this.dshMode,
      remoteHost: remoteHost ?? this.remoteHost,
      remotePort: remotePort ?? this.remotePort,
      attachTokenFile: attachTokenFile != null ? attachTokenFile() : this.attachTokenFile,
      compression: compression ?? this.compression,
      joinHive: joinHive ?? this.joinHive,
      workingDirectory: workingDirectory != null ? workingDirectory() : this.workingDirectory,
      hostKeyType: hostKeyType != null ? hostKeyType() : (moved ? null : this.hostKeyType),
      hostKeyFingerprint: hostKeyFingerprint != null ? hostKeyFingerprint() : (moved ? null : this.hostKeyFingerprint),
    );
  }

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'host': host,
    'port': port,
    'user': user,
    'auth': auth.name,
    'launchCommand': launchCommand,
    'dshMode': dshMode.name,
    if (customDshHost) 'remoteHost': remoteHost,
    'remotePort': remotePort,
    if (attachTokenFile != null) 'attachTokenFile': attachTokenFile,
    'compression': compression,
    if (joinHive) 'joinHive': true,
    if (workingDirectory != null) 'workingDirectory': workingDirectory,
    if (hostKeyType != null) 'hostKeyType': hostKeyType,
    if (hostKeyFingerprint != null) 'hostKeyFingerprint': hostKeyFingerprint,
  };

  static SshHostConfig? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['id'];
    final host = raw['host'];
    final user = raw['user'];
    if (id is! String || host is! String || user is! String || id.isEmpty || host.isEmpty) return null;
    final name = raw['name'];
    final port = raw['port'];
    final command = raw['launchCommand'];
    final cwd = raw['workingDirectory'];
    final mode = switch (raw['dshMode']) {
      'attachOnly' => SshDshMode.attachOnly,
      'none' || 'agentHost' => SshDshMode.none,
      _ => SshDshMode.managed,
    };
    final remoteHost = mode.resolveRemoteHost(raw['remoteHost']);
    final remotePort = mode.resolveRemotePort(raw['remotePort']);
    if (remoteHost == null || remotePort == null) return null;
    final tokenFile = raw['attachTokenFile'];
    return SshHostConfig(
      id: id,
      name: name is String && name.trim().isNotEmpty ? name : host,
      host: host,
      port: port is int && port > 0 && port < 65536 ? port : 22,
      user: user,
      auth: SshAuthMethod.values.firstWhere((m) => m.name == raw['auth'], orElse: () => SshAuthMethod.password),
      launchCommand: command is String && command.trim().isNotEmpty ? command : defaultDshLaunchCommand,
      workingDirectory: cwd is String && cwd.trim().isNotEmpty ? cwd : null,
      dshMode: mode,
      remoteHost: remoteHost,
      remotePort: remotePort,
      attachTokenFile: tokenFile is String && tokenFile.trim().isNotEmpty ? tokenFile.trim() : null,
      compression: raw['compression'] is bool ? raw['compression'] as bool : true,
      joinHive: raw['joinHive'] == true,
      hostKeyType: raw['hostKeyType'] as String?,
      hostKeyFingerprint: raw['hostKeyFingerprint'] as String?,
    );
  }

  static String newId([math.Random? random]) {
    final r = random ?? math.Random.secure();
    final hex = List.generate(8, (_) => r.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
    return 'ssh-$hex';
  }

  @override
  bool operator ==(Object other) =>
      other is SshHostConfig &&
      other.id == id &&
      other.name == name &&
      other.host == host &&
      other.port == port &&
      other.user == user &&
      other.auth == auth &&
      other.launchCommand == launchCommand &&
      other.dshMode == dshMode &&
      other._effectiveDshHost == _effectiveDshHost &&
      other.remotePort == remotePort &&
      other.attachTokenFile == attachTokenFile &&
      other.compression == compression &&
      other.joinHive == joinHive &&
      other.workingDirectory == workingDirectory &&
      other.hostKeyType == hostKeyType &&
      other.hostKeyFingerprint == hostKeyFingerprint;

  @override
  int get hashCode => Object.hash(
    id,
    name,
    host,
    port,
    user,
    auth,
    launchCommand,
    dshMode,
    _effectiveDshHost,
    remotePort,
    attachTokenFile,
    compression,
    joinHive,
    workingDirectory,
    hostKeyType,
    hostKeyFingerprint,
  );
}

/// The secret material for one SSH host, loaded from the [SecretStore].
class SshSecrets {
  const SshSecrets({this.password, this.privateKey, this.passphrase, this.attachToken});

  final String? password;

  /// PEM text (OpenSSH, PKCS#1 RSA or SEC1 EC).
  final String? privateKey;
  final String? passphrase;

  /// Launch token supplied by the owner of an existing DSH instance.
  final String? attachToken;

  static String passwordKey(String hostId) => 'ssh.$hostId.password';
  static String privateKeyKey(String hostId) => 'ssh.$hostId.privateKey';
  static String passphraseKey(String hostId) => 'ssh.$hostId.passphrase';
  static String attachTokenKey(String hostId) => 'ssh.$hostId.attachToken';

  bool get isEmpty => (password == null || password!.isEmpty) && (privateKey == null || privateKey!.trim().isEmpty);
}

/// One literal Host block pasted into the add-host form. Never treat a
/// proxy, include or conditional stanza as a direct connection. An identity
/// path belongs to a different device and is only a cue to choose a key.
({String alias, String host, String user, int? port, bool usesKey})? parseSshHostBlock(String text) {
  final directive = RegExp(r'^(\w+)(?:\s*=\s*|\s+)(.+)$');
  final comment = RegExp(r'\s+#');
  final values = <String, String>{};
  for (final raw in text.split('\n')) {
    final line = raw.split(comment).first.trim();
    if (line.isEmpty || line.startsWith('#')) continue;
    final match = directive.firstMatch(line);
    if (match == null) return null;
    final key = match[1]!.toLowerCase();
    if (key == 'host' ? values.isNotEmpty : values.isEmpty) return null;
    if (!const {'host', 'hostname', 'user', 'port', 'identityfile'}.contains(key)) return null;
    var value = match[2]!;
    if (value.length > 1 && value.startsWith('"') && value.endsWith('"')) {
      value = value.substring(1, value.length - 1);
    }
    if (value.isEmpty) return null;
    values[key] ??= value; // OpenSSH uses the first value for each option.
  }
  final alias = values['host'];
  if (alias == null || alias.contains(RegExp(r'[\s!?*%@/:#"=]'))) return null;
  final name = values['hostname'] ?? alias;
  if (name.contains(RegExp(r'[\s!?*%@/#"=]'))) return null;
  final address = parseSshDestination(name.contains(':') && !name.startsWith('[') ? '[$name]' : name);
  if (address == null || address.port != 22) return null;
  final user = values['user'] ?? '';
  if (user.contains(RegExp(r'[\s":\x00-\x1f]'))) return null;
  final rawPort = values['port'];
  final port = rawPort == null ? null : int.tryParse(rawPort, radix: 10);
  if (rawPort != null && (port == null || port < 1 || port > 65535)) return null;
  return (alias: alias, host: address.host, user: user, port: port, usesKey: values.containsKey('identityfile'));
}

/// Clipboard shortcuts for the add-host form. Parse only an address and port,
/// never run a pasted command or put credentials in a host field.
({String host, String user, int port})? parseSshDestination(String input) {
  final text = input.trim();
  final command = RegExp(r'^ssh\s+(?:-p\s*(\d+)\s+)?(\S+)$').firstMatch(text);
  final address = command?[2] ?? text;
  if (address.startsWith('-') || address.contains(RegExp(r'\s'))) return null;
  final uri = Uri.tryParse(address.startsWith('ssh://') ? address : 'ssh://$address');
  if (uri == null || uri.host.isEmpty || (uri.path.isNotEmpty && uri.path != '/') || uri.hasQuery || uri.hasFragment) {
    return null;
  }
  // Uri drops explicit port zero for schemes without a default port.
  final suffix = RegExp(r':([+-]?\d*)/?$').firstMatch(address)?[1];
  if (command?[1] != null && suffix != null) return null;
  final port = int.tryParse(command?[1] ?? suffix ?? '22');
  if (port == null || port < 1 || port > 65535) return null;
  try {
    final user = Uri.decodeComponent(uri.userInfo);
    if (user.contains(RegExp(r'[:\x00-\x1f]'))) return null;
    return (host: uri.host, user: user, port: port);
  } on FormatException {
    return null;
  }
}
