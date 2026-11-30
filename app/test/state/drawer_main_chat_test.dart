// The drawer's pinned block: a pinned id leads the list, in pinned order,
// and an id with no session in the list is ignored.

import 'package:dsh_app/state/drawer_view_state.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_test/flutter_test.dart';

SessionSummary _row(String id) => SessionSummary(
  sessionId: id,
  updatedAt: DateTime.fromMillisecondsSinceEpoch(1793000000000),
  running: false,
  blank: false,
  agentAvailable: true,
);

List<DrawerBlock> _blocks(List<SessionSummary> sessions, List<String> pinnedIds) =>
    drawerBlocks(
      sessions: sessions,
      pinnedIds: pinnedIds,
      view: const DrawerView(),
      filter: DrawerFilter.all,
      pending: const {},
      unread: const {},
      createdAt: const {},
      now: DateTime(2026, 10, 30),
    );

List<String> _ids(List<DrawerBlock> blocks) => [
  for (final block in blocks)
    for (final session in block.items) session.sessionId,
];

void main() {
  test('a pinned id leads the drawer: PinnedBlock first, in pinned order', () {
    final blocks = _blocks([_row('own'), _row('main-chat')], ['main-chat']);
    expect(blocks.first, isA<PinnedBlock>());
    expect(
      (blocks.first as PinnedBlock).items.map((s) => s.sessionId).toList(),
      ['main-chat'],
    );
    // Every conversation shows exactly once.
    expect(_ids(blocks), ['main-chat', 'own']);
  });

  test('a pinned id with no session in the list is ignored', () {
    final blocks = _blocks([_row('own')], ['ghost']);
    expect(blocks.whereType<PinnedBlock>(), isEmpty);
    expect(_ids(blocks), ['own']);
  });
}
