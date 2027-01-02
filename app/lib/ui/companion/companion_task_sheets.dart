// Changing what she was asked to do: a reminder's words and time, or what a computer was given
// (which day, the new file, until when, and what it does without the person).

import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../common/app_sheet.dart';
import '../common/discard_guard.dart';
import '../common/expand_reveal.dart';
import '../common/sheet_title_bar.dart';
import '../providers/provider_widgets.dart' show FormFieldBlock, FormFieldGroup;
import '../settings/settings_widgets.dart';
import 'companion_form_sheet.dart';

String _two(int value) => value.toString().padLeft(2, '0');
String _day(DateTime at) => '${at.year.toString().padLeft(4, '0')}-${_two(at.month)}-${_two(at.day)}';
String _minute(DateTime at) => '${_day(at)} ${_two(at.hour)}:${_two(at.minute)}';

/// 「11月21日 08:00」; the year only when it is not this one.
String companionMoment(L10n l10n, DateTime at) =>
    '${at.year == DateTime.now().year ? l10n.monthDay(at) : _day(at)} ${_two(at.hour)}:${_two(at.minute)}';

/// Saves a reminder as typed; resolves to what is wrong, said under the time, or null once saved.
typedef CompanionReminderSave = Future<String?> Function(String text, String when, String zone);

Future<void> showCompanionReminderEdit(
  BuildContext context, {
  required String text,
  required String when,
  required String zone,
  required CompanionReminderSave save,
}) => showAppSheet<void>(
  context,
  isScrollControlled: true,
  builder: (_) => _ReminderEdit(text: text, when: when, zone: zone, save: save),
);

class _ReminderEdit extends StatefulWidget {
  const _ReminderEdit({required this.text, required this.when, required this.zone, required this.save});

  final String text, when, zone;
  final CompanionReminderSave save;

  @override
  State<_ReminderEdit> createState() => _ReminderEditState();
}

class _ReminderEditState extends State<_ReminderEdit> {
  late final _text = TextEditingController(text: widget.text);
  late final _when = TextEditingController(text: widget.when);
  late final _zone = TextEditingController(text: widget.zone);
  late final _edits = Listenable.merge([_text, _when, _zone]);
  String? _problem;
  bool _saving = false;

  @override
  void dispose() {
    _text.dispose();
    _when.dispose();
    _zone.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    setState(() {
      _saving = true;
      _problem = null;
    });
    final problem = await widget.save(_text.text, _when.text, _zone.text);
    if (!mounted) return;
    if (problem == null) return Navigator.pop(context);
    setState(() {
      _saving = false;
      _problem = problem;
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return DiscardGuard(
      listenable: _edits,
      isDirty: () => _text.text != widget.text || _when.text != widget.when || _zone.text != widget.zone,
      child: CompanionFormSheet(
        title: l10n.companionReminderEdit,
        action: l10n.commonSave,
        busy: _saving,
        onAction: () => unawaited(_save()),
        children: [
          SheetGroup(
            children: [
              FormFieldGroup(
                children: [
                  FormFieldBlock(
                    label: l10n.companionReminderText,
                    child: TextField(controller: _text, minLines: 1, maxLines: 3),
                  ),
                  FormFieldBlock(
                    label: l10n.companionReminderWhen,
                    error: _problem,
                    child: TextField(
                      controller: _when,
                      decoration: InputDecoration(
                        hintText: l10n.companionReminderWhenHint,
                        error: _problem == null ? null : const SizedBox.shrink(),
                      ),
                    ),
                  ),
                  FormFieldBlock(
                    label: l10n.companionReminderZone,
                    child: TextField(
                      controller: _zone,
                      autocorrect: false,
                      decoration: InputDecoration(hintText: l10n.companionReminderZoneHint),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// A computer task's agreement as the sheet leaves it. [deadline] is `YYYY-MM-DD HH:mm`, empty to
/// keep the one it has.
typedef CompanionTaskEdits = ({
  String date,
  String name,
  String formats,
  String deadline,
  bool clearDeadline,
  String afterExit,
  bool allowQueue,
  bool chooseInputs,
  bool chooseOutput,
});

/// Saves from [sheet]'s context; false leaves the sheet open, with what was given to [failed].
typedef CompanionTaskSave = Future<bool> Function(
  BuildContext sheet,
  CompanionTaskEdits edits,
  ValueChanged<String> failed,
);

/// Rows appear for what the task has: a [date], a [name], its [formats], and new [inputs] or a new
/// [output] to pick once it is saved.
Future<void> showCompanionTaskEdit(
  BuildContext context, {
  (String label, String value)? date,
  (String label, String value)? name,
  String? formats,
  String? zone,
  required int? deadlineAtMs,
  required String afterExit,
  required bool allowQueue,
  required String inputs,
  String? output,
  required CompanionTaskSave save,
}) => showAppSheet<void>(
  context,
  isScrollControlled: true,
  builder: (_) => _TaskEdit(
    date: date,
    name: name,
    zone: zone,
    deadlineAtMs: deadlineAtMs,
    inputs: inputs,
    output: output,
    save: save,
    initial: (
      date: date?.$2 ?? '',
      name: name?.$2 ?? '',
      formats: formats ?? '',
      deadline: '',
      clearDeadline: false,
      afterExit: afterExit,
      allowQueue: allowQueue,
      chooseInputs: false,
      chooseOutput: false,
    ),
  ),
);

class _TaskEdit extends StatefulWidget {
  const _TaskEdit({
    required this.initial,
    required this.date,
    required this.name,
    required this.zone,
    required this.deadlineAtMs,
    required this.inputs,
    required this.output,
    required this.save,
  });

  final CompanionTaskEdits initial;
  final (String, String)? date, name;
  final String? zone, output;
  final int? deadlineAtMs;
  final String inputs;
  final CompanionTaskSave save;

  @override
  State<_TaskEdit> createState() => _TaskEditState();
}

class _TaskEditState extends State<_TaskEdit> {
  late final _name = TextEditingController(text: widget.initial.name);
  late String _date = widget.initial.date;
  late String _formats = widget.initial.formats;
  String _deadline = '';
  bool _clearDeadline = false;
  late bool _continues = widget.initial.afterExit == 'continue';
  late bool _allowQueue = widget.initial.allowQueue;
  bool _chooseInputs = false, _chooseOutput = false, _saving = false;
  String? _problem;

  CompanionTaskEdits get _edits => (
    date: _date,
    name: _name.text.trim(),
    formats: _formats,
    deadline: _deadline,
    clearDeadline: _clearDeadline,
    afterExit: _continues ? 'continue' : 'pause',
    allowQueue: _allowQueue,
    chooseInputs: _chooseInputs,
    chooseOutput: _chooseOutput,
  );

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<DateTime?> _pickDay(DateTime initial) => showDatePicker(
    context: context,
    initialDate: initial,
    firstDate: DateTime(1970),
    lastDate: DateTime(2100, 12, 31),
  );

  Future<void> _pickDate() async {
    final day = await _pickDay(DateTime.tryParse(_date) ?? DateTime.now());
    if (day != null && mounted) setState(() => _date = _day(day));
  }

  Future<void> _pickDeadline() async {
    final at = switch (widget.deadlineAtMs) {
      _ when _deadline.isNotEmpty => DateTime.parse(_deadline),
      final int ms => DateTime.fromMillisecondsSinceEpoch(ms),
      null => DateTime.now().add(const Duration(hours: 1)),
    };
    final day = await _pickDay(at);
    if (day == null || !mounted) return;
    final time = await showTimePicker(context: context, initialTime: TimeOfDay.fromDateTime(at));
    if (time == null || !mounted) return;
    setState(() => _deadline = _minute(DateTime(day.year, day.month, day.day, time.hour, time.minute)));
  }

  Future<void> _save() async {
    setState(() {
      _saving = true;
      _problem = null;
    });
    final saved = await widget.save(context, _edits, (problem) {
      if (mounted) setState(() => _problem = problem);
    });
    if (!mounted) return;
    if (saved) return Navigator.pop(context);
    setState(() => _saving = false);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final had = widget.deadlineAtMs;
    final deadline = _deadline.isNotEmpty
        ? companionMoment(l10n, DateTime.parse(_deadline))
        : had == null
        ? l10n.commonNotSet
        : companionMoment(l10n, DateTime.fromMillisecondsSinceEpoch(had));
    return DiscardGuard(
      listenable: _name,
      isDirty: () => _edits != widget.initial,
      child: CompanionFormSheet(
        title: l10n.companionNotesEdit,
        action: l10n.commonSave,
        busy: _saving,
        problem: _problem,
        onAction: () => unawaited(_save()),
        children: [
          if (widget.name case (final label, _))
            SheetGroup(
              children: [
                FormFieldGroup(
                  children: [
                    FormFieldBlock(
                      label: label,
                      child: TextField(controller: _name, autocorrect: false),
                    ),
                  ],
                ),
              ],
            ),
          if (_formats.isNotEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: SheetTitleBar.inset, vertical: 6),
              child: SegmentedPill<String>(
                segments: const [
                  PillSegment('md,txt', 'Markdown + .txt'),
                  PillSegment('md', 'Markdown'),
                  PillSegment('txt', '.txt'),
                ],
                selected: _formats,
                onChanged: (value) => setState(() => _formats = value),
                expand: true,
              ),
            ),
          SheetGroup(
            children: [
              if (widget.date case (final label, _))
                SettingsTile(title: label, value: Text(_date), onTap: () => unawaited(_pickDate())),
              ExpandReveal(
                open: !_clearDeadline,
                child: SettingsTile(
                  key: const ValueKey('companion-task-deadline'),
                  title: l10n.companionNotesDeadlineField,
                  subtitle: _deadline.isEmpty ? null : widget.zone,
                  value: Text(deadline),
                  onTap: () => unawaited(_pickDeadline()),
                ),
              ),
              if (had != null || _deadline.isNotEmpty)
                SettingsSwitchTile(
                  title: l10n.companionNotesClearDeadline,
                  value: _clearDeadline,
                  onChanged: (value) => setState(() => _clearDeadline = value),
                ),
            ],
          ),
          SheetGroup(
            children: [
              SettingsSwitchTile(
                title: l10n.companionNotesContinue,
                value: _continues,
                onChanged: (value) => setState(() => _continues = value),
              ),
              SettingsSwitchTile(
                title: l10n.companionNotesAllowQueue,
                value: _allowQueue,
                onChanged: (value) => setState(() => _allowQueue = value),
              ),
            ],
          ),
          SheetGroup(
            children: [
              SettingsSwitchTile(
                title: widget.inputs,
                value: _chooseInputs,
                onChanged: (value) => setState(() => _chooseInputs = value),
              ),
              if (widget.output case final output?)
                SettingsSwitchTile(
                  title: output,
                  value: _chooseOutput,
                  onChanged: (value) => setState(() => _chooseOutput = value),
                ),
            ],
          ),
        ],
      ),
    );
  }
}
