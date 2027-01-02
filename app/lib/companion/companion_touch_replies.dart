import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'companion_initiative_owner.dart' show companionInitiativeClockProvider;
import 'companion_reply.dart' show companionWithoutMarks;
import 'social/social_model_transport.dart' show socialLanguage, socialModel;

final companionTouchRepliesProvider = AsyncNotifierProvider<CompanionTouchReplies, bool>(CompanionTouchReplies.new);

/// An opt-in line on her existing text-only route. The allowance belongs to
/// this device, across characters and visits, including failed requests.
class CompanionTouchReplies extends AsyncNotifier<bool> {
  static const _enabled = 'companion_touch_replies';
  static const _budget = 'companion_touch_requests';
  final _last = <String, int>{};
  bool _pending = false;
  late SharedPreferences _prefs;

  @override
  Future<bool> build() async {
    _prefs = await SharedPreferences.getInstance();
    return _prefs.getBool(_enabled) ?? false;
  }

  Future<void> set(bool enabled) async {
    state = AsyncData(enabled);
    await _prefs.setBool(_enabled, enabled);
  }

  Future<String?> reply({
    required String zone,
    required String event,
    required Future<String> Function() persona,
    required bool Function() current,
  }) async {
    if (_pending || state.value != true) return null;
    final clock = ref.read(companionInitiativeClockProvider)();
    if (_last[zone] case final at? when clock.monoMs - at < 3000) return null;
    final day = ((clock.wallMs + clock.offsetMinutes * 60000) ~/ Duration.millisecondsPerDay).toString();
    final ledger = _prefs.getStringList(_budget);
    final used = ledger != null && ledger.first == day ? int.parse(ledger.last) : 0;
    if (used >= 20) return null;

    _pending = true;
    final over = Completer<void>();
    try {
      final character = await persona();
      if (!current() || !ref.mounted || state.value != true) return null;
      _last[zone] = clock.monoMs;
      await _prefs.setStringList(_budget, [day, '${used + 1}']);
      if (!current() || !ref.mounted || state.value != true) return null;
      final reply = await socialModel(ref)(
        system: '$character\n\n用 language 指定的语言，以你的口吻对刚才的互动自然地回应一句。只输出要说的话，不加动作、标记或解释。',
        input: jsonEncode({'language': socialLanguage(), 'event': event}),
        maxTokens: 800,
        cancelled: over.future,
      ).timeout(const Duration(seconds: 10));
      final words = companionWithoutMarks(reply).replaceAll(RegExp(r'\s+'), ' ').trim();
      return ref.mounted && state.value == true && current() && words.isNotEmpty && words.length <= 120 ? words : null;
    } on Object {
      // The room has its own fallback lines, including when the model is offline.
      return null;
    } finally {
      over.complete();
      _pending = false;
    }
  }
}
