// Test-only event log for the personal-assistant rebuild (notification
// bridge, screen context, route, snapshot, memory). The companion subsystem
// was completely silent before this: the triage returned early without a key
// and nothing recorded it, so a dead bridge could only be guessed from a
// diagnostics bundle. This log records what happened, when, and why, so a
// test build can be diagnosed from its exported file alone.
//
// Ring buffer of the last [maxEntries] entries, mirrored to a local JSONL
// file (see attachStore) so a restart keeps the log: the rotation reasons
// survive, because an in-memory-only log lost exactly the lines recorded
// before the restart. Local only, never uploaded.
// Text snippets are truncated to 200 runes and secret-like content
// (verification codes, passwords) is masked before it is stored.
// Enabled by the test-log toggle in PersonalAssistantSettings (default on);
// the settings sync this log's `enabled` flag when it loads or changes.
import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io' show File, FileMode;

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
  /// (fork) Machine-facing diagnostics: AI consumes the exported log, so
  /// keep more context per line than a human-comfortable 200 would.
  static const maxDetailRunes = 400;

  /// A persisted file past this many lines is rewritten down to
  /// [maxFileLines] on attach, so the store cannot grow without bound.
  static const maxFileLines = 4000;

  final DateTime Function() _clock;
  final Queue<CompanionTestLogEntry> _entries = Queue();

  /// (fork) Persistent mirror of the entries. null until attachStore: tests
  /// and other embedders stay in-memory-only with no file dependency.
  File? _store;

  /// Bumped on clear/attach so a queued async write from an older generation
  /// lands in a store that no longer belongs to this log.
  int _generation = 0;

  /// Serialized appends, fire-and-forget, kept in order.
  Future<void>? _appendChain;

  /// Set by PersonalAssistantSettings.testLog (default on). When false,
  /// record() drops the entry silently.
  bool enabled = true;

  List<CompanionTestLogEntry> get entries => List.unmodifiable(_entries);

  void record(CompanionTestLogKind kind, String message, {String? detail}) {
    if (!enabled) return;
    if (_entries.length == maxEntries) _entries.removeFirst();
    final entry = CompanionTestLogEntry(
      at: _clock(),
      kind: kind,
      message: message,
      detail: detail == null ? null : _sanitize(detail),
    );
    _entries.addLast(entry);
    _persist(entry);
    notifyListeners();
  }

  /// (fork) Points the log at its persistent store and loads the persisted
  /// tail into memory, so the test-log page and exports see pre-restart
  /// lines. A line a future format cannot parse is skipped, not fatal.
  Future<void> attachStore(File file) async {
    _store = file;
    final generation = ++_generation;
    try {
      if (await file.exists()) {
        final lines = await file.readAsLines();
        if (lines.length > maxFileLines) {
          final kept = lines.sublist(lines.length - 2000);
          await file.writeAsString(kept.join('\n') + '\n');
        }
        final persisted = <CompanionTestLogEntry>[];
        for (final line in lines.reversed) {
          if (line.isEmpty) continue;
          try {
            final map = jsonDecode(line) as Map<String, Object?>;
            var kind = CompanionTestLogKind.host;
            for (final k in CompanionTestLogKind.values) {
              if (k.name == map['k']) {
                kind = k;
                break;
              }
            }
            persisted.add(CompanionTestLogEntry(
              at: DateTime.parse(map['t'] as String),
              kind: kind,
              message: map['m'] as String,
              detail: map['d'] as String?,
            ));
          } catch (_) {
            // A corrupt or future-format line: skipped, the rest still loads.
          }
          if (persisted.length == maxEntries) break;
        }
        _entries.addAll(persisted.reversed);
      }
    } catch (_) {
      // Unreadable store: the in-memory log starts fresh, new lines still
      // append; a broken store never takes the app down with it.
    }
    if (generation != _generation) return; // superseded by clear()
    notifyListeners();
  }

  void _persist(CompanionTestLogEntry entry) {
    final file = _store;
    if (file == null) return;
    final generation = _generation;
    final line = jsonEncode({
      't': entry.at.toIso8601String(),
      'k': entry.kind.name,
      'm': entry.message,
      if (entry.detail != null) 'd': entry.detail,
    });
    _appendChain = (_appendChain ?? Future<void>.value()).then((_) async {
      if (generation != _generation) return;
      try {
        await file.writeAsString('$line\n', mode: FileMode.append);
      } catch (_) {
        // A dropped line is acceptable; the log must never block the app.
      }
    });
  }

  void clear() {
    _entries.clear();
    _generation++;
    _appendChain = null;
    final file = _store;
    if (file != null) {
      unawaited(file.delete().catchError((Object _) {}));
    }
    notifyListeners();
  }

  /// Plain-text export: one line per entry, oldest first. The user saves
  /// this file from the test-log page and sends it for diagnosis.
  String exportText() {
    final buffer = StringBuffer();
    buffer.writeln('DSH Go 伙伴测试日志');
    buffer.writeln('导出时间：${DateTime.now().toIso8601String()}');
    buffer.writeln('条数：${_entries.length}');
    buffer.writeln('持久化：${_store == null ? '关闭（仅内存，重启即丢）' : '开启（JSONL 跨启动）'}');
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
    _store = null;
    _generation++;
    _appendChain = null;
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
