// The sheets and dialogs of the remote pages: closing beside one means no, what was typed is
// asked about first, and a changed host key can't be missed.

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/computers_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/ui/remote/edit_computer_sheet.dart';
import 'package:dsh_app/ui/remote/host_key_dialog.dart';
import 'package:dsh_app/ui/common/app_dialog.dart';
import 'package:dsh_app/ui/theme/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../shell/golden_harness.dart';

const _beside = Offset(20, 20);

void main() {
  setUp(() => AppLocale.use(AppLocale.zhCN));

  Future<void> open(WidgetTester tester, void Function(BuildContext context) show) async {
    usePhoneSurface(tester);
    await tester.pumpWidget(
      goldenApp(
        brightness: Brightness.light,
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(onPressed: () => show(context), child: const Text('open')),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  testWidgets('the computer sheet closes beside it, asking only once something changed', (tester) async {
    const computer = PairedComputer(id: 'desk', name: '客厅电脑', key: 'test-key', addresses: ['192.168.1.8:47120']);
    EditComputerResult? result;
    await open(
      tester,
      (context) async => result = await showEditComputerSheet(context, computer, hasToken: false),
    );
    await tester.tapAt(_beside);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('computer-edit-name')), findsNothing);

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('computer-edit-name')), '书房电脑');
    await tester.pump();
    await tester.tapAt(_beside);
    await tester.pumpAndSettle();
    expect(find.text('放弃修改？'), findsOneWidget);
    await tester.tap(find.text(appL10n.botsKeepEditing));
    await tester.pumpAndSettle();
    expect(find.text('书房电脑'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('computer-edit-save')));
    await tester.pumpAndSettle();
    expect(find.text('放弃修改？'), findsNothing);
    expect(result?.name, '书房电脑');
  });

  testWidgets('a changed host key warns in the danger colours and is refused by default', (tester) async {
    const host = RelayHost(id: 'h', name: '家里的 Mac', online: true, fingerprint: 'AB12 CD34');
    bool? trusted;
    await open(tester, (context) async {
      trusted = await showAppDialog<bool>(
        context: context,
        builder: (_) => const RelayTrustDialog(host: host, keyChanged: true),
      );
    });
    final warning = find.textContaining('可能有人在冒充它');
    expect(warning, findsOneWidget);
    expect(find.text('AB12 CD34'), findsOneWidget);
    final colors = DshColors.of(tester.element(warning));
    expect(tester.widget<Text>(warning).style?.color, colors.onDangerContainer);
    final again = tester.widget<FilledButton>(find.widgetWithText(FilledButton, '重新信任'));
    expect(again.style?.backgroundColor?.resolve({}), colors.danger);
    await tester.tapAt(_beside);
    await tester.pumpAndSettle();
    expect(warning, findsNothing);
    expect(trusted, isNot(isTrue));
  });
}
