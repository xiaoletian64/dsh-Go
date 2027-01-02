import 'package:flutter/widgets.dart';

/// Share the width preference inside one pane. The layout itself follows the
/// parent's constraints, including during sidebar animations and resizing.
class ChatColumn extends InheritedWidget {
  const ChatColumn({super.key, required this.followWindow, required super.child});

  final bool followWindow;

  static bool followsWindow(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<ChatColumn>()?.followWindow ?? false;

  @override
  bool updateShouldNotify(ChatColumn oldWidget) => oldWidget.followWindow != followWindow;
}
