// Read-only subset of deepseek-harness-intelligent-ui 0.2.20. Copy only
// display values into a native view. A partial tree can misrepresent the
// result, so leave the entire call in its ordinary row on any mismatch.
import 'dsh_ui_bind.dart' show measureDshUiJson;
import 'dsh_ui_model.dart' show DshUiLayout, DshUiNode, DshUiPlaceholder, DshUiProfile;

typedef _Node = Map<String, Object?>;

Map<String, Object?>? intelligentUiCard(Object? spec, {required bool compose}) {
  if (spec is! Map || !measureDshUiJson(spec, maxBytes: DshUiProfile.toolCard.bytes).ok) return null;
  try {
    final root = compose ? _composition(spec['blocks']) : _catalog(spec);
    return {'v': 2, if (spec['title'] case String title) 'title': title, ...root};
  } on FormatException {
    return null;
  }
}

/// A native style warning is harmless, but a missing child can hide the
/// actual outcome of a saved tool call.
bool completeIntelligentUiCard(DshUiNode node) => switch (node) {
  DshUiPlaceholder() => false,
  DshUiLayout(:final children) => node.truncation == null && children.every(completeIntelligentUiCard),
  _ => true,
};

Never _unsupported() => throw const FormatException();

_Node _text(String value) => {'type': 'text', 'text': value};

_Node _composition(Object? blocks) {
  if (blocks is! List || blocks.isEmpty) _unsupported();
  return {
    'type': 'stack',
    'children': [
      for (final block in blocks) ...[
        if (block case {'title': String title}) _text(title),
        switch (block) {
          {'type': 'markdown', 'text': String text} => _text(text),
          {'type': 'catalog'} => _catalog(block),
          _ => _unsupported(),
        },
      ],
    ],
  };
}

_Node _catalog(Map spec) {
  final parts = spec['components'];
  if (parts is! List || parts.length > DshUiProfile.toolCard.nodes) _unsupported();
  final byId = <String, Map>{};
  for (final part in parts) {
    if (part is! Map || part['id'] is! String || byId.containsKey(part['id'])) _unsupported();
    byId[part['id']] = part;
  }

  _Node visit(Object? id) {
    // Consume each node once. This also rejects cycles and repeated references.
    final part = byId.remove(id) ?? _unsupported();
    final props = part['props'] ?? const {};
    final children = part['children'] ?? const [];
    if (props is! Map || children is! List) _unsupported();
    final type = part['type'];
    if (type == 'Card' || type == 'Stack' || type == 'Grid') {
      return {
        'type': type == 'Grid' || props['direction'] == 'horizontal' ? 'row' : 'stack',
        if (props['columns'] case int n when type == 'Grid' && n >= 1 && n <= 6)
          'style': {'columns': List.filled(n, 1)},
        'children': [
          if (props['title'] case String title) _text(title),
          if (props['subtitle'] case String subtitle) _text(subtitle),
          ...children.map(visit),
          if (props['footer'] case String footer) _text(footer),
        ],
      };
    }
    if (children.isNotEmpty) _unsupported();
    return _leaf(type, props);
  }

  final root = visit(spec['root']);
  if (byId.isNotEmpty) _unsupported();
  return root;
}

bool _scalar(Object? value) => value is String || value is num || value is bool;

// This is a saved result. Native calculated metrics round to two decimals,
// which would turn small measurements into zero and round long integer IDs.
Object? _literal(Object? value) => value is num ? value.toString() : value;

_Node _leaf(Object? type, Map props) => switch ((type, props)) {
  ('Text' || 'Badge', {'text': String text}) => _text(text),
  ('Alert', {'text': String text}) => {
    'type': 'callout',
    if (props['tone'] case 'success' || 'warning' || 'error') 'tone': props['tone'],
    'text': [if (props['title'] case String title) title, text].join('\n'),
  },
  ('Divider', _) => {'type': 'divider'},
  ('Stat', {'label': String label, 'value': final value}) when _scalar(value) => {
    'type': 'metric',
    'label': label,
    'value': _literal(value),
    if (props['delta'] is String || props['hint'] is String)
      'caption': [props['delta'], props['hint']].whereType<String>().join(' · '),
  },
  ('Progress', {'value': num value}) => {
    'type': 'progress',
    'value': value,
    if (props['max'] case num max) 'max': max,
    if (props['label'] case String label) 'label': label,
  },
  ('List', {'items': List items}) when items.every((item) => item is String) => {
    'type': 'list',
    'items': [
      for (final (i, item) in items.indexed) {'title': props['ordered'] == true ? '${i + 1}. $item' : item},
    ],
  },
  ('Table', {'columns': List columns, 'rows': List rows})
      when columns.every((column) => column is String) &&
          rows.every((row) => row is List && row.length <= columns.length && row.every(_scalar)) =>
    {
      'type': 'table',
      'columns': columns,
      'rows': [for (final row in rows.cast<List>()) row.map(_literal).toList()],
    },
  _ => _unsupported(),
};
