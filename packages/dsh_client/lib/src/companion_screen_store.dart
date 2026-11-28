part of 'companion_memory_store.dart';

/// Screen observations as memories (option B). Only validated screen text
/// enters this port; screenshots are never stored. Verification codes,
/// passwords and OTPs are rejected, exactly like the notice port. Sensitive
/// topics are NOT rejected: the user explicitly chose screen content as a
/// memory source.
extension CompanionScreenStore on CompanionMemoryStore {
  MemoryRow? rememberScreen({
    required String eventId,
    required String packageName,
    required String appName,
    required String text,
    required String scene,
    required int observedAtMs,
    required int expectedControlRevision,
  }) {
    _noticeIdentity(eventId);
    _messageText(text);
    if (packageName.isEmpty ||
        packageName.length > 255 ||
        appName.trim().isEmpty ||
        appName.runes.length > 100 ||
        scene.trim().isEmpty ||
        scene.length > 32 ||
        text.runes.length > 4000 ||
        companionNoticeContainsSecret(text)) {
      throw const DshRemoteException('companion/screen-invalid', 'Invalid screen observation', {'status': 400});
    }
    return _transaction(() {
      final at = _checkedNow();
      if (archive['control_revision'] != expectedControlRevision) throw _conflict;
      if (observedAtMs < 0 || observedAtMs > at || at - observedAtMs >= _noticeLifetimeMs) return null;
      if (noticeSuppressed(eventId)) return null;
      final existing = _db.select('SELECT card_id FROM memory_screen_sources WHERE event_id=?', [eventId]);
      if (existing.isNotEmpty) return null;
      final id = _createId();
      final topic = _createId();
      _db.execute('INSERT INTO memory_topics(id) VALUES(?)', [topic]);
      _db.execute(
        '''
        INSERT INTO memory_cards(id,row_rev,kind,text,keywords,pinned,scope,eligible,status,manual,
          topic_id,source_at_ms,created_at_ms,updated_at_ms,expires_at_ms,cleanup_history_complete,
          collection,maintenance_row_rev)
        VALUES(?,1,'episode',?, ?,0,'real',1,'current',0,?,?,?,?,?,1,'recent',1)
      ''',
        [
          id,
          text,
          jsonEncode([text]),
          topic,
          observedAtMs,
          at,
          at,
          observedAtMs + _noticeLifetimeMs,
        ],
      );
      _db.execute(
        '''
        INSERT INTO memory_screen_sources(card_id,event_id,package_name,app_name,scene,observed_at_ms)
        VALUES(?,?,?,?,?,?)
      ''',
        [id, eventId, packageName, appName, scene, observedAtMs],
      );
      _bumpMemory();
      return _card(
        _db.select(
          'SELECT c.*,t.mode AS topic_mode FROM memory_cards c JOIN memory_topics t ON t.id=c.topic_id WHERE c.id=?',
          [id],
        ).single,
      );
    });
  }

  /// user_version 18: screen observations get their own source table.
  /// New table only, no rebuild of memory_cards, so a plain CREATE is enough.
  void _migrateScreen() {
    _transaction(() {
      _db.execute('''
        CREATE TABLE IF NOT EXISTS memory_screen_sources (
          card_id TEXT PRIMARY KEY REFERENCES memory_cards(id) ON DELETE CASCADE,
          event_id TEXT NOT NULL UNIQUE,
          package_name TEXT NOT NULL, app_name TEXT NOT NULL,
          scene TEXT NOT NULL, observed_at_ms INTEGER NOT NULL
        )
      ''');
      _db.execute('PRAGMA user_version = 18');
    });
  }
}
