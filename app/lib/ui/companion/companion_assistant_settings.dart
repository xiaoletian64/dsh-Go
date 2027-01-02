import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../l10n/l10n.dart';
import '../common/app_sheet.dart';
import '../common/sheet_title_bar.dart';
import '../settings/settings_widgets.dart';

Future<void> showCompanionAssistantSettings(BuildContext context) =>
    showAppSheet<void>(context, builder: (_) => const _AssistantSettings());

class _AssistantSettings extends StatefulWidget {
  const _AssistantSettings();

  @override
  State<_AssistantSettings> createState() => _AssistantSettingsState();
}

class _AssistantSettingsState extends State<_AssistantSettings> {
  static const _app = MethodChannel('dsh/app');
  late final AppLifecycleListener _lifecycle;
  late Future<Map<String, bool>?> _status;
  bool _settingsMissing = false;
  bool _permissionsMissing = false;
  bool _askingCalendar = false;
  bool _calendarDenied = false;

  Future<Map<String, bool>?> _read() => _app.invokeMapMethod<String, bool>('companionAssistantStatus');

  @override
  void initState() {
    super.initState();
    _status = _read();
    _lifecycle = AppLifecycleListener(onResume: _refresh);
  }

  void _refresh() => setState(() => _status = _read());

  @override
  void dispose() {
    _lifecycle.dispose();
    super.dispose();
  }

  Future<void> _openAndroidSettings({bool permissions = false}) async {
    final method = permissions ? 'openCompanionPermissions' : 'openCompanionAssistantSettings';
    bool? opened;
    try {
      opened = await _app.invokeMethod<bool>(method);
    } on PlatformException {
      opened = false;
    }
    if (!mounted) return;
    setState(() {
      if (permissions) {
        _permissionsMissing = opened == false;
      } else {
        _settingsMissing = opened != true;
      }
    });
  }

  Future<void> _requestCalendar() async {
    if (_askingCalendar) return;
    setState(() => _askingCalendar = true);
    bool? granted;
    try {
      granted = await _app.invokeMethod<bool>('requestCompanionCalendar');
    } on PlatformException {
      granted = false;
    }
    if (!mounted) return;
    setState(() {
      _askingCalendar = false;
      // A cancelled dialog or an older native host can return null. Query actual access either way.
      _calendarDenied = granted == false;
      _status = _read();
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return SafeArea(
      top: false,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SheetTitleBar(l10n.companionSystemAssistant),
            FutureBuilder<Map<String, bool>?>(
              future: _status,
              builder: (context, snapshot) {
                final status = snapshot.data;
                return SheetGroup(
                  margin: const EdgeInsets.fromLTRB(SheetTitleBar.inset, 0, SheetTitleBar.inset, 12),
                  children: [
                    SettingsTile(
                      title: l10n.companionAssistantChoose,
                      subtitle: _settingsMissing
                          ? l10n.companionAssistantSettingsMissing
                          : status?['selected'] == true
                          ? l10n.companionAssistantSelected
                          : l10n.companionAssistantChooseHint,
                      onTap: _openAndroidSettings,
                    ),
                    if (status != null)
                      SettingsSwitchTile(
                        title: l10n.companionAssistantSharePage,
                        subtitle: l10n.companionAssistantSharePageHint,
                        value: status['sharePage'] == true,
                        onChanged: (value) async {
                          await _app.invokeMethod<void>('configureCompanionAssistantPage', value);
                          if (mounted) _refresh();
                        },
                      ),
                    if (status != null)
                      SettingsTile(
                        title: l10n.companionAssistantCalendarAccess,
                        subtitle: status['calendarAllowed'] == true
                            ? (_permissionsMissing
                                  ? l10n.companionAssistantPermissionsMissing
                                  : l10n.companionAssistantCalendarAllowed)
                            : l10n.companionAssistantCalendarHint,
                        onTap: _askingCalendar
                            ? null
                            : status['calendarAllowed'] == true
                            ? () => _openAndroidSettings(permissions: true)
                            : _requestCalendar,
                      ),
                    if (status?['calendarAllowed'] == false)
                      SettingsTile(
                        title: l10n.companionAssistantAppPermissions,
                        subtitle: _permissionsMissing
                            ? l10n.companionAssistantPermissionsMissing
                            : _calendarDenied
                            ? l10n.companionAssistantCalendarDenied
                            : null,
                        onTap: () => _openAndroidSettings(permissions: true),
                      ),
                  ],
                );
              },
            ),
          ],
        ),
      ),
    );
  }
}
