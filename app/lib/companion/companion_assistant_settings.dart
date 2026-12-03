// Personal-assistant toggles for the notification bridge and the screen
// context (spec §3.7). Persisted in SharedPreferences, default on, effective
// immediately: the host and the screen observer read this instance directly,
// and the host listens to it to start/stop the triage when the bridge flips.
import 'dart:io' show File;

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'companion_test_log.dart';

class PersonalAssistantSettings extends ChangeNotifier {
  PersonalAssistantSettings._();

  static final PersonalAssistantSettings instance = PersonalAssistantSettings._();

  static const String noticeBridgeKey = 'personal_assistant_notice_bridge';
  static const String screenContextKey = 'personal_assistant_screen_context';
  static const String screenMemoryKey = 'personal_assistant_screen_memory';
  static const String testLogKey = 'personal_assistant_test_log';

  SharedPreferences? _prefs;
  bool _loaded = false;
  bool _noticeBridge = true;
  bool _screenContext = true;
  bool _screenMemory = true;
  bool _testLog = true;

  bool get loaded => _loaded;

  /// Notification bodies go to every conversation and are kept as memory.
  /// Off: the host does not run, nothing is bridged (levels are kept).
  bool get noticeBridge => _noticeBridge;

  /// Screen text goes into every conversation's context snapshot.
  /// Off: sampling/classification/speaking are untouched, only the shared
  /// feed stops receiving screen text.
  bool get screenContext => _screenContext;

  /// Screen text is written to the memory store as a source.
  /// Off: the snapshot screen block is untouched (snapshot is "now",
  /// memory is "kept" — two different things).
  bool get screenMemory => _screenMemory;

  /// Companion test log (host / route / triage / light / memory / screen).
  /// Off: nothing is recorded. On in the test build by default.
  bool get testLog => _testLog;

  /// Loads the stored values (defaults are all true). Callers that need the
  /// real values before acting must await this first; until then the getters
  /// return the defaults, which are the shipped values for a fresh install.
  Future<void> ensureInitialized() async {
    if (_loaded) return;
    final prefs = _prefs ??= await SharedPreferences.getInstance();
    _noticeBridge = prefs.getBool(noticeBridgeKey) ?? true;
    _screenContext = prefs.getBool(screenContextKey) ?? true;
    _screenMemory = prefs.getBool(screenMemoryKey) ?? true;
    _testLog = prefs.getBool(testLogKey) ?? true;
    companionTestLog.enabled = _testLog;
    // (fork) The log outlives restarts now: attach it to its JSONL store so
    // the lines recorded before this restart (rotation reasons included)
    // are still there for the next diagnosis.
    try {
      final dir = await getApplicationSupportDirectory();
      await companionTestLog.attachStore(File('${dir.path}/companion-test-log.jsonl'));
    } catch (_) {
      // No writable store (embedders, tests): in-memory log still works.
    }
    _loaded = true;
    // The settings page shows defaults until this completes; notify so its
    // ListenableBuilder rebuilds with the stored values.
    notifyListeners();
  }

  /// Resets the singleton to its fresh-install state (all on, prefs not
  /// loaded). Test-only: the settings are a process-wide singleton, so
  /// widget tests must reset it between cases or the state leaks.
  @visibleForTesting
  void resetForTest() {
    _prefs = null;
    _loaded = false;
    _noticeBridge = true;
    _screenContext = true;
    _screenMemory = true;
    _testLog = true;
    companionTestLog.enabled = true;
  }

  Future<void> setNoticeBridge(bool value) => _set(noticeBridgeKey, value, (v) => _noticeBridge = v);

  Future<void> setScreenContext(bool value) => _set(screenContextKey, value, (v) => _screenContext = v);

  Future<void> setScreenMemory(bool value) => _set(screenMemoryKey, value, (v) => _screenMemory = v);

  Future<void> setTestLog(bool value) => _set(testLogKey, value, (v) {
    _testLog = v;
    companionTestLog.enabled = v;
  });

  Future<void> _set(String key, bool value, void Function(bool) apply) async {
    final prefs = _prefs ??= await SharedPreferences.getInstance();
    await prefs.setBool(key, value);
    apply(value);
    _loaded = true;
    notifyListeners();
  }
}
