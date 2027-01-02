import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../phone/phone_self_check.dart';
import '../common/list_page_row.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import '../shell/page_frame.dart';
import 'phone_widgets.dart';
import 'phone_trace_self_check_panel.dart';

class PhoneSelfCheckPage extends StatelessWidget {
  const PhoneSelfCheckPage({super.key});

  @override
  Widget build(BuildContext context) => AppPage.list(
    title: context.l10n.phoneSelfCheckTitle,
    children: const [PhoneSelfCheckPanel(), SizedBox(height: 12), PhoneTraceSelfCheckPanel()],
  );
}

/// Local partial check, independent of the model/engine and ordinary task actions.
class PhoneSelfCheckPanel extends StatefulWidget {
  const PhoneSelfCheckPanel({super.key, this.channel = const PhoneSelfCheckChannel(), this.report});
  final PhoneSelfCheckChannel channel;
  final PhoneSelfCheckReport? report;

  @override
  State<PhoneSelfCheckPanel> createState() => _PhoneSelfCheckPanelState();
}

class _PhoneSelfCheckPanelState extends State<PhoneSelfCheckPanel> {
  late final PhoneSelfCheckController _controller;
  late final PhoneSelfCheckReport _report;
  late final AppLifecycleListener _lifecycle;
  bool _saving = false;
  String _nextProfile = 'probe_b';

  @override
  void initState() {
    super.initState();
    _controller = PhoneSelfCheckController(channel: widget.channel)..addListener(_changed);
    _report = widget.report ?? PhoneSelfCheckReport();
    _lifecycle = AppLifecycleListener(
      onStateChange: (state) {
        _controller.setVisible(state == AppLifecycleState.resumed);
      },
    );
    unawaited(_controller.refresh());
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    _controller.removeListener(_changed);
    _controller.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_saving) return;
    final snapshot = _controller.snapshot;
    setState(() => _saving = true);
    var saved = false;
    try {
      await _report.save(snapshot);
      saved = true;
    } catch (_) {
      /* No exception details are displayed. */
    }
    if (!mounted) return;
    setState(() => _saving = false);
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text(saved ? context.l10n.phoneSelfCheckSaved : context.l10n.phoneSelfCheckSaveFailed)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final snapshot = _controller.snapshot;
    // A rejected start can still report why the check did not run.
    final emptyReport = snapshot.state == 'idle' && snapshot.reason == null;
    // Refused commands include the previous report. Only summarize that report on a successful read.
    final failures = snapshot.steps.where(
      (step) => step.reason != null && (step.state == 'fail' || step.state == 'unknown'),
    );
    final failedStep = snapshot.accepted && !_controller.readFailed ? failures.firstOrNull : null;
    final reason = _controller.readFailed
        ? 'unavailable'
        : phoneSelfCheckReasonGroup(snapshot.reason ?? failedStep?.reason);
    // An unconfirmed release disconnects the borrowed channel even when the probe itself failed first.
    final cleanup = phoneSelfCheckReasonGroup(failures.where((step) => step.stage == 'cleanup').firstOrNull?.reason);
    final showCleanup =
        failedStep != null && cleanup != reason && (cleanup == 'cleanup' || cleanup == 'target_cleanup');
    final probeFailed = failedStep?.stage == 'input_probe' && failedStep!.observed;
    final probeHint = switch ((reason, failedStep?.probeStage)) {
      ('input_window' || 'denied', 'activity_start') => l10n.phoneSelfCheckProbeStartFailed,
      ('input' || 'denied', 'input_send') => l10n.phoneSelfCheckProbeSendFailed,
      ('input', 'receipt_wait') => l10n.phoneSelfCheckProbeNoReceipt,
      _ => null,
    };
    final text = Theme.of(context).textTheme;
    final colors = DshColors.of(context);
    final quiet = text.bodyMedium?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant);
    final wide = FilledButton.styleFrom(minimumSize: const Size.fromHeight(48));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ListPageCard(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 6,
                children: [
                  Text(
                    l10n.phoneSelfCheckRunState(snapshot.state),
                    key: const ValueKey('self-check-state'),
                    style: text.titleMedium,
                  ),
                  if (reason != 'none') Text(l10n.phoneSelfCheckReason(reason), style: quiet),
                  if (probeHint != null) Text(probeHint, style: quiet),
                  if (probeFailed) Text(l10n.phoneSelfCheckProbeScope, style: quiet),
                  if (showCleanup) Text(l10n.phoneSelfCheckReason(cleanup), style: quiet),
                  const SizedBox(height: 6),
                  if (snapshot.active)
                    OutlinedButton(
                      key: const ValueKey('self-check-cancel'),
                      style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(48)),
                      onPressed: _controller.canCancel ? () => unawaited(_controller.cancel()) : null,
                      child: Text(l10n.phoneSelfCheckCancel),
                    )
                  else if (_controller.readFailed && !snapshot.available)
                    FilledButton(
                      key: const ValueKey('self-check-retry'),
                      style: wide,
                      onPressed: _controller.refresh,
                      child: Text(l10n.commonRetry),
                    )
                  else
                    FilledButton(
                      key: const ValueKey('self-check-start'),
                      style: wide,
                      onPressed: _controller.canStart
                          ? () => unawaited(_controller.start(profile: _nextProfile))
                          : null,
                      child: Text(l10n.phoneSelfCheckStart),
                    ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        PhoneOptionsFold(
          key: const ValueKey('self-check-details'),
          title: l10n.phoneSelfCheckTechnicalDetails,
          children: [
            const SizedBox(height: 24),
            ListPageCard(
              key: const ValueKey('self-check-profile'),
              title: l10n.phoneSelfCheckProfileChoice,
              children: [
                for (final profile in phoneSelfCheckProfiles)
                  Semantics(
                    selected: _nextProfile == profile,
                    inMutuallyExclusiveGroup: true,
                    child: ListPageRow(
                      leading: Icon(_nextProfile == profile ? AppIcons.radioOn : AppIcons.radioOff),
                      title: l10n.phoneSelfCheckProfile(profile),
                      titleMaxLines: 2,
                      subtitle: switch (profile) {
                        'target_c2' => l10n.phoneSelfCheckTargetC2Scope,
                        'target_c1' => l10n.phoneSelfCheckTargetScope,
                        _ => l10n.phoneSelfCheckScope,
                      },
                      subtitleMaxLines: 3,
                      chevron: false,
                      onTap: _controller.canStart ? () => setState(() => _nextProfile = profile) : null,
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 24),
            ListPageCard(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
                  child: Text(
                    l10n.phoneSelfCheckReportProfile(snapshot.profile ?? 'unknown'),
                    key: const ValueKey('self-check-report-profile'),
                    style: text.titleSmall,
                  ),
                ),
                for (final step in snapshot.steps)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 7),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      spacing: 12,
                      children: [
                        Expanded(
                          flex: 3,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            spacing: 2,
                            children: [
                              Text(l10n.phoneSelfCheckStage(step.stage), style: text.bodyMedium),
                              if (step.reason != null)
                                Text(
                                  l10n.phoneSelfCheckReason(phoneSelfCheckReasonGroup(step.reason)),
                                  key: ValueKey('self-check-reason-${step.stage}'),
                                  style: text.bodySmall?.copyWith(color: colors.textTertiary),
                                ),
                              if (step.probeFailure case final detail?)
                                Text(detail, style: AppType.monoSmall(color: colors.textTertiary)),
                            ],
                          ),
                        ),
                        Expanded(
                          child: Text(
                            l10n.phoneSelfCheckStepState(step.state),
                            key: ValueKey('self-check-step-${step.stage}'),
                            textAlign: TextAlign.end,
                            style: text.bodyMedium?.copyWith(
                              color: switch (step.state) {
                                'pass' => colors.success,
                                'fail' => colors.danger,
                                _ => colors.textTertiary,
                              },
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  child: Row(
                    children: [
                      Expanded(
                        child: TextButton(
                          key: const ValueKey('self-check-refresh'),
                          onPressed: _controller.commandPending ? null : () => unawaited(_controller.refresh()),
                          child: Text(l10n.phoneSelfCheckRefresh, textAlign: TextAlign.center),
                        ),
                      ),
                      Expanded(
                        child: TextButton(
                          key: const ValueKey('self-check-save'),
                          onPressed: _saving || _controller.commandPending || !snapshot.available || emptyReport
                              ? null
                              : _save,
                          child: Text(
                            _saving ? l10n.phoneSelfCheckSaving : l10n.phoneSelfCheckSave,
                            textAlign: TextAlign.center,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            PageFootnote(emptyReport ? l10n.phoneSelfCheckNoReport : l10n.phoneSelfCheckReportHint),
            const SizedBox(height: 12),
          ],
        ),
      ],
    );
  }
}
