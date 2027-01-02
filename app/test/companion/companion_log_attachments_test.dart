import 'dart:convert';

import 'package:dsh_app/l10n/gen/app_localizations.dart';
import 'package:dsh_app/state/app_notes.dart';
import 'package:dsh_app/state/attachments.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/draft_store.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/ui/chat/widgets/attachments.dart';
import 'package:dsh_app/ui/companion/companion_log.dart';
import 'package:dsh_app/ui/theme/app_theme.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../chat/support/composer_fakes.dart' show FakeRpcCarrier;
import '../chat/support/harness.dart' show tinyPng;

const _photo = ImageAttachment(attachmentId: 'img1', name: 'Lake.png', mediaType: 'image/png');
const _note = FileAttachment(name: 'itinerary.txt', bytes: 120);
final _time = DateTime.utc(2026, 11, 29, 12);

void main() {
  const source = (host: HostRef.ssh('saved'), sshTarget: 'first');
  for (final target in [
    (host: HostRef.ssh('other'), sshTarget: 'first'),
    (host: HostRef.ssh('saved'), sshTarget: 'changed'),
  ]) {
    test('a room gallery never fetches old image IDs on a replacement target $target', () async {
      FakeRpcCarrier carrier() => FakeRpcCarrier({
        'session/attachment': (_) => {'attachment': _photo.toJson(), 'data': base64Encode(tinyPng)},
      });
      final first = carrier(), other = carrier();
      final a = DshClient.withCarrier(first), b = DshClient.withCarrier(other);
      addTearDown(a.close);
      addTearDown(b.close);
      var active = source;
      final container = ProviderContainer(
        retry: (_, _) => null,
        overrides: [
          chatDraftOwnerProvider.overrideWith((ref) => active),
          activeConnectionProvider.overrideWith(
            (ref) => AsyncData(HostConnection(client: active == source ? a : b, isLocal: false)),
          ),
        ],
      );
      addTearDown(container.dispose);
      final original = ownedSessionImageProvider((source, 'shared-session', _photo));
      expect(await container.read(original.future), tinyPng);
      expect((first.argsOf('session/attachment').single['request'] as Map)['sessionId'], 'shared-session');
      active = target;
      container.invalidate(chatDraftOwnerProvider);
      container.invalidate(activeConnectionProvider);
      await expectLater(container.read(original.future), throwsStateError);
      expect(other.calls, isEmpty);
      expect(await container.read(ownedSessionImageProvider((target, 'shared-session', _photo)).future), tinyPng);
      expect(other.argsOf('session/attachment'), hasLength(1));
    });
  }

  test('an attachment survives an empty message or hidden app notes in full history', () {
    final entries = companionLogFromChat([
      UserChatItem(seq: 1, time: _time, text: '', images: const [_photo], files: const []),
      UserChatItem(seq: 2, time: _time, text: appNote('internal'), images: const [], files: const [_note]),
      UserChatItem(seq: 3, time: _time, text: appNote('internal'), images: const [], files: const []),
    ]);
    expect(entries, hasLength(2));
    expect(entries.first, isNot(entries.last));
    for (final entry in entries) {
      expect(entry.speaker, CompanionLogSpeaker.you);
      expect(entry.text, isEmpty);
      expect(entry.media, isTrue);
    }
  });

  testWidgets('room history loads sent photos from its own session and searches attachment names', (tester) async {
    tester.view.physicalSize = const Size(430, 960);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final entries = companionLogFromChat([
      UserChatItem(seq: 1, time: _time, text: '', images: const [_photo], files: const []),
      UserChatItem(seq: 2, time: _time, text: '看看这些', images: const [], files: const [_note]),
      UserChatItem(seq: 3, time: _time, text: '普通文字', images: const [], files: const []),
    ]);
    final reads = <(String, ImageAttachment)>[];
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          ownedSessionImageProvider.overrideWith((ref, key) async {
            expect(key.$1, source);
            reads.add((key.$2, key.$3));
            return tinyPng;
          }),
        ],
        child: MaterialApp(
          theme: buildDarkTheme(),
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          locale: const Locale('zh'),
          home: Scaffold(
            body: CompanionLog(
              entries: entries,
              name: '小鲸',
              onClose: () {},
              sessionId: 'room',
              sessionOwner: source,
              layout: CompanionLogLayout.full,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(SentAttachments), findsNWidgets(2));
    expect(reads, [('room', _photo)]);
    expect(find.text('看看这些'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('搜索聊天记录'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('图片和文件'));
    await tester.pumpAndSettle();
    expect(find.text('普通文字'), findsNothing);
    expect(find.byType(SentAttachments), findsNWidgets(2));
    await tester.enterText(find.byType(TextField), 'lake');
    await tester.pumpAndSettle();
    expect(tester.widget<SentAttachments>(find.byType(SentAttachments)).images, [_photo]);
    await tester.enterText(find.byType(TextField), 'ITINERARY');
    await tester.pumpAndSettle();
    expect(tester.widget<SentAttachments>(find.byType(SentAttachments)).files, [_note]);
  });
}
