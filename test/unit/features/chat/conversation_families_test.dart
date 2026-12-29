// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart' show ConversationKind;
import 'package:unboundchat/features/chat/domain/conversation_families.dart';
import 'package:unboundchat/features/chat/domain/conversation_list_item.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_list_ports.dart';

final _base = DateTime.utc(2026, 11, 18, 12);

ConversationListItem _item(
  int id, {
  int minutesAgo = 0,
  String title = '',
  ConversationListOrigin? origin,
  int? parent,
  bool unread = false,
  bool archived = false,
  ConversationListPendingMutation? pending,
  ConversationKind kind = ConversationKind.hermesRelay,
}) => ConversationListItem(
  localConversationId: id,
  kind: kind,
  title: title,
  engineLabel: 'Agent',
  activityAt: _base.subtract(Duration(minutes: minutesAgo)),
  createdAt: _base.subtract(Duration(minutes: minutesAgo)),
  preview: null,
  unread: unread,
  archived: archived,
  availability: ConversationListAvailability.available,
  origin: origin,
  pendingMutation: pending,
  parentConversationId: parent,
);

ConversationListItem _thread(
  int id,
  int parent, {
  int minutesAgo = 0,
  String title = '',
  bool unread = false,
  ConversationListPendingMutation? pending,
  ConversationListOrigin origin = ConversationListOrigin.cron,
}) => _item(
  id,
  minutesAgo: minutesAgo,
  title: title,
  origin: origin,
  parent: parent,
  unread: unread,
  pending: pending,
);

/// Parent 1 (old) with [count] cron threads 100.. newest first.
List<ConversationListItem> _family(int count, {String threadTitle = 'Brief'}) =>
    normalizeConversationList([
      _item(
        1,
        minutesAgo: 5000,
        title: 'Brief',
        origin: ConversationListOrigin.user,
      ),
      for (var i = 0; i < count; i++)
        _thread(100 + i, 1, minutesAgo: 10 + i * 60, title: threadTitle),
    ]);

List<int> _rowIds(List<ConversationListEntry> entries) => [
  for (final entry in entries)
    if (entry case ConversationListRow(:final item)) item.localConversationId,
];

ConversationFamilyRole _role(List<ConversationListEntry> entries, int id) =>
    entries
        .whereType<ConversationListRow>()
        .singleWhere((row) => row.item.localConversationId == id)
        .role;

void main() {
  test(
    'three agent threads titled like their parent form one family with date titles',
    () {
      final items = normalizeConversationList([
        _item(
          7,
          minutesAgo: 600,
          title: 'Morning brief',
          origin: ConversationListOrigin.user,
        ),
        _item(3, minutesAgo: 30, title: 'Shopping'),
        for (final (id, ago) in [(20, 60), (21, 1500), (22, 3000)])
          _thread(
            id,
            7,
            minutesAgo: ago,
            title: 'Morning brief',
            origin: ConversationListOrigin.agentThread,
          ),
      ]);
      final entries = shapeConversationFamilies(items);
      expect(_rowIds(entries), [3, 7, 20, 21, 22]);
      expect(entries.whereType<ConversationListEarlierThreads>(), isEmpty);
      expect(_role(entries, 7), const ConversationFamilyParent(threadCount: 3));
      for (final id in [20, 21, 22]) {
        expect(
          _role(entries, id),
          const ConversationFamilyThread(
            parentTitle: 'Morning brief',
            dateTitle: true,
          ),
        );
      }
      expect(_role(entries, 3), const ConversationFamilyNone());
    },
  );

  group('visibility', () {
    test('one thread sits under its parent without a toggle', () {
      final entries = shapeConversationFamilies(_family(1));
      expect(_rowIds(entries), [1, 100]);
      expect(entries.whereType<ConversationListEarlierThreads>(), isEmpty);
    });

    test('three threads show all three: one hidden thread is never folded', () {
      final entries = shapeConversationFamilies(_family(3));
      expect(_rowIds(entries), [1, 100, 101, 102]);
      expect(entries.whereType<ConversationListEarlierThreads>(), isEmpty);
    });

    test('thirty threads collapse to the two newest and one toggle', () {
      final entries = shapeConversationFamilies(_family(30));
      expect(_rowIds(entries), [1, 100, 101]);
      final toggle = entries.last as ConversationListEarlierThreads;
      expect(toggle.parent.localConversationId, 1);
      expect(toggle.hiddenCount, 28);
      expect(toggle.expanded, isFalse);
      expect(entries, hasLength(4));
    });

    test('an expanded family shows all thirty threads and a hide toggle', () {
      final entries = shapeConversationFamilies(
        _family(30),
        expandedParents: {1},
      );
      expect(_rowIds(entries), [1, for (var i = 0; i < 30; i++) 100 + i]);
      expect(entries, hasLength(32));
      // The toggle keeps its collapsed place; the earlier threads follow it.
      final toggle = entries[3] as ConversationListEarlierThreads;
      expect(toggle.expanded, isTrue);
      expect(toggle.hiddenCount, 28);
    });

    test('kept old threads stay above the toggle; it never moves', () {
      final items = [
        for (final item in _family(30))
          item.localConversationId == 120
              ? _thread(120, 1, minutesAgo: 10 + 20 * 60, unread: true)
              : item,
      ];
      final collapsed = shapeConversationFamilies(items);
      final expanded = shapeConversationFamilies(items, expandedParents: {1});
      int toggleAt(List<ConversationListEntry> e) =>
          e.indexWhere((x) => x is ConversationListEarlierThreads);
      expect(_rowIds(collapsed), [1, 100, 101, 120]);
      expect(toggleAt(expanded), toggleAt(collapsed));
      expect(_rowIds(expanded).sublist(0, 4), [1, 100, 101, 120]);
      expect(_rowIds(expanded), hasLength(31));
    });

    test('an old unread, pending, selected or busy thread stays visible', () {
      final items = _family(30).map((item) {
        return switch (item.localConversationId) {
          120 => _thread(120, 1, minutesAgo: 10 + 20 * 60, unread: true),
          125 => _thread(
            125,
            1,
            minutesAgo: 10 + 25 * 60,
            pending: ConversationListPendingMutation.rename,
          ),
          _ => item,
        };
      }).toList();
      final entries = shapeConversationFamilies(items, keepVisible: {110, 128});
      expect(_rowIds(entries), [1, 100, 101, 110, 120, 125, 128]);
      expect((entries.last as ConversationListEarlierThreads).hiddenCount, 24);
    });

    test('no row disappears: every chat is visible or counted in a toggle', () {
      final items = [
        ..._family(30),
        _item(2, minutesAgo: 1, title: 'Other'),
        _thread(300, 999, minutesAgo: 2),
      ];
      final entries = shapeConversationFamilies(items);
      final hidden = entries.whereType<ConversationListEarlierThreads>().fold(
        0,
        (sum, toggle) => sum + toggle.hiddenCount,
      );
      expect(_rowIds(entries).toSet(), hasLength(_rowIds(entries).length));
      expect(_rowIds(entries).length + hidden, items.length);
    });
  });

  group('order', () {
    test('a family sorts by its newest thread, then the parent id', () {
      final items = normalizeConversationList([
        _item(
          1,
          minutesAgo: 900,
          title: 'Brief',
          origin: ConversationListOrigin.user,
        ),
        _item(2, minutesAgo: 20, title: 'Newer than parent'),
        _item(3, minutesAgo: 5, title: 'Newest flat'),
        _thread(10, 1, minutesAgo: 10),
        _thread(11, 1, minutesAgo: 400),
      ]);
      expect(_rowIds(shapeConversationFamilies(items)), [3, 1, 10, 11, 2]);
    });

    test('equal family activity orders by the higher parent id first', () {
      final items = normalizeConversationList([
        _item(4, minutesAgo: 900, origin: ConversationListOrigin.user),
        _item(5, minutesAgo: 900, origin: ConversationListOrigin.user),
        _thread(40, 4, minutesAgo: 10),
        _thread(50, 5, minutesAgo: 10),
      ]);
      expect(_rowIds(shapeConversationFamilies(items)), [5, 50, 4, 40]);
    });

    test('rows outside a family keep their given order', () {
      final items = [
        _item(3, minutesAgo: 50),
        _item(1, minutesAgo: 1),
        _item(2, minutesAgo: 20),
      ];
      expect(_rowIds(shapeConversationFamilies(items)), [3, 1, 2]);
    });

    test('a family takes the place of its first listed member', () {
      final items = [
        _item(2, minutesAgo: 1, title: 'Flat'),
        _thread(10, 1, minutesAgo: 5),
        _item(3, minutesAgo: 7, title: 'Flat too'),
        _item(1, minutesAgo: 90, origin: ConversationListOrigin.user),
      ];
      expect(_rowIds(shapeConversationFamilies(items)), [2, 1, 10, 3]);
    });
  });

  group('flat rows', () {
    test('a user branch with a parent stays flat and unmarked', () {
      final entries = shapeConversationFamilies(
        normalizeConversationList([
          _item(
            1,
            minutesAgo: 90,
            title: 'Main',
            origin: ConversationListOrigin.user,
          ),
          _thread(9, 1, origin: ConversationListOrigin.user, title: 'Branch'),
          _thread(8, 1, origin: ConversationListOrigin.legacy, title: 'Linked'),
        ]),
      );
      expect(_rowIds(entries), [9, 8, 1]);
      expect(_role(entries, 9), const ConversationFamilyNone());
      expect(_role(entries, 8), const ConversationFamilyNone());
      expect(_role(entries, 1), const ConversationFamilyNone());
    });

    test(
      'a thread whose parent is not in the list is flat with the marker',
      () {
        final entries = shapeConversationFamilies([
          _thread(9, 77, minutesAgo: 1),
          _item(10, minutesAgo: 2, origin: ConversationListOrigin.agentThread),
        ]);
        expect(_role(entries, 9), const ConversationFamilyFlatThread());
        expect(_role(entries, 10), const ConversationFamilyFlatThread());
      },
    );

    test('an archived parent never heads a family', () {
      final entries = shapeConversationFamilies([
        _thread(9, 1, minutesAgo: 1),
        _item(
          1,
          minutesAgo: 5,
          archived: true,
          origin: ConversationListOrigin.user,
        ),
      ]);
      expect(_rowIds(entries), [9, 1]);
      expect(_role(entries, 9), const ConversationFamilyFlatThread());
      expect(_role(entries, 1), const ConversationFamilyNone());
    });

    test('a thread never heads a family of its own', () {
      final entries = shapeConversationFamilies([
        _item(1, minutesAgo: 9, origin: ConversationListOrigin.user),
        _thread(2, 1, minutesAgo: 5),
        _thread(3, 2, minutesAgo: 1),
      ]);
      expect(_role(entries, 2), isA<ConversationFamilyThread>());
      expect(_role(entries, 3), const ConversationFamilyFlatThread());
    });

    test('flat views mark agent threads and keep order', () {
      final items = _family(3)..insert(0, _item(2, title: 'Plain'));
      final entries = flatConversationEntries(items);
      expect(_rowIds(entries), [for (final i in items) i.localConversationId]);
      expect(_role(entries, 100), const ConversationFamilyFlatThread());
      expect(_role(entries, 1), const ConversationFamilyNone());
      expect(_role(entries, 2), const ConversationFamilyNone());
    });
  });

  group('date titles', () {
    ConversationFamilyThread thread(List<ConversationListEntry> e, int id) =>
        _role(e, id) as ConversationFamilyThread;

    test(
      'empty and parent-equal titles are dated; a distinct title is not',
      () {
        final entries = shapeConversationFamilies(
          [
            _item(
              1,
              minutesAgo: 90,
              title: ' Brief ',
              origin: ConversationListOrigin.user,
            ),
            _thread(10, 1, minutesAgo: 1, title: '  '),
            _thread(11, 1, minutesAgo: 2, title: 'Brief'),
            _thread(12, 1, minutesAgo: 3, title: 'Weekly numbers'),
            _thread(13, 1, minutesAgo: 4, title: 'brief'),
          ],
          expandedParents: {1},
        );
        expect(thread(entries, 10).dateTitle, isTrue);
        expect(thread(entries, 11).dateTitle, isTrue);
        expect(thread(entries, 12).dateTitle, isFalse);
        expect(thread(entries, 13).dateTitle, isFalse);
        expect(thread(entries, 12).parentTitle, ' Brief ');
      },
    );

    test('two sibling threads with the same title are both dated', () {
      final entries = shapeConversationFamilies([
        _item(
          1,
          minutesAgo: 90,
          title: 'Main',
          origin: ConversationListOrigin.user,
        ),
        _thread(10, 1, minutesAgo: 1, title: 'Daily report'),
        _thread(11, 1, minutesAgo: 2, title: ' Daily report'),
        _thread(12, 1, minutesAgo: 3, title: 'Something else'),
      ]);
      expect(thread(entries, 10).dateTitle, isTrue);
      expect(thread(entries, 11).dateTitle, isTrue);
      expect(thread(entries, 12).dateTitle, isFalse);
    });

    test('a sibling hidden behind the toggle still counts as a duplicate', () {
      final items = normalizeConversationList([
        _item(
          1,
          minutesAgo: 9000,
          title: 'Main',
          origin: ConversationListOrigin.user,
        ),
        _thread(10, 1, minutesAgo: 1, title: 'Report'),
        _thread(11, 1, minutesAgo: 2, title: 'Other'),
        _thread(12, 1, minutesAgo: 3, title: 'Third'),
        _thread(13, 1, minutesAgo: 4, title: 'Report'),
      ]);
      final entries = shapeConversationFamilies(items);
      expect(_rowIds(entries), [1, 10, 11]);
      expect(thread(entries, 10).dateTitle, isTrue);
      expect(thread(entries, 11).dateTitle, isFalse);
    });
  });
}
