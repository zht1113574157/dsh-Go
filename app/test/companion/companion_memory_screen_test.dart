// Real SQLite owner and real memory page with screen memories: grouping,
// title-only rows, the screen filter, and the full-text detail view.
import 'dart:io';

import 'package:dsh_app/companion/companion_local.dart';
import 'package:dsh_app/companion/companion_memory.dart';
import 'package:dsh_app/companion/companion_shared_context.dart';
import 'package:dsh_app/l10n/gen/app_localizations.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/ui/companion/companion_memory_page.dart';
import 'package:dsh_app/ui/theme/app_theme.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/sqlite3.dart';

const _channel = MethodChannel('dsh/companion_widget');

class _Phone {
  _Phone() {
    store = CompanionMemoryStore(db, nowMilliseconds: () => now);
    owner = CompanionMemoryOwner(
      store,
      CompanionLocal.at(Directory('/unused-companion-screen-test')),
      nowMilliseconds: () => now,
    );
    addTearDown(owner.dispose);
  }

  final db = sqlite3.openInMemory();
  int now = DateTime.utc(2026, 11, 21, 1).millisecondsSinceEpoch;
  late final CompanionMemoryStore store;
  late final CompanionMemoryOwner owner;

  void screen(String text, {String pkg = 'com.tencent.mm', String scene = 'chatting', int? atMs}) {
    final row = store.rememberScreen(
      eventId: screenEventId(pkg, text),
      packageName: pkg,
      appName: pkg,
      text: text,
      scene: scene,
      observedAtMs: atMs ?? now,
      expectedControlRevision: store.archive['control_revision'] as int,
    );
    expect(row, isNotNull, reason: 'screen memory must be stored');
  }

  void manual(String text) {
    store.saveManual(
      const CompanionMemory(id: '11111111-1111-4111-8111-111111111111', text: text),
      expectedRowRev: null,
      currentValueChange: true,
      realityKnown: true,
    );
  }

  Widget app() => ProviderScope(
    overrides: [activeConnectionProvider.overrideWithValue(const AsyncData<HostConnection?>(null))],
    child: MaterialApp(
      theme: buildDarkTheme(),
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      locale: const Locale('zh'),
      home: CompanionMemoryPage(memory: owner),
    ),
  );
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      _channel,
      (_) async => true,
    );
  });
  tearDown(
    () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(_channel, null),
  );

  testWidgets('screen memories group by app and day, show title only with a screen badge', (tester) async {
    final phone = _Phone();
    // Today, in the store's clock: the group opens by default.
    phone.now = DateTime.now().millisecondsSinceEpoch;
    const first = '张三：晚上吃什么\n李四：火锅吧\n王五：也行';
    const second = '张三：那就七点见\n李四：好';
    phone.screen(first);
    phone.screen(second);
    phone.manual('我的咖啡甜度是无糖');
    await tester.pumpWidget(phone.app());
    await tester.pumpAndSettle();
    // One group for the two WeChat rows, open by default because it is today.
    expect(find.text('微信 · 今天'), findsOneWidget);
    expect(find.text('屏幕'), findsNWidgets(2));
    // Titles only: the first lines show, the full dumps do not.
    expect(find.text('张三：晚上吃什么'), findsOneWidget);
    expect(find.text('张三：那就七点见'), findsOneWidget);
    expect(find.text(first), findsNothing);
    expect(find.text(second), findsNothing);
    // A hand-written memory still shows in full.
    expect(find.text('我的咖啡甜度是无糖'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('tapping a screen title opens the full text', (tester) async {
    final phone = _Phone();
    phone.now = DateTime.now().millisecondsSinceEpoch;
    const text = '张三：晚上吃什么\n李四：火锅吧\n王五：也行';
    phone.screen(text);
    await tester.pumpWidget(phone.app());
    await tester.pumpAndSettle();
    expect(find.text(text), findsNothing);
    await tester.tap(find.text('张三：晚上吃什么'));
    await tester.pumpAndSettle();
    expect(find.text(text), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('the screen filter hides and isolates screen memories', (tester) async {
    final phone = _Phone();
    phone.now = DateTime.now().millisecondsSinceEpoch;
    phone.screen('张三：晚上吃什么\n李四：火锅吧');
    phone.manual('我的咖啡甜度是无糖');
    await tester.pumpWidget(phone.app());
    await tester.pumpAndSettle();
    expect(find.text('只看屏幕记忆'), findsOneWidget);
    expect(find.text('隐藏屏幕记忆'), findsOneWidget);
    await tester.tap(find.text('隐藏屏幕记忆'));
    await tester.pumpAndSettle();
    expect(find.text('张三：晚上吃什么'), findsNothing);
    expect(find.text('我的咖啡甜度是无糖'), findsOneWidget);
    await tester.tap(find.text('只看屏幕记忆'));
    await tester.pumpAndSettle();
    expect(find.text('张三：晚上吃什么'), findsOneWidget);
    expect(find.text('我的咖啡甜度是无糖'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });
}
