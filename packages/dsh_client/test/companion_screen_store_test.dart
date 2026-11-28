import 'dart:io';

import 'package:dsh_client/companion.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

String _identity(int value) => value.toRadixString(16).padLeft(64, '0');

void main() {
  const hour = 3600000, day = 24 * hour;
  late Directory directory;
  late Database db;
  late CompanionMemoryStore store;
  var now = 1800000000000;
  void open() {
    db = sqlite3.open('${directory.path}/memory.sqlite');
    store = CompanionMemoryStore(db, nowMilliseconds: () => now);
  }

  void reopen() {
    store.close();
    open();
  }

  MemoryRow? rememberScreen(
    int event, {
    int? at,
    int? control,
    String scene = 'home',
    String text = 'Weather app showing rain tomorrow.',
  }) =>
      store.rememberScreen(
        eventId: _identity(event),
        packageName: 'example.weather',
        appName: 'Weather',
        text: text,
        scene: scene,
        observedAtMs: at ?? now,
        expectedControlRevision: control ?? store.archive['control_revision']! as int,
      );

  setUp(() {
    directory = Directory.systemTemp.createTempSync('companion-screen-');
    now = 1800000000000;
    open();
  });
  tearDown(() {
    store.close();
    directory.deleteSync(recursive: true);
  });

  test('rememberScreen stores the screen text with its scene', () {
    final card = rememberScreen(1, scene: 'home', text: 'Weather app showing rain tomorrow.')!;
    expect(card['text'], 'Weather app showing rain tomorrow.');
    expect(card['collection'], 'recent');
    final row = db.select('SELECT * FROM memory_screen_sources').single;
    expect(row['event_id'], _identity(1));
    expect(row['package_name'], 'example.weather');
    expect(row['app_name'], 'Weather');
    expect(row['scene'], 'home');
    expect(row['observed_at_ms'], now);
    reopen();
    expect(db.select('SELECT * FROM memory_screen_sources'), hasLength(1));
  });

  test('rememberScreen rejects an empty scene and a scene over 32 characters', () {
    expect(
      () => rememberScreen(1, scene: ''),
      throwsA(isA<DshRemoteException>().having((e) => e.code, 'code', 'companion/screen-invalid')),
    );
    expect(
      () => rememberScreen(2, scene: 'x' * 33),
      throwsA(isA<DshRemoteException>().having((e) => e.code, 'code', 'companion/screen-invalid')),
    );
    expect(db.select('SELECT * FROM memory_screen_sources'), isEmpty);
  });

  test('rememberScreen rejects text with a secret and text over 4000 runes', () {
    expect(
      () => rememberScreen(1, text: '您的密码是 hunter2，请勿泄露'),
      throwsA(isA<DshRemoteException>().having((e) => e.code, 'code', 'companion/screen-invalid')),
    );
    expect(
      () => rememberScreen(2, text: 'x' * 4001),
      throwsA(isA<DshRemoteException>().having((e) => e.code, 'code', 'companion/screen-invalid')),
    );
    expect(db.select('SELECT * FROM memory_screen_sources'), isEmpty);
  });

  test('rememberScreen dedups by event id and drops observations older than seven days', () {
    expect(rememberScreen(1), isNotNull);
    expect(rememberScreen(1, text: 'A different screen.'), isNull);
    expect(rememberScreen(2, at: now - 7 * day), isNull);
    expect(rememberScreen(3, at: now + 1), isNull);
    expect(db.select('SELECT * FROM memory_screen_sources'), hasLength(1));
  });
}
