import 'package:dsh_app/pets/pet_mood.dart';
import 'package:dsh_app/pets/pet_signals.dart';
import 'package:dsh_app/pets/pet_state.dart';
import 'package:dsh_app/state/agent_activity_state.dart';
import 'package:dsh_app/state/agent_backend_state.dart';
import 'package:dsh_app/state/android_features.dart';
import 'package:dsh_app/state/app_info.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/live_activity_state.dart';
import 'package:dsh_app/state/notify_state.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support.dart';

class _Local extends LocalConnectionController {
  @override
  Future<HostConnection?> build() async => null;
}

class _Host extends ActiveHostController {
  @override
  HostRef build() => HostRef.local;

  @override
  Future<void> get ready async {}

  @override
  void select(HostRef host) => state = host;
}

class _Choice extends AgentBackendChoiceController {
  @override
  String? build() => 'acp:agy';

  @override
  Future<void> select(String? backendId, {bool temporary = false}) async => state = backendId;
}

class _Chat extends AgentChatController {
  static const session = AgentLiveSession(
    key: 'acp:agy/work:1',
    backendId: 'acp:agy',
    sessionId: 'work:1',
    cwd: '',
    status: 'idle',
    title: 'Project A',
  );
  String? opened;
  String? petRequestId;

  @override
  AgentChatView build() => AgentChatView(backendId: session.backendId, session: session);

  @override
  void openNotification(String id) => opened = id;

  void push(List<Map<String, Object?>> events, {bool stopping = false}) {
    final transcript = state.transcript..apply(events);
    state = AgentChatView(
      backendId: session.backendId,
      session: session,
      transcript: transcript,
      stopping: stopping,
      petRequestId: petRequestId,
      liveEnd: events.any((e) => e['type'] == 'turn.end'),
    );
  }

  void permission(String id) => push([
    {
      'type': 'permission.request',
      'request': {'requestId': id, 'toolName': 'test'},
    },
  ]);

  void run() => push([
    {'type': 'turn.start', 'turn': 1},
  ]);
  void finish(String kind) => push([
    {
      'type': 'turn.end',
      'turn': 1,
      'reason': {'kind': kind},
    },
    {'type': 'session.status', 'status': 'idle'},
  ]);
  void ask({bool auth = false}) => push([
    {
      'type': 'question.request',
      'request': {
        'requestId': 'q',
        'questions': [
          {'question': 'private text', if (auth) 'purpose': 'auth'},
        ],
      },
    },
  ]);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ProviderContainer scope;
  late _Chat chat;
  late FakeNotifyChannel channel;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    channel = FakeNotifyChannel();
    chat = _Chat();
    final remote = fakeHostConnection(local: false, kind: HostKind.ssh, hostId: 'build');
    addTearDown(remote.client.close);
    scope = ProviderContainer(
      overrides: [
        localConnectionProvider.overrideWith(_Local.new),
        activeConnectionProvider.overrideWith((ref) => AsyncData(
          ref.watch(activeHostProvider).kind == HostKind.ssh ? remote : null,
        )),
        alertSourceFactoryProvider.overrideWithValue((_) => FakeAlertSource()),
        activeHostProvider.overrideWith(_Host.new),
        agentBackendChoiceProvider.overrideWith(_Choice.new),
        agentChatProvider.overrideWith(() => chat),
        notifyChannelProvider.overrideWithValue(channel),
        operatingSystemProvider.overrideWithValue('android'),
        petSignalsProvider.overrideWithValue(PetSignals(lastInteraction: DateTime.now())),
        petStateProvider.overrideWithValue(const PetState()),
      ],
    );
    addTearDown(scope.dispose);
    scope.listen(chatAlertsProvider, (_, _) {});
    scope.listen(liveActivityProvider, (_, _) {});
    await settle();
  });

  test('a background local ACP turn has a live target, question and completion with no inline actions', () async {
    scope.read(appForegroundProvider.notifier).set(false);
    chat.run();
    await settle();
    final live = scope.read(liveActivityProvider);
    expect(live?.kind, LiveKind.running);
    expect(live?.target, const PetTarget(HostRef.local, 'ext:acp:agy:work:1'));
    chat.ask();
    await settle();
    expect(scope.read(liveActivityProvider)?.kind, LiveKind.waiting);
    expect(channel.shown.single.kind, 'question');
    expect(channel.shown.single.text, isNot(contains('private text')));
    expect(channel.shown.single.canApprove, isFalse);
    chat.push([
      {'type': 'question.settled', 'requestId': 'q'},
    ]);
    await settle();
    expect(channel.cancelled.single.$2, 'agent:q');
    chat.finish('completed');
    await settle();
    expect(channel.shown.map((post) => post.kind), ['question', 'done']);
    expect(scope.read(liveActivityProvider)?.kind, LiveKind.done);
    final post = channel.shown.last;
    await scope.read(agentBackendChoiceProvider.notifier).select(null);
    scope.read(chatAlertsProvider.notifier).open(post.host, post.sessionId);
    expect(scope.read(agentBackendChoiceProvider), 'acp:agy');
    expect(chat.opened, 'work:1');
  });

  test('#4555 a native alert opens the same chat that was left behind an agent', () {
    final alerts = scope.read(chatAlertsProvider.notifier);
    scope.read(currentSessionProvider.notifier).select('native');
    const target = 'ext:acp:agy:work:1';
    expect(scope.read(viewedChatProvider)?.sessionId, target);

    alerts.open(HostRef.local, 'native');
    expect(scope.read(agentBackendChoiceProvider), isNull);
    expect(scope.read(viewedChatProvider)?.sessionId, 'native');

    alerts.open(HostRef.local, target);
    expect(scope.read(agentBackendChoiceProvider), 'acp:agy');
    expect(chat.opened, 'work:1');
    expect(scope.read(currentSessionProvider), 'native');
  });

  test('#4555 a late native restore cannot override a cold agent notification tap', () async {
    final prefs = await SharedPreferences.getInstance();
    const saved = '{"host":"local:local","sessionId":"native"}';
    await prefs.setString(CurrentSessionController.selectionKey, saved);
    scope.invalidate(currentSessionProvider);
    expect(scope.read(currentSessionProvider), isNull);
    scope.read(chatAlertsProvider.notifier).open(HostRef.local, 'ext:acp:agy:work:1');
    await settle();
    expect(chat.opened, 'work:1');
    expect(scope.read(currentSessionProvider), isNull);
    expect(prefs.getString(CurrentSessionController.selectionKey), saved);
  });

  test('current chat stays quiet, pending approval follows backgrounding, details remain private', () async {
    await scope.read(notifyPrefsProvider.notifier).setHideDetails(true);
    chat.run();
    chat.permission('p');
    await settle();
    expect(scope.read(chatAlertsProvider), isNull);
    scope.read(appForegroundProvider.notifier).set(false);
    await settle();
    expect(channel.shown.single.kind, 'approval');
    expect(channel.shown.single.title, AppInfo.name);
    expect(scope.read(liveActivityProvider)?.title, AppInfo.name);
    expect(scope.read(liveActivityProvider)?.requestId, isNull);
  });

  test('a muted approval does not hide a question in the same turn', () async {
    await scope.read(notifyPrefsProvider.notifier).setApproval(false);
    scope.read(appForegroundProvider.notifier).set(false);
    chat.run();
    chat.permission('p');
    chat.ask();
    await settle();
    expect(channel.shown.single.kind, 'question');
    expect(scope.read(liveActivityProvider)?.kind, LiveKind.waiting);
    chat.push([
      {'type': 'question.settled', 'requestId': 'q'},
    ]);
    await settle();
    expect(channel.cancelled.last.$2, 'agent:q');
    expect(channel.shown, hasLength(1));
    expect(scope.read(liveActivityProvider), isNull);
  });

  test('re-enabling notifications does not replay a result that finished while disabled', () async {
    final prefs = scope.read(notifyPrefsProvider.notifier);
    scope.read(appForegroundProvider.notifier).set(false);
    chat.run();
    await settle();
    await prefs.setEnabled(false);
    chat.finish('completed');
    await settle();
    expect(channel.shown, isEmpty);
    expect(scope.read(livePushProvider).activity, isNull);
    await prefs.setEnabled(true);
    await settle();
    expect(scope.read(livePushProvider).activity, isNull);
  });

  test('other screens show an error banner, authentication prompts and a user stop stay silent', () async {
    scope.read(chatOnScreenProvider.notifier).set(false);
    chat.run();
    chat.ask(auth: true);
    await settle();
    expect(scope.read(chatAlertsProvider), isNull);
    chat.finish('error');
    await settle();
    expect(scope.read(chatAlertsProvider)?.kind, AlertKind.failed);
    scope.read(chatAlertsProvider.notifier).dismissBanner(scope.read(chatAlertsProvider)!);
    chat.run();
    chat.push([], stopping: true);
    await settle();
    chat.finish('interrupted');
    await settle();
    expect(scope.read(chatAlertsProvider), isNull);
    expect(channel.shown, isEmpty);
  });

  test('#4425 only the pet’s own committed answer reaches its bubble, not the notification', () async {
    final events = <PetEvent>[];
    final sub = scope.read(petEventBusProvider).events.listen(events.add);
    addTearDown(sub.cancel);
    scope.read(appForegroundProvider.notifier).set(false);
    chat.petRequestId = 'pet';
    chat.run();
    chat.push([
      {'type': 'user.message', 'id': 'pet', 'text': 'ask'},
      {
        'type': 'assistant.message',
        'attemptId': 'first',
        'blocks': [
          {'type': 'reasoning', 'text': 'private thought'},
          {'type': 'text', 'text': '**Short**\nanswer'},
        ],
      },
    ]);
    chat.finish('completed');
    await settle();
    expect(events.single.preview, 'Short answer');
    expect(events.single.bubble, true);
    expect(events.single.target, const PetTarget(HostRef.local, 'ext:acp:agy:work:1'));
    expect(channel.shown.single.text, isNot(contains('answer')));
    chat.run();
    chat.push([
      {'type': 'user.message', 'id': 'other', 'text': 'question from elsewhere'},
      {
        'type': 'assistant.message',
        'attemptId': 'second',
        'blocks': [
          {'type': 'text', 'text': 'unrelated result'},
        ],
      },
    ]);
    chat.finish('completed');
    await settle();
    expect(events, hasLength(1));
    expect(channel.shown, hasLength(2));
  });

  test('#4425 private previews and sign-in forms never disclose agent text to the pet', () async {
    final events = <PetEvent>[];
    final sub = scope.read(petEventBusProvider).events.listen(events.add);
    addTearDown(sub.cancel);
    await scope.read(notifyPrefsProvider.notifier).setHideDetails(true);
    scope.read(appForegroundProvider.notifier).set(false);
    chat.petRequestId = 'id';
    chat.push([
      {'type': 'user.message', 'id': 'id', 'text': 'ask'},
      {'type': 'turn.start', 'turn': 1},
    ]);
    chat.ask(auth: true);
    expect(events, isEmpty);
    chat.push([
      {
        'type': 'assistant.message',
        'attemptId': 'answer',
        'blocks': [
          {'type': 'text', 'text': 'private answer'},
        ],
      },
    ]);
    chat.finish('completed');
    await settle();
    expect(events.single.preview, isNull);
    expect(channel.shown.single.title, AppInfo.name);
  });

  test('#4555 one live batch can contain both edges of a fast turn', () async {
    scope.read(appForegroundProvider.notifier).set(false);
    chat.push([
      {'type': 'turn.start', 'turn': 7},
      {
        'type': 'turn.end',
        'turn': 7,
        'reason': {'kind': 'error'},
      },
    ]);
    await settle();
    expect(channel.shown.single.kind, 'failed');
    expect(scope.read(liveActivityProvider)?.kind, LiveKind.failed);
    chat.push([
      {'type': 'session.title', 'title': 'Renamed'},
    ]);
    await settle();
    expect(channel.shown, hasLength(1));
  });

  test('#4555 a muted external conversation keeps approvals but suppresses results', () async {
    scope.read(appForegroundProvider.notifier).set(false);
    final key = resultMuteKey(HostRef.local, 'ext:acp:agy:work:1');
    await scope.read(notifyPrefsProvider.notifier).setResultMuted(key, true);
    chat.run();
    chat.permission('check');
    await settle();
    expect(channel.shown.single.kind, 'approval');
    chat.push([
      {'type': 'permission.settled', 'requestId': 'check'},
    ]);
    chat.finish('completed');
    await settle();
    expect(channel.shown, hasLength(1));
    expect(scope.read(liveActivityProvider), isNull);
    await scope.read(notifyPrefsProvider.notifier).setResultMuted(key, false);
    await settle();
    expect(scope.read(liveActivityProvider), isNull);
  });

  test('#4555 a retained SSH client cannot publish under the next host’s name', () async {
    scope.read(appForegroundProvider.notifier).set(false);
    final hosts = scope.read(activeHostProvider.notifier);
    hosts.select(const HostRef.ssh('build'));
    chat.run();
    await settle();
    expect(scope.read(liveActivityProvider)?.kind, LiveKind.running);
    hosts.select(const HostRef.ssh('other'));
    await settle();
    chat.ask();
    await settle();
    expect(scope.read(agentActivityProvider), isNull);
    expect(scope.read(liveActivityProvider), isNull);
    expect(channel.shown, isEmpty);
  });

  test('#4555 an SSH agent preserves the host across the live card, alert and tap', () async {
    const remote = HostRef.ssh('build');
    scope.read(activeHostProvider.notifier).select(remote);
    scope.read(appForegroundProvider.notifier).set(false);
    chat.run();
    await settle();
    expect(scope.read(liveActivityProvider)?.target, const PetTarget(remote, 'ext:acp:agy:work:1'));
    chat.ask();
    await settle();
    final post = channel.shown.single;
    expect(post.host, remote);
    scope.read(activeHostProvider.notifier).select(HostRef.local);
    await scope.read(agentBackendChoiceProvider.notifier).select(null);
    scope.read(chatAlertsProvider.notifier).open(post.host, post.sessionId);
    expect(scope.read(activeHostProvider), remote);
    expect(scope.read(agentBackendChoiceProvider), 'acp:agy');
    expect(chat.opened, 'work:1');
  });

  test('disabling results and changing hosts never present an old completion', () async {
    await scope.read(notifyPrefsProvider.notifier).setDone(false);
    scope.read(appForegroundProvider.notifier).set(false);
    chat.run();
    await settle();
    chat.finish('completed');
    await settle();
    expect(channel.shown, isEmpty);
    expect(scope.read(liveActivityProvider), isNull);
    expect(agentTarget(const HostRef.ssh('host'), 'ext:claude:a'), (backend: 'claude', id: 'a'));
    expect(agentTarget(const HostRef.direct('host'), 'ext:claude:a'), isNull);
    expect(agentTarget(HostRef.local, 'native-session'), isNull);
  });
}
