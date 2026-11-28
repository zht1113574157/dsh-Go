import 'package:dsh_app/companion/companion_test_log.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late CompanionTestLog log;

  setUp(() {
    log = CompanionTestLog(clock: () => DateTime.utc(2026, 11, 29, 7));
    log.resetForTest();
  });

  test('records entries in order and caps at 200', () {
    for (var i = 0; i < 201; i++) {
      log.record(CompanionTestLogKind.triage, 'entry $i');
    }
    expect(log.entries, hasLength(200));
    expect(log.entries.first.message, 'entry 1');
    expect(log.entries.last.message, 'entry 200');
  });

  test('truncates a long detail to 200 runes', () {
    log.record(CompanionTestLogKind.triage, 'm', detail: 'x' * 250);
    final detail = log.entries.single.detail!;
    expect(detail.runes.length, 201); // 200 runes + the ellipsis.
    expect(detail.endsWith('…'), isTrue);
  });

  test('masks verification codes and passwords in the detail', () {
    log.record(
      CompanionTestLogKind.triage,
      'm',
      detail: '微信：您的验证码是 123456，请勿泄露',
    );
    expect(log.entries.single.detail, isNot(contains('123456')));
    expect(log.entries.single.detail, contains('[敏感内容已隐藏]'));
    log.record(
      CompanionTestLogKind.triage,
      'm',
      detail: '密码是 hunter2',
    );
    expect(log.entries.last.detail, isNot(contains('hunter2')));
  });

  test('drops entries while disabled', () {
    log.enabled = false;
    log.record(CompanionTestLogKind.host, 'should not appear');
    expect(log.entries, isEmpty);
    log.enabled = true;
    log.record(CompanionTestLogKind.host, 'appears');
    expect(log.entries, hasLength(1));
  });

  test('exportText lists every entry with kind and time', () {
    log.record(CompanionTestLogKind.route, 'route 已选：custom-a/model-a', detail: 'https://example.com/v1/chat/completions');
    log.record(CompanionTestLogKind.error, 'host 失败：notice_memory');
    final text = log.exportText();
    expect(text, contains('DSH Go 伙伴测试日志'));
    expect(text, contains('[route] route 已选：custom-a/model-a'));
    expect(text, contains('[错误] host 失败：notice_memory'));
    expect(text, contains('https://example.com/v1/chat/completions'));
  });

  test('clear empties the log', () {
    log.record(CompanionTestLogKind.host, 'one');
    log.clear();
    expect(log.entries, isEmpty);
  });
}
