// dart run tool/agent_history_live.dart (requires Node.js, no Agent credentials).
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dsh_client/dsh_client.dart';

Future<void> main(List<String> args) async {
  final large = args.contains('--large');
  for (final target in ['host', 'bridge']) {
    final script = Platform.script.resolve('../../../runtime/tests/fixtures/agent-history-host.mjs').toFilePath();
    final process = await Process.start('node', [script, target, if (large) 'large']);
    unawaited(process.stderr.forEach(stderr.add));
    AgentChannel? channel;
    try {
      final url = await process.stdout.transform(utf8.decoder).transform(const LineSplitter()).first;
      final socket = channel = AgentChannel(() => WebSocket.connect(url));
      final attached = await socket.resume('acp:sample', 'chat');
      final transcript = AgentTranscript()..reset(attached.events);
      final session = attached.session;
      if (transcript.turns.length != 30 || transcript.mode != 'plan' || session.cost?.amount != 67) {
        throw StateError('missing initial window or live metadata');
      }

      final started = socket.pushes.where((p) => p is AgentEventsPush && p.turn != null).cast<AgentEventsPush>().first;
      final cursor = attached.history!;
      final first = socket.earlier(session, cursor);
      final receipt = await socket.submit(session.key, '68', clientMessageId: 'next');
      if (!receipt.accepted) throw StateError('input refused');
      final update = await started.timeout(const Duration(seconds: 5));
      final middle = await first;
      var events = middle.prepend(cursor, [...attached.events, ...update.events]);
      var next = middle.history;
      var pages = 1;
      while (next != null) {
        final page = await socket.earlier(session, next);
        events = page.prepend(next, events);
        next = page.history;
        pages++;
      }
      if (pages != (large ? 3 : 2)) throw StateError('unexpected page count $pages');
      if (large) _checkOutput(events);
      transcript.reset(events);
      final ids = transcript.items.whereType<UserChatItem>().map((e) => e.text);
      if (ids.join(',') != List.generate(68, (i) => i + 1).join(',')) {
        throw StateError('unexpected order, gap or duplicate across pages');
      }
      await socket.cancel(session.key, turn: update.turn);
      await socket.detach(session.key);
      final again = await socket.attach(session.key);
      if (large) _checkOutput(again.events);
      transcript.reset(again.events);
      if (again.history != null || transcript.turns.length != 68 || transcript.running) {
        throw StateError('cached history or cancel outcome was lost');
      }
      stdout.writeln('$target: 30 initial turns + $pages earlier pages, one live turn, cancel and reattach passed');
    } finally {
      await channel?.dispose();
      await process.stdin.close();
      final exit = await process.exitCode.timeout(
        const Duration(seconds: 5),
        onTimeout: () {
          process.kill();
          return -1;
        },
      );
      if (exit != 0) throw StateError('history fixture exited with $exit');
    }
  }
}

void _checkOutput(List<Map<String, Object?>> events) {
  for (final turn in [37, 67]) {
    final output = events.where((e) => e['turn'] == turn && e['type'] == 'tool.output').toList();
    if (output.length != 72 || !output.indexed.every((p) => p.$1 == p.$2['part'])) {
      throw StateError('incomplete or duplicated output for turn $turn');
    }
  }
}
