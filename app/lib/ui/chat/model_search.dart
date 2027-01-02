part of 'model_sheet.dart';

class _ModelSearch extends StatefulWidget {
  const _ModelSearch({
    required this.groups,
    required this.selected,
    required this.hint,
    required this.onBack,
    required this.onPick,
  });

  final List<ProviderGroup> groups;
  final ModelInfo? selected;
  final String hint;
  final VoidCallback onBack;
  final ValueChanged<ModelInfo>? onPick;

  @override
  State<_ModelSearch> createState() => _ModelSearchState();
}

class _ModelSearchState extends State<_ModelSearch> {
  final _search = TextEditingController();
  bool _byModel = false;

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  // Search across channels without changing the channel being browsed. Keep
  // the catalog's actual ModelInfo instances for the same selection checks.
  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final query = _search.text.trim().toLowerCase();
    final terms = query.split(RegExp(r'\s+'));
    final onPick = widget.onPick;
    final matches = [
      for (final group in widget.groups)
        for (final model in group.models)
          if (query.isEmpty ||
              terms.every('${group.id} ${group.name} ${model.id} ${model.name}'.toLowerCase().contains))
            (group.name, model),
    ];
    // Group the full display names, never the abbreviated labels or route
    // IDs. Selecting a channel still picks its original catalog entry.
    final grouped = _byModel && widget.groups.length > 1;
    final byName = <String, List<(String, ModelInfo)>>{};
    if (grouped) {
      for (final match in matches) {
        final name = match.$2.name.trim();
        final label = name.isEmpty ? match.$2.id : name;
        (byName[label] ??= []).add(match);
      }
    }
    final names = byName.keys.toList()..sort(naturalCompare);

    Widget route((String, ModelInfo) entry) {
      final (channel, model) = entry;
      return Row(
        key: _cardKey(model),
        children: [
          Expanded(
            child: _ModelCard(
              name: grouped ? channel : shortModelName(model.name),
              description: grouped ? model.id : '$channel · ${model.id}',
              selected: identical(widget.selected, model),
              onTap: onPick == null ? null : () => onPick(model),
            ),
          ),
          if (onPick != null) _VisibilityButton(model),
        ],
      );
    }

    const inset = SheetTitleBar.inset;
    final field = Padding(
      padding: const EdgeInsets.symmetric(horizontal: inset),
      child: TextField(
        key: const ValueKey('model-search'),
        controller: _search,
        autofocus: true,
        autocorrect: false,
        textInputAction: TextInputAction.search,
        onChanged: (_) => setState(() {}),
        decoration: InputDecoration(
          hintText: widget.hint,
          prefixIcon: IconButton(icon: const Icon(AppIcons.back), tooltip: l10n.commonBack, onPressed: widget.onBack),
          suffixIcon: _search.text.isEmpty
              ? null
              : IconButton(
                  icon: const Icon(AppIcons.clear),
                  tooltip: l10n.commonClear,
                  onPressed: () => setState(_search.clear),
                ),
        ),
      ),
    );
    final results = CustomScrollView(
      key: ValueKey(query),
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      slivers: [
        if (widget.groups.length > 1)
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(inset, 12, inset, 0),
              child: SegmentedPill<bool>(
                segments: [
                  PillSegment(false, l10n.engineProviderBrowseByChannel),
                  PillSegment(true, l10n.engineProviderBrowseByModel),
                ],
                selected: grouped,
                onChanged: (value) {
                  FocusScope.of(context).unfocus();
                  setState(() => _byModel = value);
                },
              ),
            ),
          ),
        if (matches.isEmpty)
          SliverFillRemaining(hasScrollBody: false, child: Center(child: Text(l10n.engineProviderNoMatchingModels)))
        else
          SliverPadding(
            padding: const EdgeInsets.all(inset),
            sliver: SliverList.separated(
              key: ValueKey(grouped),
              itemCount: grouped ? names.length : matches.length,
              separatorBuilder: (_, _) => const SizedBox(height: ModelCardGrid.gap),
              itemBuilder: (context, index) {
                if (!grouped) return route(matches[index]);
                final name = names[index];
                final entries = byName[name]!;
                return ExpansionTile(
                  key: ValueKey(name),
                  tilePadding: EdgeInsets.zero,
                  title: Text(name),
                  subtitle: Text(
                    entries.map((entry) => entry.$1).toSet().join(' · '),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  onExpansionChanged: (_) => FocusScope.of(context).unfocus(),
                  children: [
                    Column(spacing: ModelCardGrid.gap, children: [for (final entry in entries) route(entry)]),
                  ],
                );
              },
            ),
          ),
      ],
    );
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SafeArea(
        top: false,
        child: LayoutBuilder(
          builder: (context, constraints) => Column(
            children: [
              // The keyboard can leave less room than the field's normal height in landscape.
              ConstrainedBox(constraints: constraints.loosen(), child: field),
              Expanded(child: results),
            ],
          ),
        ),
      ),
    );
  }
}

class _VisibilityButton extends ConsumerWidget {
  const _VisibilityButton(this.model);
  final ModelInfo model;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final provider = hiddenModelsProvider(model.provider);
    final hidden = ref.watch(provider.select((ids) => ids.contains(model.id)));
    return IconButton(
      tooltip: hidden ? context.l10n.engineProviderShowModel : context.l10n.engineProviderHideModel,
      icon: Icon(hidden ? AppIcons.hideSecret : AppIcons.preview),
      onPressed: () {
        final ids = ref.read(provider).toSet();
        if (!ids.remove(model.id)) ids.add(model.id);
        unawaited(ref.read(provider.notifier).save(ids.toList()));
      },
    );
  }
}
