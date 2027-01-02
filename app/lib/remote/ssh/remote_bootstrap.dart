import 'package:dsh_client/dsh_client.dart';

import '../../l10n/l10n.dart';
import '../link_status.dart';
import 'remote_shell.dart';
import 'ssh_host_config.dart';

/// dsh-app's state directory on the remote (pid, log, launch command).
const remoteStateDir = r'$HOME/.dsh-app-remote';

/// Independent agent-host's DSH state directory (`DEFAULT_DATA_ROOT/dsh`).
const agentHostDshDir = r'$HOME/.dsh-go/agents/dsh';

/// Marker that prefixes every structured line our scripts print, so login
/// banners and `~/.profile` chatter can't be mistaken for results.
const _tag = 'DSHAPP';

/// A `dsh web` on the remote that dsh-app can reach through a tunnel.
class RemoteDshEndpoint {
  const RemoteDshEndpoint({
    this.host = defaultDshHost,
    required this.port,
    required this.token,
    this.loginCookie,
    this.pid,
    this.reused = false,
    this.managed = false,
    this.home,
    this.dshPath,
  });

  /// Managed instances always use the SSH server's loopback.
  final String host;
  final int port;

  /// Launch token from the `dsh web: http://…/?token=` line; good for this
  /// process's lifetime only.
  final String token;

  /// The shared listener probe already exchanged the token for this session.
  final DshCookie? loginCookie;
  final int? pid;

  /// An instance dsh-app had started earlier was still running.
  final bool reused;

  /// The live process was started under this app's SSH state directory.
  /// Attach-only and shared agent-host processes never have this marker.
  final bool managed;

  /// Remote `$HOME`, to expand `~` in the configured working directory.
  final String? home;

  /// Resolved `dsh` binary (default command only).
  final String? dshPath;

  /// Present the destination to DSH's Host fence, including brackets around IPv6 addresses.
  String get authority => Uri(host: host, port: port).authority;
}

/// What the probe found on the remote.
class RemoteProbe {
  const RemoteProbe({
    this.home,
    this.pid,
    this.sameCommand = false,
    this.managed = false,
    this.verifiedListener = false,
    this.launchLine,
    this.loginCookie,
  });

  final String? home;

  /// Pid of the instance dsh-app started earlier, if it's still alive.
  final int? pid;

  /// That instance was started with the command configured now.
  final bool sameCommand;
  final bool managed;

  /// Latest `dsh web: http://…?token=` line from its log.
  final String? launchLine;
  final DshCookie? loginCookie;

  /// The Windows launcher is gone, but its loopback token still signs in.
  /// No PID has been verified for process management.
  final bool verifiedListener;
  bool get running => pid != null || verifiedListener;
  bool get reusable => running && sameCommand && DshLaunchUrl.tryParse(launchLine ?? '') != null;
}

/// Finds or starts dsh-app's managed `dsh web` on the remote.
///
/// Files under `~/.dsh-app-remote/` (mode 700):
/// * `web.pid` — pid of the `dsh web` process dsh-app started;
/// * `web.log` — its stdout/stderr, truncated on every start, so the last
///   `token=` line always belongs to the running process;
/// * `web.cmd` — the launch command it was started with; a live instance with
///   another command requires an explicit restart.
///
/// The server is started as `<command> --host 127.0.0.1 --port 0 --no-open`
/// under `nohup`, so it outlives the SSH session and is reused by the next
/// connection. Port 0 lets the OS pick a free port; the real one is read from
/// the launch line.
///
/// When using the default `dsh web` command and no `~/.dsh-app-remote/`
/// instance is alive, probing also checks `~/.dsh-go/agents/dsh/` (read-only)
/// to reuse a healthy agent-host `dsh web` rather than starting a second engine
/// against the same `DSH_HOME`. `stop()` and `forceRestart` only manage
/// `~/.dsh-app-remote/`.
class RemoteDshBootstrap {
  RemoteDshBootstrap(
    this.shell, {
    String launchCommand = defaultDshLaunchCommand,
    this.joinHive = false,
    this.workingDirectory,
    this.environment = const {},
    this.startTimeout = const Duration(seconds: 60),
  }) : launchCommand = launchCommand.trim().isEmpty ? defaultDshLaunchCommand : launchCommand.trim();

  final RemoteShell shell;
  final String launchCommand;
  final bool joinHive;
  final String? workingDirectory;

  /// Extra variables exported before anything runs (tests isolate `HOME` and
  /// `DSH_HOME` this way; advanced users could add PATH tweaks).
  final Map<String, String> environment;
  final Duration startTimeout;

  bool get _defaultCommand => launchCommand == defaultDshLaunchCommand;

  bool get _windows => switch (shell) {
    RemotePlatformShell(windowsHost: true) => true,
    _ => false,
  };

  /// The working directory is resolved against this home and opened by DSH
  /// itself, which on Windows needs `C:/Users/me`, not Git Bash's `/c/Users/me`.
  String get _homeLine => _windows
      ? r'''printf 'DSHAPP home %s\n' "$(cygpath -m "$HOME" 2>/dev/null || printf '%s' "$HOME")"'''
            '\n'
      : r'''printf 'DSHAPP home %s\n' "$HOME"'''
            '\n';

  /// Reuses the running instance when it's healthy, otherwise starts one.
  /// [onDetail] receives short progress notes for the UI.
  Future<RemoteDshEndpoint> ensureRunning({
    bool forceRestart = false,
    void Function(String)? onDetail,
    Future<bool> Function(DshLaunchUrl)? canResume,
  }) async {
    if (!forceRestart) {
      // A fresh token exchange appends another session to the host journal.
      // Check the existing cookie through the tunnel only for a matching launch.
      var probe = await _probe(candidateOnly: canResume != null);
      if (canResume != null &&
          probe.running &&
          !probe.managed &&
          (!probe.reusable || !await canResume(DshLaunchUrl.tryParse(probe.launchLine!)!))) {
        probe = await this.probe();
      }
      if (probe.reusable) {
        final url = DshLaunchUrl.tryParse(probe.launchLine!)!;
        onDetail?.call(appL10n.remoteBootstrapReusePort(url.baseUri.port));
        return RemoteDshEndpoint(
          port: url.baseUri.port,
          token: url.token,
          loginCookie: probe.loginCookie,
          pid: probe.pid,
          managed: probe.managed,
          reused: true,
          home: probe.home,
        );
      }
      // A managed restart publishes its PID before the launch URL. Keep
      // the process untouched and let the link's bounded backoff probe again.
      if (probe.pid != null && probe.sameCommand && probe.launchLine == null) {
        throw HostLinkError(HostLinkErrorKind.dshTimeout, appL10n.remoteErrDshLaunchPending, retryable: true);
      }
      if (probe.running) throw _sharedInstanceError();
    }
    onDetail?.call(appL10n.remoteBootstrapStarting);
    return start(forceRestart: forceRestart);
  }

  Future<RemoteProbe> probe() => _probe(candidateOnly: false);

  Future<RemoteProbe> _probe({required bool candidateOnly}) async {
    final result = await shell.run(_probeScript(candidateOnly: candidateOnly), timeout: const Duration(seconds: 20));
    if (_missingShell(result)) throw _noShell(result);
    return parseProbe(result.stdout);
  }

  Future<RemoteDshEndpoint> start({bool forceRestart = false}) async {
    final runner = shell;
    final timeout = startTimeout + const Duration(seconds: 20);
    final result = runner is RemoteBootstrapShell
        ? await runner.runBootstrap(startScript(forceRestart: forceRestart), timeout: timeout)
        : await runner.run(startScript(forceRestart: forceRestart), timeout: timeout);
    if (_missingShell(result)) throw _noShell(result);
    return parseStart(result, customCommand: !_defaultCommand, command: launchCommand);
  }

  /// Stops dsh-app's managed instance (if any). Not used on disconnect: the
  /// server is meant to outlive the phone's connection.
  Future<void> stop() async {
    await shell.run(stopScript(), timeout: const Duration(seconds: 15));
  }

  // ---------------------------------------------------------------------------
  // Scripts (POSIX sh; also tested against the local /bin/sh).

  String _prelude() {
    final b = StringBuffer()..writeln('umask 077');
    for (final entry in environment.entries) {
      if (!RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$').hasMatch(entry.key)) continue;
      b.writeln('${entry.key}=${shQuote(entry.value)}; export ${entry.key}');
    }
    b
      ..writeln('D="$remoteStateDir"')
      // A PID can be recycled after reboot; bind ownership to its start time.
      ..writeln(r"""
_st() {
  if [ -r "/proc/$1/stat" ]; then
    S=$(cat "/proc/$1/stat" 2>/dev/null) || return 1
    S=${S##*) }
    set -- $S
    [ "$#" -ge 20 ] || return 1
    shift 19
    printf '%s\n' "$1"
  else
    ps -p "$1" -o lstart= 2>/dev/null
  fi
}
ours() {
  kill -0 "$1" 2>/dev/null || return 1
  if [ -f "$D/web.st" ]; then
    A=$(_st "$1") || return 1
    B=$(cat "$D/web.st" 2>/dev/null) || return 1
    [ -n "$A" ] && [ -n "$B" ] && [ "$A" = "$B" ]
    return $?
  fi
  A=$(ps -p "$1" -o args= 2>/dev/null) || return 1
  case "$A" in
    *'--host 127.0.0.1 --port 0 --no-open'*) return 0;;
    *) return 1;;
  esac
}
""");
    return b.toString();
  }

  /// Read-only probe for a live `dsh web` started by agent-host under
  /// `~/.dsh-go/agents/dsh/`. Sets `AP` (pid) and `AU` (loopback URL) on hit.
  String _agentHostHelpers({bool candidateOnly = false}) {
    final aliveCheck = _windows
        // agent-host writes a Win32 PID, which MSYS kill -0 cannot see across
        // logon sessions; check ps -W WINPID and tasklist first so MSYS PIDs
        // cannot collide with dead Win32 PIDs.
        ? r'''
_agent_host_alive() {
  if ps -W 2>/dev/null | grep -Eq "^[[:space:]]*[A-Z]?[[:space:]]*[0-9]+[[:space:]]+[0-9]+[[:space:]]+[0-9]+[[:space:]]+$1([[:space:]]|$)"; then
    return 0
  fi
  if command -v tasklist.exe >/dev/null 2>&1; then
    MSYS_NO_PATHCONV=1 tasklist.exe /FI "PID eq $1" /FO CSV /NH 2>/dev/null | grep -Fq ",\"$1\"," && return 0
    return 1
  fi
  kill -0 "$1" 2>/dev/null
}
'''
        : r'''
_agent_host_alive() {
  kill -0 "$1" 2>/dev/null || return 1
  AC=$(ps -p "$1" -o args= 2>/dev/null) || return 1
  case "$AC" in
    *'--host 127.0.0.1 --port 0 --no-open'*) return 0;;
    *) return 1;;
  esac
}
''';
    // Prefix all variables with A* (avoiding `A`, which ours() assigns in POSIX sh).
    return 'AD="$agentHostDshDir"\n'
        '$aliveCheck'
        '${_dshProbe(candidateOnly: candidateOnly)}'
        '_agent_host_probe() {\n'
        '  [ -f "\$AD/web.pid" ] && [ -f "\$AD/web.log" ] || return 1\n'
        '  AP=\$(printf \'%s\\n\' "\$(cat "\$AD/web.pid" 2>/dev/null)" | sed -n \'1{s/[[:space:]]//g;p;}\')\n'
        '  case "\$AP" in \'\'|*[!0-9]*) return 1;; *) [ "\$AP" -gt 0 ] 2>/dev/null || return 1;; esac\n'
        '  _agent_host_alive "\$AP" || return 1\n'
        '  _dsh_answers "\$AD/web.log"\n'
        '}\n';
  }

  String _dshProbe({bool candidateOnly = false}) {
    // On Windows, ps -W / tasklist cannot inspect argv, so a live loopback
    // login probe (302/303 + dsh-auth-* cookie) is required to reject recycled
    // or dead PIDs; on POSIX, _agent_host_alive already verified argv when curl
    // is unavailable.
    final noCurlResult = _windows ? '1' : '0';
    final readUrl =
        '_dsh_answers() {\n'
        '  ACOOKIE=\n'
        '  AU=\$(grep -oE \'https?://127\\.0\\.0\\.1:[0-9]+(/[^[:space:]]*[?&]|\\?)token=[^[:space:]&#]+\' "\$1" 2>/dev/null | tail -n 1)\n'
        '  [ -n "\$AU" ] || return 1\n';
    if (candidateOnly) return '$readUrl}\n';
    return '$readUrl'
        '  if command -v curl >/dev/null 2>&1; then\n'
        '    AH=\$(curl --noproxy \'*\' -sS -D - -o /dev/null --max-time 2 "\$AU" 2>/dev/null) || return 1\n'
        '    printf \'%s\\n\' "\$AH" | grep -Eq \'^HTTP/[0-9.]+[[:space:]]+30[23]([[:space:]]|\$)\' || return 1\n'
        '    ACOOKIE=\$(printf \'%s\\n\' "\$AH" | grep -Ei \'^set-cookie:[[:space:]]*dsh-auth-\' | head -n 1)\n'
        '    [ -n "\$ACOOKIE" ] || return 1\n'
        '    return 0\n'
        '  fi\n'
        '  return $noCurlResult\n'
        '}\n';
  }

  String probeScript() => _probeScript(candidateOnly: false);

  String _probeScript({required bool candidateOnly}) {
    final b = StringBuffer(_prelude())..write(_homeLine);
    const sharedUrl = r'''  printf 'DSHAPP url %s\n' "$AU"
  if [ -n "$ACOOKIE" ]; then printf 'DSHAPP cookie %s\n' "${ACOOKIE#*:}"; fi''';
    if (_defaultCommand) {
      b.write(_agentHostHelpers(candidateOnly: candidateOnly));
    } else if (_windows) {
      b.write(_dshProbe(candidateOnly: candidateOnly));
    }
    b
      ..writeln('FOUND=0')
      ..writeln('if [ -f "\$D/web.pid" ]; then')
      ..writeln('  P=\$(cat "\$D/web.pid" 2>/dev/null)')
      ..writeln('  if [ -n "\$P" ] && ours "\$P"; then')
      ..writeln('    FOUND=1')
      ..writeln('    printf \'$_tag managed\\n\'')
      ..writeln('    printf \'$_tag alive %s\\n\' "\$P"')
      ..writeln(
        '    if [ "\$(cat "\$D/web.cmd" 2>/dev/null)" = ${shQuote(launchCommand)} ]; then printf \'$_tag samecmd\\n\'; fi',
      )
      ..writeln('    L=\$(grep -E \'https?://[^ ]*[?&]token=\' "\$D/web.log" 2>/dev/null | tail -n 1)')
      ..writeln('    printf \'$_tag url %s\\n\' "\$L"')
      ..writeln('  else')
      ..writeln('    rm -f "\$D/web.pid"')
      ..writeln('  fi')
      ..writeln('fi');
    // An npm shim may leave a live Windows listener behind when its MSYS
    // process disappears. Reuse only an authenticated loopback URL, never
    // the launcher PID for stop or restart.
    if (_windows) {
      b
        ..writeln('if [ "\$FOUND" = 0 ] && [ -f "\$D/web.cmd" ] && _dsh_answers "\$D/web.log"; then')
        ..writeln('  FOUND=1')
        ..writeln('  printf \'$_tag shared\\n\'')
        ..writeln(
          '  if [ "\$(cat "\$D/web.cmd" 2>/dev/null)" = ${shQuote(launchCommand)} ]; then printf \'$_tag samecmd\\n\'; fi',
        )
        ..writeln(sharedUrl)
        ..writeln('fi');
    }
    if (_defaultCommand) {
      b
        ..writeln('if [ "\$FOUND" = 0 ] && _agent_host_probe; then')
        ..writeln('  printf \'$_tag alive %s\\n\' "\$AP"')
        ..writeln('  printf \'$_tag samecmd\\n\'')
        ..writeln(sharedUrl)
        ..writeln('fi');
    }
    b.writeln('true');
    return b.toString();
  }

  /// Stop only the instance confirmed by the user. A replacement can appear
  /// between showing the dialog and running the SSH command.
  Future<bool> stopManaged(int pid) async {
    if (pid <= 1) return false;
    final result = await shell.run('${_prelude()}${_stopOld(expectedPid: pid)}', timeout: const Duration(seconds: 15));
    return result.exitCode == 0 && _tagged(result.stdout).contains(('stopped', '$pid'));
  }

  String _stopOld({int? expectedPid}) {
    final check = expectedPid == null
        ? ''
        : '  [ "\$P" = "$expectedPid" ] && [ "\$(cat "\$D/web.cmd" 2>/dev/null)" = ${shQuote(launchCommand)} ] || exit 1\n';
    final finish = expectedPid == null
        ? '    ours "\$P" && kill -9 "\$P" 2>/dev/null\n'
        : '    if ours "\$P"; then exit 1; fi\n'
              '    printf \'$_tag stopped %s\\n\' "\$P"\n'
              '  else\n'
              '    exit 1\n';
    return 'if [ -f "\$D/web.pid" ]; then\n'
        '  P=\$(cat "\$D/web.pid" 2>/dev/null)\n'
        '$check  if [ -n "\$P" ] && ours "\$P"; then\n'
        '    if command -v pkill >/dev/null 2>&1; then pkill -TERM -P "\$P" 2>/dev/null; fi\n'
        '    kill "\$P" 2>/dev/null\n'
        '    i=0; while kill -0 "\$P" 2>/dev/null && [ \$i -lt 10 ]; do sleep 1; i=\$((i+1)); done\n'
        '$finish  fi\n'
        '  if [ "\$(cat "\$D/web.pid" 2>/dev/null)" = "\$P" ]; then rm -f "\$D/web.pid"; fi\n'
        'fi\n';
  }

  String stopScript() => '${_prelude()}${_stopOld()}true\n';

  /// Looks for `dsh` where npm, nvm, volta, bun, pnpm and Homebrew put it,
  /// since a non-interactive SSH shell often lacks the PATH from `~/.bashrc`.
  static const _dshSearch = r'''
_find_dsh() {
  for name in $DSHAPP_NAMES; do
    if command -v "$name" 2>/dev/null; then return 0; fi
  done
  return 1
}
if ! DSHAPP_BIN=$(_find_dsh); then
  F=""
  for c in "$HOME/.local/bin" "$HOME/.npm-global/bin" "$HOME/.npm/bin" "$HOME/.volta/bin" "$HOME/.bun/bin" \
           "$HOME/.local/share/pnpm" "$HOME/Library/pnpm" /usr/local/bin /opt/homebrew/bin \
           "$HOME"/.nvm/versions/node/*/bin "$HOME"/.local/share/fnm/node-versions/*/installation/bin; do
    for name in $DSHAPP_NAMES; do
      if [ -x "$c/$name" ]; then F="$c"; break; fi
    done
  done
  if [ -n "$F" ]; then PATH="$F:$PATH"; export PATH; fi
  DSHAPP_BIN=$(_find_dsh) || { printf 'DSHAPP nodsh\n'; exit 127; }
fi
printf 'DSHAPP dsh %s\n' "$DSHAPP_BIN"
''';

  /// Git Bash keeps `$!` across `exec` but reports the start time of the
  /// newest Windows process, so the sample taken right after `&` (before the
  /// npm shim execs node) goes stale. Once the URL is up, node is the final
  /// process and its start time is the one later probes will see. Renamed into
  /// place, so a concurrent probe never reads a half-written sample.
  String get _restamp => _windows ? '_st "\$P" > "\$D/web.st.new" && mv -f "\$D/web.st.new" "\$D/web.st"; ' : '';

  String startScript({bool forceRestart = false}) {
    final seconds = startTimeout.inSeconds.clamp(5, 600);
    final cwd = workingDirectory?.trim();
    final b = StringBuffer(_prelude())
      ..write(_homeLine)
      ..writeln('mkdir -p "\$D" || { printf \'$_tag nodir\\n\'; exit 70; }')
      ..writeln('chmod 700 "\$D" 2>/dev/null');
    if (forceRestart) {
      b.write(_stopOld());
    } else {
      if (_defaultCommand) b.write(_agentHostHelpers());
      b.writeln(r'''if [ -f "$D/web.pid" ]; then
  P=$(cat "$D/web.pid" 2>/dev/null)
  if [ -n "$P" ] && ours "$P"; then printf 'DSHAPP shared\n'; exit 73; fi
fi''');
      if (_defaultCommand) {
        b.writeln("if _agent_host_probe; then printf '$_tag shared\\n'; exit 73; fi");
      }
    }
    if (_windows) {
      if (forceRestart || !_defaultCommand) b.write(_dshProbe());
      b.writeln('if [ -f "\$D/web.cmd" ] && _dsh_answers "\$D/web.log"; then printf \'$_tag shared\\n\'; exit 73; fi');
    }
    if (_defaultCommand) {
      // Git Bash does not apply cmd.exe's PATHEXT rules to npm command shims.
      b.writeln(_windows ? "DSHAPP_NAMES='dsh dsh.cmd dsh.exe'" : 'DSHAPP_NAMES=dsh');
      if (_windows) b.writeln(r'PATH="$PATH:$HOME/AppData/Roaming/npm"; export PATH');
      b.write(_dshSearch);
    }
    final command = _windows && _defaultCommand ? r'"$DSHAPP_BIN" web' : launchCommand;
    // Keep custom launch commands and SSH hosts without an installed agent host independent.
    // The first web flag ends launcher option parsing. Only the launcher accepts --patch.
    final hive = _defaultCommand && joinHive;
    if (hive) {
      b.writeln('set --');
      b.writeln('[ ! -f "$agentHostDshDir/hive.yml" ] || set -- --patch "$agentHostDshDir/hive.yml"');
    }
    if (cwd != null && cwd.isNotEmpty) {
      b.writeln('cd ${remotePathExpr(cwd)} 2>/dev/null || printf \'$_tag nocwd\\n\'');
    }
    b
      ..writeln('printf \'%s\' ${shQuote(launchCommand)} > "\$D/web.cmd"')
      ..writeln(': > "\$D/web.log"')
      ..writeln('NO_COLOR=1; export NO_COLOR')
      ..writeln('N=""; if command -v nohup >/dev/null 2>&1; then N=nohup; fi')
      ..writeln(
        '\$N $command${hive ? r' "$@"' : ''} --host 127.0.0.1 --port 0 --no-open </dev/null >>"\$D/web.log" 2>&1 &',
      )
      ..writeln('P=\$!')
      ..writeln('_st "\$P" > "\$D/web.st"')
      ..writeln('printf \'%s\\n\' "\$P" > "\$D/web.pid"')
      ..writeln('printf \'$_tag started %s\\n\' "\$P"')
      ..writeln('i=0')
      ..writeln('while [ \$i -lt $seconds ]; do')
      ..writeln('  L=\$(grep -E \'https?://[^ ]*[?&]token=\' "\$D/web.log" 2>/dev/null | tail -n 1)')
      ..writeln('  if [ -n "\$L" ]; then ${_restamp}printf \'$_tag url %s\\n\' "\$L"; exit 0; fi')
      ..writeln('  if ! kill -0 "\$P" 2>/dev/null; then')
      ..writeln(
        '    printf \'$_tag exited\\n\'; tail -n 20 "\$D/web.log" 2>/dev/null | sed \'s/^/$_tag log /\'; exit 1',
      )
      ..writeln('  fi')
      ..writeln('  sleep 1; i=\$((i+1))')
      ..writeln('done')
      ..writeln('printf \'$_tag timeout\\n\'; tail -n 20 "\$D/web.log" 2>/dev/null | sed \'s/^/$_tag log /\'; exit 1');
    return b.toString();
  }

  // ---------------------------------------------------------------------------
  // Parsing (static: unit-tested without a shell).

  static Iterable<(String, String)> _tagged(String stdout) sync* {
    for (final raw in stdout.split('\n')) {
      final line = raw.trimRight();
      if (!line.startsWith('$_tag ')) continue;
      final rest = line.substring(_tag.length + 1);
      final space = rest.indexOf(' ');
      yield space < 0 ? (rest, '') : (rest.substring(0, space), rest.substring(space + 1));
    }
  }

  static RemoteProbe parseProbe(String stdout) {
    String? home;
    int? pid;
    var same = false;
    var managed = false;
    var verifiedListener = false;
    String? url;
    String? setCookie;
    for (final (key, value) in _tagged(stdout)) {
      switch (key) {
        case 'home':
          home = value.isEmpty ? null : value;
        case 'alive':
          pid = int.tryParse(value.trim());
        case 'managed':
          managed = true;
        case 'shared':
          verifiedListener = true;
        case 'cookie':
          setCookie = value.trim();
        case 'samecmd':
          same = true;
        case 'url':
          url = value.trim().isEmpty ? null : value.trim();
      }
    }
    final launch = setCookie == null || managed ? null : DshLaunchUrl.tryParse(url ?? '');
    return RemoteProbe(
      loginCookie: launch == null
          ? null
          : DshConnection.parseLoginCookie([setCookie!], authority: launch.baseUri.authority),
      home: home,
      pid: pid,
      sameCommand: same,
      managed: managed,
      verifiedListener: verifiedListener,
      launchLine: url,
    );
  }

  static RemoteDshEndpoint parseStart(
    RemoteExecResult result, {
    bool customCommand = false,
    String command = defaultDshLaunchCommand,
  }) {
    String? home;
    String? dsh;
    int? pid;
    String? url;
    var noDsh = false;
    var exited = false;
    var timedOut = false;
    final log = <String>[];
    for (final (key, value) in _tagged(result.stdout)) {
      switch (key) {
        case 'home':
          home = value.isEmpty ? null : value;
        case 'dsh':
          dsh = value.trim();
        case 'started':
          pid = int.tryParse(value.trim());
        case 'url':
          url = value.trim();
        case 'shared':
          throw _sharedInstanceError();
        case 'nodsh':
          noDsh = true;
        case 'exited':
          exited = true;
        case 'timeout':
          timedOut = true;
        case 'log':
          log.add(value);
      }
    }
    final parsed = url == null ? null : DshLaunchUrl.tryParse(url);
    if (parsed != null) {
      return RemoteDshEndpoint(
        port: parsed.baseUri.port,
        token: parsed.token,
        pid: pid,
        managed: true,
        home: home,
        dshPath: dsh,
      );
    }
    final tail = redactTokens(log.where((l) => l.trim().isNotEmpty).join('\n')).trim();
    if (noDsh || (exited && _looksNotFound(tail))) {
      throw HostLinkError(
        HostLinkErrorKind.dshNotFound,
        customCommand ? appL10n.remoteErrCommandNotFound(command) : appL10n.remoteErrDshMissing,
        detail: [
          if (!customCommand) 'npm install -g @deepseek-ai/dsh',
          if (!customCommand) appL10n.remoteStartCommandExample,
          if (tail.isNotEmpty) tail,
        ].join('\n'),
      );
    }
    if (timedOut) {
      throw HostLinkError(
        HostLinkErrorKind.dshTimeout,
        appL10n.remoteErrDshStartTimeout,
        detail: tail.isEmpty ? null : tail,
        retryable: true,
      );
    }
    if (exited) {
      throw HostLinkError(
        HostLinkErrorKind.dshStartFailed,
        appL10n.remoteErrDshExited,
        detail: tail.isEmpty ? null : tail,
      );
    }
    final stderr = result.stderr.trim();
    throw HostLinkError(
      HostLinkErrorKind.dshStartFailed,
      appL10n.remoteErrDshStart,
      detail: [
        if (result.exitCode != null) appL10n.remoteExitCode(result.exitCode!),
        if (stderr.isNotEmpty) stderr.split('\n').take(6).join('\n'),
      ].join('\n'),
    );
  }

  static HostLinkError _sharedInstanceError() =>
      HostLinkError(HostLinkErrorKind.dshStartFailed, appL10n.remoteErrSharedInstance);

  static bool _looksNotFound(String log) => RegExp(
    r'command not found|not found|No such file or directory|can.t open|ENOENT',
    caseSensitive: false,
  ).hasMatch(log);

  static bool _missingShell(RemoteExecResult result) =>
      !result.stdout.contains(_tag) &&
      RegExp(
        r"'sh' is not recognized|sh: (command )?not found|command not found: sh|No such file or directory.*\bsh\b"
        '|found no Git Bash',
      ).hasMatch(result.stderr);

  static HostLinkError _noShell(RemoteExecResult result) =>
      HostLinkError(HostLinkErrorKind.noShell, appL10n.remoteErrNoShell, detail: result.stderr.trim());

  /// `token=…` values replaced, so a log tail can be shown or copied safely.
  static String redactTokens(String text) => redactRemoteTokens(text);

  /// Shell expression for a remote path with `~` expanded by the remote shell.
  static String remotePathExpr(String path) {
    final p = path.trim();
    if (p == '~') return '"\$HOME"';
    if (p.startsWith('~/')) return '"\$HOME"/${shQuote(p.substring(2))}';
    return shQuote(p);
  }

  /// [path] with `~` resolved against the remote [home] (for `session/create`).
  /// A Windows host reports its home as `C:/Users/me`; there a Git Bash drive
  /// path such as `/c/work` becomes `C:/work`, which the Windows-native DSH can
  /// open.
  static String? absolutePath(String? path, String? home) {
    final p = path?.trim();
    if (p == null || p.isEmpty) return null;
    if (home == null || home.isEmpty) return p;
    if (p == '~') return home;
    if (p.startsWith('~/')) {
      return '${home.endsWith('/') ? home.substring(0, home.length - 1) : home}/${p.substring(2)}';
    }
    final drive = RegExp(r'^/([A-Za-z])(/.*)?$').firstMatch(p);
    if (drive != null && RegExp(r'^[A-Za-z]:/').hasMatch(home)) {
      return '${drive[1]!.toUpperCase()}:${drive[2] ?? '/'}';
    }
    return p;
  }
}
