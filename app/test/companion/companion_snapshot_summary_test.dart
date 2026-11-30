import 'package:dsh_app/companion/companion_notice_channel.dart';
import 'package:dsh_app/companion/companion_notice_decision.dart';
import 'package:dsh_app/companion/companion_shared_context.dart';
import 'package:flutter_test/flutter_test.dart';

SharedNotice _notice({required String app, required String pkg}) => SharedNotice(
  eventId: 'e-$pkg',
  pkg: pkg,
  appName: app,
  text: 'hello',
  summary: null,
  atMs: 1000,
  level: CompanionNoticeLevel.remember,
  action: CompanionNoticeAction.remember,
  personId: null,
);

void main() {
  test('empty feed summarizes as no notices and no screen', () {
    expect(
      snapshotLogSummary(notices: const [], screen: null, bytes: 123),
      '快照已写：无通知 · 屏幕：无屏幕 · 123 字节',
    );
  });

  test('lists notice apps and the screen entry with its scene', () {
    final screen = SharedScreen(
      text: 'hi',
      app: 'com.tencent.mm',
      windowTitle: null,
      captureMethod: 'tree',
      observedAtMs: 2000,
      scene: 'chatting',
      mood: 'calm',
      salience: 0.6,
    );
    expect(
      snapshotLogSummary(
        notices: [
          _notice(app: 'com.tencent.mm', pkg: 'com.tencent.mm'),
          _notice(app: 'com.tencent.mobileqq', pkg: 'com.tencent.mobileqq'),
        ],
        screen: screen,
        bytes: 456,
      ),
      '快照已写：2 条通知（微信、QQ）· 屏幕：微信（聊天）· 456 字节',
    );
  });

  test('a screen without a classification shows only the app', () {
    final screen = SharedScreen(
      text: 'hi',
      app: 'com.tencent.mm',
      windowTitle: null,
      captureMethod: 'tree',
      observedAtMs: 2000,
    );
    expect(
      snapshotLogSummary(notices: const [], screen: screen, bytes: 10),
      '快照已写：无通知 · 屏幕：微信 · 10 字节',
    );
  });
}
