import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// An IME change can lose modifier-up events, or report a modifier only
/// in the next key's metaState. Read it without altering global key state.
({bool ctrl, bool meta, bool alt, bool shift})? androidDraftModifiers(KeyEvent event) {
  if (defaultTargetPlatform != TargetPlatform.android || event is KeyUpEvent) return null;
  // ignore: deprecated_member_use
  final pressed = RawKeyboard.instance.keysPressed;
  if (!pressed.contains(event.logicalKey)) return null;
  return (
    ctrl: pressed.contains(LogicalKeyboardKey.controlLeft) || pressed.contains(LogicalKeyboardKey.controlRight),
    meta: pressed.contains(LogicalKeyboardKey.metaLeft) || pressed.contains(LogicalKeyboardKey.metaRight),
    alt: pressed.contains(LogicalKeyboardKey.altLeft) || pressed.contains(LogicalKeyboardKey.altRight),
    shift: pressed.contains(LogicalKeyboardKey.shiftLeft) || pressed.contains(LogicalKeyboardKey.shiftRight),
  );
}

/// Run the editor's selection action before an @ picker consumes the arrow.
bool extendAndroidDraftSelection(KeyEvent event) {
  final current = androidDraftModifiers(event);
  if (current == null) return false;
  final keyboard = HardwareKeyboard.instance;
  // A stale Ctrl or Alt would delete a word or the entire line.
  final stale = !current.ctrl && !current.alt && (keyboard.isControlPressed || keyboard.isAltPressed);
  // The IME can both add Shift without a key-down and drop it without
  // a key-up. Leave genuine word / line shortcuts to the editor.
  final shiftChanged = current.shift != keyboard.isShiftPressed && !current.ctrl && !current.alt && !current.meta;
  if (!stale && !shiftChanged) return false;
  final collapse = !current.shift;
  final intent = switch (event.logicalKey) {
    LogicalKeyboardKey.arrowLeft => ExtendSelectionByCharacterIntent(forward: false, collapseSelection: collapse),
    LogicalKeyboardKey.arrowRight => ExtendSelectionByCharacterIntent(forward: true, collapseSelection: collapse),
    LogicalKeyboardKey.arrowUp => ExtendSelectionVerticallyToAdjacentLineIntent(
      forward: false,
      collapseSelection: collapse,
    ),
    LogicalKeyboardKey.arrowDown => ExtendSelectionVerticallyToAdjacentLineIntent(
      forward: true,
      collapseSelection: collapse,
    ),
    LogicalKeyboardKey.backspace when stale => const DeleteCharacterIntent(forward: false),
    LogicalKeyboardKey.delete when stale => const DeleteCharacterIntent(forward: true),
    _ => null,
  };
  if (intent == null) return false;
  final context = FocusManager.instance.primaryFocus?.context;
  if (context == null) return false;
  Actions.maybeInvoke(context, intent);
  return true;
}
