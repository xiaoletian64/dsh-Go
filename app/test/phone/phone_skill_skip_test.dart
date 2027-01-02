import 'package:dsh_app/runtime/runtime_state.dart';
import 'package:dsh_app/ui/phone/phone_skills_page.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'harness.dart';

class _Logs extends LocalRuntimeLogsController {
  _Logs(this.lines);

  final List<String> lines;

  @override
  List<String> build() => lines;
}

void main() {
  for (final (lines, reason) in [
    (
      [
        'phone skills: DRAFT_SKIPPED: noAction phase=finish',
        '[warn] phone skills: DRAFT_SKIPPED: noGoal phase=engine',
        '[warn] phone skills: DRAFT_SKIPPED: draftFlag phase=finish',
      ],
      '没看懂任务目标',
    ),
    (['phone skills: DRAFT_SKIPPED: modelSkip phase=offer'], '模型没有给出可用的技能草稿'),
    (['phone skills: DRAFT_SKIPPED: noAction phase=finish'], '可学习的操作太少'),
    (['phone skills: DRAFT_FAILED'], '草稿没能保存'),
    (['phone skills: DRAFT_SKIPPED: fixture-secret phase=offer'], null),
    (['other: DRAFT_SKIPPED: noGoal phase=engine'], null),
  ]) {
    testWidgets('empty draft page translates only known local reasons: ${lines.last}', (tester) async {
      await pumpPhone(
        tester,
        ProviderScope(
          overrides: [
            localRuntimeLogsProvider.overrideWith(() => _Logs([...lines, 'fixture-secret'])),
          ],
          child: const PhoneSkillsPage(drafts: true),
        ),
      );
      expect(find.text('没有要确认的草稿'), findsOneWidget);
      expect(find.textContaining('本机最近一次跳过起草'), reason == null ? findsNothing : findsOneWidget);
      if (reason != null) expect(find.textContaining(reason), findsOneWidget);
      expect(find.textContaining('fixture-secret'), findsNothing);
    });
  }
}
