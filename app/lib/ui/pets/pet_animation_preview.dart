import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../pets/pet_pack.dart';
import '../../pets/pet_state.dart';
import '../common/app_sheet.dart';
import '../common/sheet_title_bar.dart';
import '../theme/app_icons.dart';
import 'pet_sprite.dart';

Future<void> showPetAnimationPreview(BuildContext context, PetPack pack) => showAppSheet<void>(
  context,
  isScrollControlled: true,
  builder: (_) => _Preview(pack),
);

// A single drawing can serve several states in a small or converted pack.
// Keep its first label and include even the sheets with no automatic trigger.
List<(String, PetAnimation)> _actions(PetPack pack) {
  final labels = <String, String>{};
  void add(String label, Iterable<String> names) {
    for (final name in names) {
      labels[name] ??= label;
    }
  }

  for (final entry in pack.states.entries) {
    add(entry.key, entry.value);
    add(entry.key, pack.tiers[entry.key]?.map((t) => t.anim) ?? const []);
    add(entry.key, pack.bonus[entry.key]?.anims ?? const []);
    if (entry.key == 'idle') add('idle', pack.idlePool.map((a) => a.anim));
  }
  for (final entry in pack.reactions.entries) {
    add(entry.key == 'drag' ? 'drag' : 'reaction', entry.value);
  }
  if (pack.roamAnim case final name?) add('roam', [name]);
  add('other', pack.animations.keys);
  return [for (final entry in labels.entries) (entry.value, pack.animations[entry.key]!)];
}

String _label(L10n l, String action) => switch (action) {
  'idle' => l.botsIdle,
  'thinking' => l.botsThinking,
  'working' => l.botsWorking,
  'juggling' => l.botsPetMotionJuggling,
  'sweeping' => l.botsPetMotionSweeping,
  'notification' => l.botsPetMotionNotification,
  'attention' => l.botsPetMotionAttention,
  'error' => l.botsPetMotionError,
  'carrying' => l.botsPetMotionCarrying,
  'sleeping' => l.botsPetMotionSleeping,
  'waking' => l.botsPetMotionWaking,
  'roam' => l.botsPetMotionRoam,
  'docked' || 'dockedLeft' || 'dockedRight' => l.botsPetMotionDocked,
  'drag' => l.botsPetMotionDrag,
  'reaction' => l.botsPetMotionReaction,
  _ => l.commonOther,
};

class _Preview extends StatefulWidget {
  const _Preview(this.pack);
  final PetPack pack;

  @override
  State<_Preview> createState() => _PreviewState();
}

class _PreviewState extends State<_Preview> {
  late final _actionsList = _actions(widget.pack);
  PetAnimation? _playing;
  bool _failed = false;

  void _play(PetAnimation anim) => setState(() {
    _failed = false;
    // A fresh one-shot also lets tapping the same row restart it immediately.
    _playing = PetAnimation(
      name: anim.name,
      sheet: anim.sheet,
      frameWidth: anim.frameWidth,
      frameHeight: anim.frameHeight,
      cols: anim.cols,
      box: anim.box,
      frames: anim.frames,
      loop: false,
    );
  });

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final pack = widget.pack;
    return SafeArea(
      top: false,
      child: FractionallySizedBox(
        heightFactor: .8,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SheetTitleBar(l.botsPetMotionPreview),
            Expanded(
              child: _failed
                  ? Center(child: Text(l.botsPetMotionFailed))
                  : FittedBox(
                      child: PetSprite(
                        pack: pack,
                        anim: _playing ?? pack.animFor(PetStateName.idle),
                        scale: 1,
                        onLoadError: () => setState(() => _failed = true),
                        onEnd: _playing == null ? null : () => setState(() => _playing = null),
                      ),
                    ),
            ),
            Expanded(
              flex: 2,
              child: ListView.builder(
                itemCount: _actionsList.length,
                itemBuilder: (context, index) {
                  final (kind, anim) = _actionsList[index];
                  return ListTile(
                    title: Text(_label(l, kind)),
                    subtitle: Text(anim.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                    trailing: const Icon(AppIcons.play),
                    selected: !_failed && _playing?.name == anim.name,
                    onTap: () => _play(anim),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}
