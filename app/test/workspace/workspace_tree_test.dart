import 'package:dsh_app/state/workspace_tree.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_test/flutter_test.dart';

Workspace _workspace(String id, String path) => Workspace(workspaceId: id, path: path, title: id, sessionIds: const []);

void main() {
  test('the closest complete directory wins, regardless of registry order', () {
    final parents = registeredProjectParents([
      _workspace('grandchild', '/work/app/generated/docs/'),
      _workspace('similar', '/work/apple'),
      _workspace('relative', 'work/app'),
      _workspace('case', '/Work/app'),
      _workspace('app', '/work/app'),
      _workspace('duplicate', '/work/app/'),
      _workspace('root', '/'),
      _workspace('work', '/work/'),
    ]);
    expect(parents, {
      'grandchild': 'app',
      'similar': 'work',
      'case': 'root',
      'app': 'work',
      'duplicate': 'work',
      'work': 'root',
    });
  });

  test('Windows drive and network roots do not cross or match POSIX directories', () {
    expect(
      registeredProjectParents([
        _workspace('drive', 'D:/'),
        _workspace('child', r'd:\work\app'),
        _workspace('elsewhere', 'E:/work/app'),
        _workspace('network', r'\\Nas\Work\'),
        _workspace('peer', '//NAS/Work/docs'),
        _workspace('other', '//Nas/Work2/test'),
        _workspace('posix', '/'),
      ]),
      {'child': 'drive', 'peer': 'network'},
    );
  });

  test('sibling order is retained and unassigned rows stay separate when a tree is collapsed', () {
    final root = _workspace('root', '/work');
    final old = _workspace('old', '/work/old');
    final recent = _workspace('recent', '/work/recent');
    final groups = <Workspace?, List<String>>{
      recent: ['new'],
      old: ['old'],
      root: ['parent'],
      null: ['outside'],
    };
    final parents = registeredProjectParents([root, old, recent]);
    expect(visibleProjectRows(groups, const {}, const {}).map((r) => r.$1), [recent, old, root, null]);
    expect(visibleProjectRows(groups, parents, const {}).map((r) => (r.$1, r.$3)), [
      (root, 0),
      (recent, 1),
      (old, 1),
      (null, 0),
    ]);
    expect(visibleProjectRows(groups, parents, {'root'}).expand((r) => r.$2), ['parent', 'outside']);
  });
}
