import 'package:dsh_app/state/artifact_files.dart';
import 'package:dsh_app/state/bots_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_app/ui/bots/bot_chat_page.dart';
import 'package:dsh_app/ui/bots/bot_file_text_body.dart';
import 'package:dsh_app/ui/bots/room_chat_page.dart';
import 'package:dsh_app/ui/chat/artifact_preview.dart';
import 'package:dsh_app/ui/chat/render/markdown_image.dart';
import 'package:dsh_app/ui/chat/widgets/artifact_card.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gpt_markdown/gpt_markdown.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../chat/support/harness.dart';
import 'support.dart';

class _Images implements WorkspaceImageReader {
  final calls = <(String, String)>[];
  @override
  Future<LoadedImage> read(String sessionId, String path) async {
    calls.add((sessionId, path));
    throw const ArtifactError('missing');
  }
}

class _Host extends ActiveHostController {
  @override
  HostRef build() => HostRef.local;
  @override
  void select(HostRef host) => state = host;
}

void main() {
  setUpAll(loadTestFonts);
  setUp(() => SharedPreferences.setMockInitialValues({}));

  for (final part in [null, 'm1', 'other-bot']) {
    testWidgets('bot images and previews use only this bot’s verified part ($part)', (t) async {
      final team = sampleTeam(working: false);
      ((team['bots'] as List).first as Map)['workDir'] = r'D:\exports';
      final fake = FakeDsBotTransport(team: team);
      fake.handlers['chat'] = (_) => {
        'sessionId': 'm1c',
        'items': [
          {'kind': 'bot', 'sessionId': ?part, 'text': '![sheet](/work/plot.png)\n\n[Open PDF](summary.pdf)'},
        ],
      };
      final images = _Images();
      final previews = <ArtifactPreviewPage>[];
      await t.pumpWidget(
        testApp(
          PreviewHost(
            show: (page) => previews.add(page as ArtifactPreviewPage),
            child: const BotChatPage(botId: 'm1'),
          ),
          overrides: [
            ...dsBotOverrides(fake),
            currentSessionProvider.overrideWith(() => FixedSession('unrelated')),
            workspaceImageReaderProvider.overrideWithValue(CachedImageReader(images)),
          ],
        ),
      );
      await pumpFrames(t, 10);
      t.widget<GptMarkdown>(find.byType(GptMarkdown).last).onLinkTap!('summary.pdf', 'Open PDF');
      if (part == 'other-bot') {
        expect(images.calls, isEmpty);
        expect(previews, isEmpty);
      } else {
        expect(images.calls, [(part ?? 'm1c', '/work/plot.png')]);
        expect(previews.single.sessionId, part ?? 'm1c');
        expect(previews.single.artifact.path, part == null ? r'D:\exports\summary.pdf' : 'summary.pdf');
      }
    });
  }

  testWidgets('#4590 a document path in a finished Bot reply opens its own file card', (t) async {
    final team = sampleTeam(working: false);
    ((team['bots'] as List).first as Map)['workDir'] = '/work';
    final fake = FakeDsBotTransport(team: team);
    fake.handlers['chat'] = (_) => {
      'sessionId': 'm1c',
      'items': [
        {'kind': 'bot', 'sessionId': 'm1', 'text': '/work/old.pdf'},
        {'kind': 'bot', 'text': '已完成\n\n`/work/report.pdf`\n\n[链接](report.pdf)\n\n[外站](https://example.org/a.pdf)'},
      ],
    };
    final previews = <ArtifactPreviewPage>[];
    await t.pumpWidget(
      testApp(
        PreviewHost(
          show: (page) => previews.add(page as ArtifactPreviewPage),
          child: const BotChatPage(botId: 'm1'),
        ),
        overrides: dsBotOverrides(fake),
      ),
    );
    await pumpFrames(t, 10);
    await t.tap(find.byType(ArtifactTile));
    await pumpFrames(t);
    expect(previews.single.sessionId, 'm1c');
    expect(previews.single.artifact.path, '/work/report.pdf');
  });

  for (final fullText in [false, true]) {
    testWidgets('a group message without a workspace does not read from an ordinary chat (full: $fullText)', (t) async {
      const message = '![sheet](/work/plot.png)';
      final fake = FakeDsBotTransport(team: sampleTeam(working: false))
        ..roomItems = [
          {'kind': 'bot', 'id': '1', 'botId': 'b2', 'text': message},
        ];
      final images = _Images();
      await t.pumpWidget(
        testApp(
          fullText ? const BotFileTextBody(value: DsBotFileText(message)) : const RoomChatPage(roomId: 'r1'),
          overrides: [
            ...dsBotOverrides(fake),
            currentSessionProvider.overrideWith(() => FixedSession('unrelated')),
            workspaceImageReaderProvider.overrideWithValue(CachedImageReader(images)),
          ],
        ),
      );
      await pumpFrames(t, 10);
      expect(find.byType(GptMarkdown), findsWidgets);
      expect(images.calls, isEmpty);
    });
  }

  testWidgets('a cached file tap from the previous host cannot open on the next one', (t) async {
    final previews = <ArtifactPreviewPage>[];
    final old = FakeDsBotTransport(team: sampleTeam(working: false));
    final next = FakeDsBotTransport(team: sampleTeam(working: false));
    for (final host in [old, next]) {
      host.handlers['chat'] = (_) => {
        'sessionId': 'b2',
        'items': [
          {'kind': 'bot', 'text': '[Open PDF](summary.pdf)'},
        ],
      };
    }
    await t.pumpWidget(
      testApp(
        PreviewHost(
          show: (page) => previews.add(page as ArtifactPreviewPage),
          child: const BotChatPage(botId: 'b2'),
        ),
        overrides: [
          activeHostProvider.overrideWith(_Host.new),
          activeConnectionProvider.overrideWith((ref) {
            final host = ref.watch(activeHostProvider);
            return AsyncData(
              HostConnection(client: fakeConnection.client, isLocal: host.isLocal, hostId: host.id, kind: host.kind),
            );
          }),
          dsBotApiFactoryProvider.overrideWithValue((connection) => DsBotApi(connection.isLocal ? old : next)),
        ],
      ),
    );
    await pumpFrames(t, 10);
    final stale = t.widget<GptMarkdown>(find.byType(GptMarkdown).last).onLinkTap!;
    final scope = ProviderScope.containerOf(t.element(find.byType(BotChatPage)));
    scope.read(activeHostProvider.notifier).select(const HostRef.ssh('next'));
    await pumpFrames(t, 10);
    stale('summary.pdf', 'Open PDF');
    expect(previews, isEmpty);
    t.widget<GptMarkdown>(find.byType(GptMarkdown).last).onLinkTap!('summary.pdf', 'Open PDF');
    expect(previews.single.sessionId, 'b2');
  });
}
