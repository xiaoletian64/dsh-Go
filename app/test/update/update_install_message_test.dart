import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/update_state.dart';
import 'package:dsh_app/ui/update/update_sheet.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  tearDown(() => AppLocale.use(AppLocale.zhCN));

  test('Chinese unknown outcome does not claim cancellation or native submission', () {
    AppLocale.use(AppLocale.zhCN);
    expect(describeUpdateProblem(UpdateProblem.installUnconfirmed), (
      '还不知道装好没有',
      '先处理系统提示，再重试。安装包还在。',
    ));
    expect(describeUpdateProblem(UpdateProblem.installCancelled).$1, '已取消安装');
  });

  test('English unknown outcome remains distinct from explicit cancellation', () {
    AppLocale.use(AppLocale.en);
    expect(describeUpdateProblem(UpdateProblem.installUnconfirmed), (
      'Install result unknown',
      'Respond to any system prompt, then retry. The package is still here.',
    ));
    expect(describeUpdateProblem(UpdateProblem.installCancelled).$1, isNot('Install result unknown'));
  });
}
