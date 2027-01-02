import 'l10n.dart';

/// A chat may contain several MCP servers with a tool called `open`.
String? phoneMcpLabel(String tool) =>
    tool.startsWith('mcp__phone__') ? phoneActionLabel(tool.substring('mcp__phone__'.length)) : null;

/// The phone action log also stores bare names.
String? phoneActionLabel(String name) => switch (name) {
  'screen' => appL10n.phoneToolScreen,
  'collect' => appL10n.phoneToolCollect,
  'tap' => appL10n.phoneToolTap,
  'type' => appL10n.phoneToolType,
  'scroll' => appL10n.phoneToolScroll,
  'key' => appL10n.phoneToolKey,
  'tap_xy' => appL10n.phoneToolTapCoordinates,
  'handoff' => appL10n.phoneToolHandoff,
  'open' => appL10n.systemActionsCanOpen,
  'apps' => appL10n.phoneToolListApps,
  'intent' => appL10n.phoneToolIntent,
  'notify' => appL10n.phoneToolNotify,
  'clipboard' => appL10n.phoneToolClipboard,
  _ => null,
};
