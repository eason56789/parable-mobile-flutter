/// Unit tests for the `directoryPicker/list` ↔ `/api/fs/browse` translation.
///
/// These need no live server: they feed the REST JSON straight into the pure
/// mapper and read the result through `dsh_client`'s real parser, so a drift
/// in the wire shape fails here rather than in the picker UI.
library;

import 'package:dsh_client/dsh_client.dart';
import 'package:test/test.dart';

import 'package:parable_client/parable_client.dart';

void main() {
  group('directoryPicker/list translation', () {
    test('the REST response becomes a DirectoryLevel dsh_client can read', () {
      final level = DirectoryLevel.fromJson(
        ParableCarrier.directoryLevelFromBrowse({
          'current': '/home/u/proj',
          'entries': [
            {'path': '/home/u/proj/src', 'name': 'src', 'is_dir': true, 'size': 0},
            {'path': '/home/u/proj/README.md', 'name': 'README.md', 'is_dir': false, 'size': 12},
          ],
        }),
      );
      expect(level.path, '/home/u/proj');
      expect(level.home, '/home/u/proj');
      expect([for (final c in level.crumbs) c.path], ['/home/u/proj']);
      expect([for (final e in level.entries) e.path], ['/home/u/proj/src']);
      expect(level.entries.single.name, 'src');
      expect(level.truncated, isFalse);
    });

    test('the roots shortcuts become ordinary directory entries, home is kept', () {
      final level = DirectoryLevel.fromJson(
        ParableCarrier.directoryLevelFromBrowse(
          {
            'current': '/home/u',
            'entries': [
              {'path': '/home/u/Downloads', 'name': 'Downloads', 'is_dir': true, 'size': 0},
            ],
          },
          home: '/home/u',
          shortcuts: [
            {'path': 'C:/', 'name': 'C:', 'is_dir': true, 'size': 0},
            {'path': '/home/u', 'name': 'home', 'is_dir': true, 'size': 0},
          ],
        ),
      );
      expect(level.home, '/home/u');
      // The home shortcut duplicates the current folder and is de-duplicated.
      expect([for (final e in level.entries) e.path], ['C:/', '/home/u/Downloads']);
    });

    test('a missing entries list is an empty level, not an exception', () {
      final level = DirectoryLevel.fromJson(
        ParableCarrier.directoryLevelFromBrowse({'current': '/'}),
      );
      expect(level.entries, isEmpty);
    });
  });
}
