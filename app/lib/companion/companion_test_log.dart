// Test-only event log for the personal-assistant rebuild (notification
// bridge, screen context, route, snapshot, memory). The companion subsystem
// was completely silent before this: the triage returned early without a key
// and nothing recorded it, so a dead bridge could only be guessed from a
// diagnostics bundle. This log records what happened, when, and why, so a
// test build can be diagnosed from its exported file alone.
//
// In-memory ring buffer, max 400 entries, local only, never uploaded.
// Text snippets are truncated to 200 runes and secret-like content
// (verification codes, passwords) is masked before it is stored.
// Enabled by the test-log toggle in PersonalAssistantSettings (default on);
// the settings sync this log's `enabled` flag when it loads or changes.
import 'dart:collection';

import 'package:flutter/foundation.dart';

enum CompanionTestLogKind {
  host,
  route,
  triage,
  light,
  memory,
  screen,
  connection,
  provider,
  error,
}

extension CompanionTestLogKindLabel on CompanionTestLogKind {
  String get label => switch (this) {
    CompanionTestLogKind.host => 'host',
    CompanionTestLogKind.route => 'route',
    CompanionTestLogKind.triage => '分流',
    CompanionTestLogKind.light => 'light',
    CompanionTestLogKind.memory => '记忆',
    CompanionTestLogKind.screen => '屏幕',
    CompanionTestLogKind.connection => '连接',
    CompanionTestLogKind.provider => '渠道',
    CompanionTestLogKind.error => '错误',
  };
}

class CompanionTestLogEntry {
  const CompanionTestLogEntry({
    required this.at,
    required this.kind,
    required this.message,
    this.detail,
  });

  final DateTime at;
  final CompanionTestLogKind kind;
  final String message;
  final String? detail;
}

class CompanionTestLog extends ChangeNotifier {
  CompanionTestLog({DateTime Function()? clock}) : _clock = clock ?? DateTime.now;

  static const maxEntries = 400;
  static const maxDetailRunes = 200;

  final DateTime Function() _clock;
  final Queue<CompanionTestLogEntry> _entries = Queue();

  /// Set by PersonalAssistantSettings.testLog (default on). When false,
  /// record() drops the entry silently.
  bool enabled = true;

  List<CompanionTestLogEntry> get entries => List.unmodifiable(_entries);

  void record(CompanionTestLogKind kind, String message, {String? detail}) {
    if (!enabled) return;
    if (_entries.length == maxEntries) _entries.removeFirst();
    _entries.addLast(
      CompanionTestLogEntry(
        at: _clock(),
        kind: kind,
        message: message,
        detail: detail == null ? null : _sanitize(detail),
      ),
    );
    notifyListeners();
  }

  void clear() {
    _entries.clear();
    notifyListeners();
  }

  /// Plain-text export: one line per entry, oldest first. The user saves
  /// this file from the test-log page and sends it for diagnosis.
  String exportText() {
    final buffer = StringBuffer();
    buffer.writeln('DSH Go 伙伴测试日志');
    buffer.writeln('导出时间：${DateTime.now().toIso8601String()}');
    buffer.writeln('条数：${_entries.length}');
    buffer.writeln();
    for (final entry in _entries) {
      final time = entry.at.toIso8601String();
      buffer.write('[$time] [${entry.kind.label}] ${entry.message}');
      if (entry.detail != null) buffer.write(' | ${entry.detail}');
      buffer.writeln();
    }
    return buffer.toString();
  }

  /// Resets the singleton to its fresh state (empty, enabled). Test-only.
  @visibleForTesting
  void resetForTest() {
    _entries.clear();
    enabled = true;
  }

  /// Mask secret-like content, then truncate to [maxDetailRunes] runes.
  /// Over-masking is safe for a diagnostic log; under-masking is not.
  static String _sanitize(String detail) {
    var text = detail.replaceAllMapped(
      RegExp(
        r'(验证码|校验码|校驗碼|动态码|動態碼|口令|密码|密碼|驗證碼|otp|passcode|password|verification code)[^，。；,、\n]{0,24}',
        caseSensitive: false,
      ),
      (_) => '[敏感内容已隐藏]',
    );
    final runes = text.runes.toList();
    if (runes.length > maxDetailRunes) {
      text = '${String.fromCharCodes(runes.take(maxDetailRunes))}…';
    }
    return text;
  }
}

/// Process-wide singleton, like PersonalAssistantSettings.instance.
final companionTestLog = CompanionTestLog();
