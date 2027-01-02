part of 'chat_list.dart';

/// A result can point into the middle of a folded turn. Resolve its key
/// before grouping the rows so the exact message can stay in the list.
String? _messageRowKey(List<ChatItem> items, String id) {
  for (final item in items) {
    switch (item) {
      case AssistantChatItem() when item.id == id || item.rowKey == id || '${item.seq}' == id:
        return item.key;
      case UserChatItem() when item.requestId == id || item.key == id || '${item.seq}' == id:
        return UserRow(item).key;
      case ToolChatItem() when item.callId == id || '${item.seq}' == id:
        return item.key;
      default:
        break;
    }
  }
  return null;
}

/// Host content hits carry the displayed excerpt, not a message id. Match
/// complete excerpts exactly so "Prompt 3" cannot land on "Prompt 30".
String? _searchRowKey(List<ChatItem> items, Iterable<SessionLogEvent> events, String snippet, int? before) {
  final whitespace = RegExp(r'\s+');
  final clippedStart = snippet.startsWith('…');
  final clippedEnd = snippet.endsWith('…');
  final needle = snippet.replaceAll(RegExp(r'^…|…$'), '').replaceAll(whitespace, ' ').trim();
  if (needle.isEmpty) return null;
  bool matches(String text) {
    final candidate = text.replaceAll(whitespace, ' ').trim();
    return switch ((clippedStart, clippedEnd)) {
      (true, true) => candidate.contains(needle),
      (true, false) => candidate.endsWith(needle),
      (false, true) => candidate.startsWith(needle),
      (false, false) => candidate == needle,
    };
  }

  // session/search separates blocks with whitespace and indexes inline tool
  // calls. Keep each step's parts together even when several say the same thing.
  final multipart = <int, List<Part>>{};
  for (final event in events) {
    if (before != null && event.seq >= before) break;
    if (event case UserMessageEvent(:final message) || AssistantMessageEvent(:final message)) {
      if (message.parts.length > 1 || message.parts.firstOrNull is ToolCallPart) {
        multipart[event.seq] = message.parts;
      }
    }
  }
  String? preview;
  for (final item in items.reversed) {
    final (seq, raw) = switch (item) {
      UserChatItem() => (item.seq, item.text),
      AssistantChatItem(streaming: false) => (item.seq, item.text),
      ToolChatItem() => (item.seq, ''),
      _ => (null, ''),
    };
    if (seq == null || (before != null && seq >= before)) continue;
    final parts = multipart[seq];
    if (item is ToolChatItem) {
      // A step with calls but no visible text has no message bubble. Its
      // first call anchors the indexed message, including a reasoning-only intro.
      if (parts == null ||
          parts.whereType<ToolCallPart>().firstOrNull?.id != item.callId ||
          parts.whereType<TextPart>().any((p) => p.text.trim().isNotEmpty)) {
        continue;
      }
    } else if (raw.isEmpty) {
      continue;
    }
    final key = item is UserChatItem ? UserRow(item).key : item.key;
    if (parts == null) {
      if (matches(raw)) return key;
    } else {
      final indexed = [
        for (final part in parts)
          if (part is TextPart) part.text else if (part is ToolCallPart) ...[part.name, part.arguments],
      ];
      if (matches(indexed.join(' '))) return key;
    }
    // The outline fallback can omit tool calls and app-only notes.
    final visible = item is UserChatItem ? withoutAppNotes(raw) : raw;
    if (preview == null && (parts != null || visible != raw) && matches(visible)) preview = key;
  }
  return preview;
}

/// 「跳到这一轮」 (a turn picked in 对话详情's trajectory) and the times a tap on
/// a message shows.
///
/// A landing puts the prompt's row just under the header, its turn reading
/// down from there, and lights it up ([LandingGlow]):
///
/// - Laid out already (on screen or just off it): the list glides there.
/// - Further: rows that were never laid out have estimated heights, so no
///   offset to them is exact. The list fades a little toward where it is going,
///   makes the prompt the first row after the center (where offsets are exact),
///   and fades back in, arriving from that side.
mixin _Landing on ConsumerState<ChatList>, TickerProvider, _Following<ChatList> {
  /// The message whose time line is open; one at a time.
  final _stamp = ValueNotifier<String?>(null);

  final _showPrevious = ValueNotifier<bool>(false);
  String? _promptInFlight;

  /// The prompt just landed on.
  final _glow = ValueNotifier<String?>(null);

  /// The list's opacity while a far landing swaps what it shows; it shifts by
  /// [_veilShift] at 0.
  late final _veil = AnimationController(vsync: this, value: 1);
  double _veilShift = 0;

  /// Counts landings: a newer one ends an older one's remaining steps.
  int _landings = 0;

  // The list's own.
  List<ChatRow> get _rows;
  Map<String, int> get _index;
  int get _split;
  GlobalKey get _beforeKey;

  /// Stops following the bottom: the landing moves the list.
  void _leaveBottom();

  /// Makes row [index] the first after the center.
  void _startAt(int index);

  void _disposeLanding() {
    _showPrevious.dispose();
    _stamp.dispose();
    _glow.dispose();
    _veil.dispose();
  }

  void _toggleStamp(String id) => _stamp.value = _stamp.value == id ? null : id;

  /// The list fading for a far landing.
  Widget _veiled(Widget list) => FadeTransition(
    opacity: _veil,
    child: AnimatedBuilder(
      animation: _veil,
      builder: (context, child) => Transform.translate(offset: Offset(0, (1 - _veil.value) * _veilShift), child: child),
      child: list,
    ),
  );

  /// The rows laid out now: their index in [_rows], their top in the viewport.
  Iterable<({int index, double top})> _laidOutRows() sync* {
    final viewport = _centerKey.currentContext?.findRenderObject()?.parent;
    if (viewport is! RenderViewport || !viewport.hasSize) return;
    final split = _split;
    for (final (key, forward) in [(_beforeKey, false), (_centerKey, true)]) {
      final sliver = key.currentContext?.findRenderObject();
      if (sliver is! RenderSliverMultiBoxAdaptor) continue;
      for (RenderBox? child = sliver.firstChild; child != null; child = sliver.childAfter(child)) {
        final slot = (child.parentData! as SliverMultiBoxAdaptorParentData).index;
        if (slot == null || !child.hasSize) continue;
        final index = forward ? split + slot : split - 1 - slot;
        if (index < 0 || index >= _rows.length) continue;
        yield (index: index, top: child.localToGlobal(Offset.zero, ancestor: viewport).dy);
      }
    }
  }

  @override
  void _applyMetrics(ScrollMetrics metrics) {
    super._applyMetrics(metrics);
    _updatePrevious();
  }

  @override
  void _applyScroll(ScrollNotification n, ScrollMetrics metrics) {
    super._applyScroll(n, metrics);
    if (n is ScrollEndNotification) _updatePrevious();
  }

  Future<void> _jumpToPrevious() async {
    final key = _previousPrompt();
    if (key != null) await _jumpToRow(key);
  }

  Future<void> _jumpToRow(String key) async {
    _userTookOver();
    _promptInFlight = key;
    await _landOn(key);
    if (!mounted || _promptInFlight != key) return;
    _promptInFlight = null;
    _showJump.value = !_atBottom();
    _updatePrevious();
  }

  late final _previousButton = ValueListenableBuilder<bool>(
    valueListenable: _showPrevious,
    builder: (context, visible, _) {
      if (!visible) return const SizedBox.shrink();
      return PetAvoid(
        active: true,
        child: Semantics(
          label: context.l10n.chatPreviousPrompt,
          button: true,
          excludeSemantics: true,
          onTap: _jumpToPrevious,
          child: GlassSurface(
            tier: GlassTier.chrome,
            circle: true,
            blur: false,
            onTap: _jumpToPrevious,
            child: const SizedBox.square(dimension: _JumpToBottom._size, child: Icon(AppIcons.keyUp, size: 22)),
          ),
        ),
      );
    },
  );

  // A prompt already fully on screen would not scroll up. Start just
  // above the header instead, or at the last target on rapid repeated taps.
  String? _previousPrompt() {
    final pending = _index[_promptInFlight];
    var index = (pending ?? 0) - 1;
    if (pending == null) {
      for (final row in _laidOutRows()) {
        if (row.top < widget.topInset - 1) {
          index = math.max(index, row.index);
        } else if (_rows[row.index] is UserRow && _atBottom()) {
          // No shortcut over a short reply whose prompt is already visible.
          return null;
        }
      }
    }
    for (; index >= 0; index--) {
      if (_rows[index] case UserRow(:final key)) return key;
    }
    return null;
  }

  void _updatePrevious() => _showPrevious.value = _previousPrompt() != null;

  void _cancelPromptJump() {
    if (_promptInFlight == null) return;
    _promptInFlight = null;
    _landings++;
    _veil.value = 1;
  }

  Future<void> _frame() {
    final done = Completer<void>();
    WidgetsBinding.instance.addPostFrameCallback((_) => done.complete());
    WidgetsBinding.instance.ensureVisualUpdate();
    return done.future;
  }

  Future<void> _landOn(String key) async {
    final index = _index[key];
    if (!mounted || index == null || !_scroll.hasClients) return;
    final landing = ++_landings;
    bool current() => mounted && landing == _landings && _scroll.hasClients;
    final glide = AppMotion.of(context, AppMotion.slow);
    final leave = AppMotion.of(context, AppMotion.quick);
    final arrive = AppMotion.of(context, AppMotion.standard);
    _leaveBottom();
    // The row's top (its gap above the bubble included) meets the header's
    // bottom edge.
    final top = widget.topInset;
    final position = _scroll.position;
    final laidOut = _laidOutRows().toList();
    if (laidOut.where((row) => row.index == index).firstOrNull case final row?) {
      // Taking over from a far landing: bring the list back in (this stops
      // that one's fade, and with it the rest of its steps).
      if (_veil.value < 1 || _veil.isAnimating) {
        _veilShift = 0;
        unawaited(_veil.animateTo(1, duration: arrive, curve: AppMotion.enter));
      }
      final to = (position.pixels + row.top - top).clamp(position.minScrollExtent, position.maxScrollExtent);
      if (glide == Duration.zero) {
        position.jumpTo(to);
      } else {
        await position.animateTo(to, duration: glide, curve: AppMotion.glide);
      }
      if (current()) _lightUp(key);
      return;
    }

    // Going up (to an earlier turn) the list leaves downward and the new place
    // comes down from above; going down, the other way.
    final up = laidOut.isEmpty || index < laidOut.map((row) => row.index).reduce(math.min);
    _veilShift = up ? 8 : -8;
    await _veil.animateTo(0, duration: leave, curve: AppMotion.exit);
    final at = _index[key];
    if (current() && at != null) {
      _startAt(at);
      await _frame();
      if (current()) {
        final p = _scroll.position;
        p.jumpTo((_anchorPixels - top).clamp(p.minScrollExtent, p.maxScrollExtent));
        await _frame();
        // The rows below were estimates until laid out: the end can be nearer.
        if (current() && p.pixels > p.maxScrollExtent) p.jumpTo(p.maxScrollExtent);
      }
    }
    // A newer landing has the veil now.
    if (!mounted || landing != _landings) return;
    _veilShift = up ? -12 : 12;
    _lightUp(key);
    await _veil.animateTo(1, duration: arrive, curve: AppMotion.enter);
  }

  void _lightUp(String key) {
    _glow.value = null;
    _glow.value = key;
  }
}

/// The line under a reply: when it was answered and by which model. None
/// while it is written.
String Function()? replyStampOf(AssistantChatItem item) {
  final time = item.time;
  if (time == null || item.streaming || item.text.trim().isEmpty) return null;
  final model = item.model;
  return () => [formatWhen(time), if (model != null && model.isNotEmpty) shortModelName(model)].join(' · ');
}
