// App-level host for notification triage (spec §3.1). Owns the
// CompanionNoticeTriage and its CompanionNoticeModel; lives as long as the
// app process, independent of any companion visit or chat session.
// It also owns the single screen observer (§4), started by the screen
// toggles, so screen sampling runs without the always-on companion.
//
// The host is created in `companionAgentProvider` (companion_agent_state.dart)
// and retained by that provider's onDispose closure. It starts the triage
// when the notice-bridge toggle is on, writes judged notifications to the
// shared feed (and to memory for remember), hands say decisions to a live
// visit for presentation, and flushes the shared feed to
// `context-snapshot.json` (debounced).
//
// NOTE on startup coverage: the host starts when `companionAgentProvider` is
// first read (companion room page, always-on service). If neither ever runs,
// the host never starts. TeleAgent must confirm at build/phone-test time that
// the provider is read at app startup, or move `host.start()` to the app's
// startup sequence.
import 'dart:async';
import 'dart:convert';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../state/android_features.dart';
import '../state/companion_agent_state.dart'; // NB: companion_agent_state.dart imports this file; the cycle is lazy-only (provider factories + method bodies), no top-level init crosses it.
import 'companion_test_log.dart';
import '../state/models_state.dart' show modelSelectionScopeProvider, pendingModelProvider;
import '../state/providers_state.dart';
import '../state/connection_state.dart';
import '../state/settings_state.dart';
import '../usage/usage_stats.dart';
import 'companion_agent.dart';
import 'companion_assistant_settings.dart';
import 'companion_context.dart';
import 'companion_float.dart';
import 'companion_memory.dart';
import 'companion_notice_channel.dart';
import 'companion_notice_decision.dart';
import 'companion_notice_model.dart';
import 'companion_notice_rate.dart';
import 'companion_notice_route.dart';
import 'companion_notice_triage.dart';
import 'companion_residency.dart';
import 'companion_screen_observer.dart';
import 'companion_shared_context.dart';
import 'companion_state.dart';

class CompanionNoticeHost extends ChangeNotifier {
  CompanionNoticeHost({required this.ref, required this.channel, required this.agent});

  final Ref ref;
  final CompanionNotices channel;

  /// The companion agent, only used to route say decisions to a live visit
  /// (`deliverNoticeDecision`). Passed in (not read from a provider) so this
  /// file does not import companion_agent_state.dart.
  final CompanionAgent agent;

  CompanionMemoryOwner? _owner;
  String? _rootPath;
  CompanionNoticeTriage? _triage;
  // Screen observer (§4): App-level, owned by the host, not the resident
  // owner. One instance, shared with the companion page's screen sheet via
  // companionScreenObserverProvider; the host only starts/stops it.
  CompanionScreenObserver? _screen;
  ProviderSubscription<Object>? _screenRoute;
  ProviderSubscription<bool>? _powerSub;
  // Route-input watch (P5): the provider list, the pending model pick,
  // and the companion sessions (whose stored model follows the room's
  // current selection) can all change after startup.
  ProviderSubscription<AsyncValue<ProvidersSnapshot?>>? _routeProvidersSub;
  ProviderSubscription<ModelSelection?>? _routeModelSub;
  ProviderSubscription<Map<String, CompanionBinding>>? _routeSessionsSub;
  ProviderSubscription<AsyncValue<HostConnection?>>? _connectionSub;
  StreamSubscription<int>? _feedSub;
  Timer? _snapshotTimer;
  Future<void> _toggleChain = Future.value();
  bool _started = false;
  bool _closed = false;
  String? _failure;
  // Last snapshot outcome line logged; identical flushes are not logged twice.
  String? _lastSnapshotLog;

  /// Last failure code, for the agent/debugging. Null when healthy.
  String? get failure => _failure;

  // Screen-memory throttle (§4.2): same app + scene within 30 minutes, or
  // ~80% similar text from the same app, is not written twice.
  static const int _screenMemoryThrottleMs = 1800000;
  static const double _screenMemorySimilarityThreshold = 0.8;
  String? _lastScreenApp;
  String? _lastScreenScene;
  int _lastScreenAtMs = 0;
  String _lastScreenText = '';

  void _fail(String code) {
    if (_failure == code) return;
    _failure = code;
    companionTestLog.record(CompanionTestLogKind.error, 'host 失败：$code');
    notifyListeners();
  }

  Future<void> start() async {
    if (_started || _closed) return;
    _started = true;
    await PersonalAssistantSettings.instance.ensureInitialized();
    if (_closed) return;
    // Notifications only exist on Android (NotificationListenerService).
    if (ref.read(operatingSystemProvider) != 'android') return;
    companionTestLog.record(CompanionTestLogKind.host, 'host 启动');
    _feedSub = SharedContextFeed.instance.revisions.listen(_onFeedRevision);
    PersonalAssistantSettings.instance.addListener(_onSettingsChanged);
    // Load the memory owner up front, independent of the bridge toggle:
    // screen memory needs it even when the bridge is off (§3.1).
    await _ensureOwner();
    // Publish the route up front so the light client uses the custom
    // provider even when the bridge is off, and re-resolve it when the
    // provider list or the selected model changes.
    await _resolveAndPublishRoute();
    _watchRouteInputs();
    _watchConnection();
    await _applyBridgeToggle();
    _applyScreenToggle();
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    companionTestLog.record(CompanionTestLogKind.host, 'host 停止');
    _snapshotTimer?.cancel();
    _snapshotTimer = null;
    await _feedSub?.cancel();
    _feedSub = null;
    PersonalAssistantSettings.instance.removeListener(_onSettingsChanged);
    _unwatchRouteInputs();
    _unwatchConnection();
    await _stopTriage();
    _stopScreen();
    _owner = null;
  }

  void _onSettingsChanged() {
    if (_closed) return;
    unawaited(_applyBridgeToggle());
    _applyScreenToggle();
  }

  /// Starts the screen observer when either screen toggle is on, stops it
  /// when both are off. Idempotent: start/stop guard themselves. The
  /// observer's native registration makes `resident_active` true, so no
  /// native change is needed; the resident owner no longer owns an observer.
  void _applyScreenToggle() {
    if (_closed) return;
    final settings = PersonalAssistantSettings.instance;
    if (settings.screenContext || settings.screenMemory) {
      _screen ??= ref.read(companionScreenObserverProvider);
      _screenRoute ??= ref.listen(modelSelectionScopeProvider, (_, _) => agent.modelRouteChanged());
      _powerSub ??= ref.listen(
        companionResidencyProvider.select((s) => s.reducedPower),
        (_, value) => _screen?.setReducedPower(value),
      );
      _screen!.setReducedPower(ref.read(companionResidencyProvider).reducedPower);
      _screen!.start();
    } else {
      _stopScreen();
    }
  }

  void _stopScreen() {
    _screen?.stop();
    _screenRoute?.close();
    _screenRoute = null;
    _powerSub?.close();
    _powerSub = null;
  }

  /// Serializes bridge on/off flips so a slow start cannot overlap a stop.
  Future<void> _applyBridgeToggle() {
    _toggleChain = _toggleChain.then((_) => _applyBridgeToggleNow());
    return _toggleChain;
  }

  Future<void> _applyBridgeToggleNow() async {
    if (_closed) return;
    if (PersonalAssistantSettings.instance.noticeBridge) {
      if (_triage == null) await _startTriage();
    } else {
      await _stopTriage();
    }
  }

  /// Loads the shared memory owner independently of the notice bridge
  /// (§3.1). Screen memory needs the owner even when the bridge is off, so
  /// this must not live inside `_startTriage`. Returns null when closed or
  /// when the owner cannot be opened (a retry happens on the next call).
  Future<CompanionMemoryOwner?> _ensureOwner() async {
    if (_closed) return null;
    try {
      final rootPath = _rootPath ??= (await ref.read(companionFloatStoreProvider)()).root.absolute.path;
      if (_closed) return null;
      // Same owner instance as any visit: the provider is keyed by the
      // absolute root path, and the visit's readMemory() uses exactly this
      // key, so the host and the visit share one memory database.
      return _owner ??= await ref.read(companionMemoryOwnerProvider(rootPath).future);
    } on Object {
      _fail('notice_host_owner');
      return null;
    }
  }

  /// Resolves the custom-provider route and publishes it for the whole
  /// light client. Runs at startup (so the light client uses the custom
  /// provider even when the bridge is off) and whenever a route input
  /// changes. Returns the resolved route (null = DeepSeek fallback).
  Future<CompanionNoticeRoute?> _resolveAndPublishRoute() async {
    final route = await resolveCompanionNoticeRoute(ref);
    if (!_closed) {
      ref.read(companionNoticeRouteProvider.notifier).set(route);
    }
    return route;
  }

  void _watchRouteInputs() {
    _routeProvidersSub ??= ref.listen(customProvidersProvider, (_, _) => _refreshRoute());
    _routeModelSub ??= ref.listen(pendingModelProvider, (_, _) => _refreshRoute());
    _routeSessionsSub ??= ref.listen(companionSessionsProvider, (_, _) => _refreshRoute());
  }

  /// Engine connection is a test-log input: the snapshot only writes when
  /// local, and full mode needs the engine. Log only transitions.
  void _watchConnection() {
    _connectionSub ??= ref.listen(activeConnectionProvider, (prev, next) {
      final wasLocal = prev?.value?.isLocal;
      final isLocal = next.value?.isLocal;
      if (wasLocal == isLocal) return;
      companionTestLog.record(
        CompanionTestLogKind.connection,
        isLocal == null ? '引擎连接断开' : (isLocal ? '引擎已连接（本机）' : '引擎已连接（远程）'),
      );
    });
  }

  void _unwatchConnection() {
    _connectionSub?.close();
    _connectionSub = null;
  }

  void _unwatchRouteInputs() {
    _routeProvidersSub?.close();
    _routeProvidersSub = null;
    _routeModelSub?.close();
    _routeModelSub = null;
    _routeSessionsSub?.close();
    _routeSessionsSub = null;
  }

  /// Re-resolves the route when a route input changes, serialized with the
  /// bridge toggle chain so a refresh cannot overlap a start/stop.
  Future<void> _refreshRoute() {
    if (_closed) return Future.value();
    _toggleChain = _toggleChain.then((_) => _refreshRouteNow());
    return _toggleChain;
  }

  Future<void> _refreshRouteNow() async {
    if (_closed) return;
    final prev = ref.read(companionNoticeRouteProvider);
    final route = await _resolveAndPublishRoute();
    if (_closed) return;
    if (!PersonalAssistantSettings.instance.noticeBridge) return;
    if (_triage == null) {
      // Bridge is on but the triage never started (the route was null at
      // startup and a provider appeared later).
      await _startTriage();
      return;
    }
    if (_sameRoute(prev, route)) return;
    companionTestLog.record(
      CompanionTestLogKind.route,
      'route 变化：${_routeLabel(prev)} → ${_routeLabel(route)}',
    );
    await _stopTriage();
    await _startTriage();
  }

  String _routeLabel(CompanionNoticeRoute? route) =>
      route == null ? 'DeepSeek 默认' : '${route.provider}/${route.model}';

  bool _sameRoute(CompanionNoticeRoute? a, CompanionNoticeRoute? b) {
    if (identical(a, b)) return true;
    if (a == null || b == null) return false;
    return a.provider == b.provider &&
        a.protocol == b.protocol &&
        a.endpoint == b.endpoint &&
        a.model == b.model &&
        a.key == b.key &&
        _sameHeaders(a.headers, b.headers);
  }

  bool _sameHeaders(Map<String, String> a, Map<String, String> b) {
    if (a.length != b.length) return false;
    for (final entry in a.entries) {
      if (b[entry.key] != entry.value) return false;
    }
    return true;
  }

  Future<void> _startTriage() async {
    try {
      final owner = await _ensureOwner();
      if (owner == null || _closed) return;
      final rootPath = _rootPath!;
      // The triage follows a configured custom provider when one
      // qualifies (route + vault key), in that provider's protocol;
      // otherwise it keeps the DeepSeek settings key, exactly as
      // before. Resolution is best-effort: any failure degrades to
      // the DeepSeek fallback.
      final route = await _resolveAndPublishRoute();
      final model = CompanionNoticeModel(
        owner: owner,
        client: () => ref.read(companionLightClientProvider)(),
        apiKey: () => route?.key ?? ref.read(settingsProvider).apiKey,
        endpoint: route?.endpoint,
        model: route?.model,
        provider: route?.provider,
        protocol: route?.protocol,
        headers: route?.headers,
        // Visit-independent profile: no character, no moves. The name still
        // comes from the user's setting; the persona part uses its default
        // (whale girl, the bundled default character). Triage only needs a
        // system prompt, not a persona.
        profile: () {
          final persona = ref.read(companionPersonaProvider);
          return CompanionContextProfile(
            persona: persona.custom,
            name: ref.read(companionNameProvider) ?? '',
            callMe: persona.callMe,
            moves: '',
          );
        },
        defaultPersona: () => companionPersonaPart(name: ref.read(companionNameProvider)),
        onUsage: (usage) {
          if (!ref.mounted) return;
          final input = usage.reportedInputTokens;
          if (input != null || usage.outputTokens != null) {
            ref.read(usageStatsProvider.notifier).tokens(input ?? 0, usage.outputTokens ?? 0);
          }
        },
        onUsageSettled: (usage, {required partial}) {
          if (ref.mounted) {
            ref.read(usageStatsProvider.notifier).tokenUsage(UsageTokenSource.companion, usage, partial: partial);
          }
        },
      );
      _triage = CompanionNoticeTriage(
        channel: channel,
        rate: CompanionNoticeRate.open(rootPath),
        model: model,
        deliver: _receive,
        onFailure: _fail,
      );
      _triage!.start();
      companionTestLog.record(
        CompanionTestLogKind.host,
        '分流启动：${route == null ? 'DeepSeek 默认' : '${route.provider}/${route.model}'}',
      );
    } on Object {
      _fail('notice_host_start');
    }
  }

  Future<void> _stopTriage() async {
    final triage = _triage;
    _triage = null;
    if (triage != null) {
      companionTestLog.record(CompanionTestLogKind.host, '分流停止');
      await triage.close();
    }
  }

  /// Triage delivery (spec §3.1.2). Never throws: a failed memory write only
  /// records `failure` and never blocks later decisions. Judged/said counts
  /// stay where they are (triage records judged, the visit records said).
  void _receive(CompanionNoticeDecision decision) {
    if (_closed) return;
    companionTestLog.record(
      CompanionTestLogKind.triage,
      '分流决定：${decision.action.name} ${decision.appName}',
      detail: decision.sourceText,
    );
    final owner = _owner;
    if (decision.action == CompanionNoticeAction.remember && owner != null) {
      try {
        final saved = owner.store.rememberNoticeFull(
          eventId: decision.eventId,
          notificationKey: decision.key,
          packageName: decision.pkg,
          appName: decision.appName,
          text: decision.text,
          observedAtMs: decision.atMs,
          personId: decision.personId,
          expectedControlRevision: owner.store.archive['control_revision'] as int,
        );
        if (saved != null) {
          owner.changed();
          companionTestLog.record(
            CompanionTestLogKind.memory,
            '通知记忆已存：${decision.appName}',
            detail: decision.sourceText,
          );
        } else {
          companionTestLog.record(
            CompanionTestLogKind.memory,
            '通知记忆跳过（重复或过期）：${decision.appName}',
          );
        }
      } on Object {
        _fail('notice_memory');
        companionTestLog.record(
          CompanionTestLogKind.error,
          '通知记忆写入失败：${decision.appName}',
        );
      }
    }
    // Every decision goes to the shared feed as its full body
    // (`sourceText`); the model's short text is kept as the display summary
    // for say decisions only.
    SharedContextFeed.instance.recordNotice(
      SharedNotice(
        eventId: decision.eventId,
        pkg: decision.pkg,
        appName: decision.appName,
        text: decision.sourceText,
        summary: decision.action == CompanionNoticeAction.say ? decision.text : null,
        atMs: decision.atMs,
        level: decision.level,
        action: decision.action,
        personId: decision.personId,
      ),
    );
    if (decision.action == CompanionNoticeAction.say) {
      // No live visit: not an error, the decision stays in the feed and any
      // session sees it in the next snapshot.
      agent.deliverNoticeDecision(decision);
    }
  }

  void _onFeedRevision(int _) {
    if (_closed) return;
    _snapshotTimer?.cancel();
    _snapshotTimer = Timer(const Duration(seconds: 5), () => unawaited(_flush()));
  }

  Future<void> _flush() async {
    if (_closed) return;
    await _flushSnapshot();
    if (_closed) return;
    await _maybeRememberScreen();
  }

  Future<void> _flushSnapshot() async {
    final connection = ref.read(activeConnectionProvider).value;
    // Snapshot files are written through the local rootfs mapping; a remote
    // (SSH/relay) session's cwd lives on the remote host, so there is
    // nothing correct to write here. Skip until a carrier upload exists.
    if (connection == null || !connection.isLocal) return;
    final client = connection.client;
    final snapshot = SharedContextFeed.instance.snapshotJson(nowMs: DateTime.now().millisecondsSinceEpoch);
    final stopwatch = Stopwatch()..start();
    final result = await const SnapshotWriter().write(client, snapshot);
    stopwatch.stop();
    if (result.errors.isNotEmpty) {
      _fail('notice_snapshot_write');
      _recordSnapshotLog(
        CompanionTestLogKind.error,
        '快照写入失败：${result.errors.join(', ')}',
        detail: '用时 ${stopwatch.elapsedMilliseconds}ms',
      );
    } else {
      _recordSnapshotLog(
        CompanionTestLogKind.host,
        snapshotLogSummary(
          notices: SharedContextFeed.instance.notices,
          screen: SharedContextFeed.instance.screen,
          bytes: utf8.encode(jsonEncode(snapshot)).length,
        ),
        detail: '写到 ${result.written} 个工作区 · 用时 ${stopwatch.elapsedMilliseconds}ms',
      );
    }
  }

  /// Snapshot flushes run every few seconds, so identical outcome lines
  /// would flood the log (41 identical failures in six minutes). Log a
  /// snapshot line only when its text changes; the duration rides in the
  /// detail, which the dedup does not compare. A failure followed by a
  /// success (or a different error) still logs.
  void _recordSnapshotLog(CompanionTestLogKind kind, String message, {String? detail}) {
    if (message == _lastSnapshotLog) return;
    _lastSnapshotLog = message;
    companionTestLog.record(kind, message, detail: detail);
  }

  /// Screen memory (§4.2). Only runs when a classification exists (which
  /// needs a live visit); without one the text still reaches the feed and the
  /// snapshot, just not the memory store. Throttled: same app + scene within
  /// 30 minutes, or ~80% similar text from the same app, is skipped.
  Future<void> _maybeRememberScreen() async {
    final owner = await _ensureOwner();
    if (owner == null || _closed) return;
    if (!PersonalAssistantSettings.instance.screenMemory) return;
    final screen = SharedContextFeed.instance.screen;
    if (screen == null) return;
    final salience = screen.salience;
    final scene = screen.scene;
    if (salience == null || scene == null || scene.isEmpty) return;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (screen.app == _lastScreenApp &&
        scene == _lastScreenScene &&
        nowMs - _lastScreenAtMs < _screenMemoryThrottleMs) {
      return;
    }
    // Same app, nearly the same text (scrolling, one new message): the
    // screen changed, the memory did not. The salience gate is gone on
    // purpose — a salient repeat is still a repeat.
    if (screen.app == _lastScreenApp &&
        screenTextSimilarity(screen.text, _lastScreenText) >= _screenMemorySimilarityThreshold) {
      return;
    }
    try {
      final saved = owner.store.rememberScreen(
        eventId: screenEventId(screen.app, screen.text),
        packageName: screen.app,
        // The screen sample carries only a package name; there is no
        // display-name lookup on this path yet, so the package name stands
        // in for the app name.
        appName: screen.app,
        text: screen.text,
        scene: scene,
        observedAtMs: screen.observedAtMs,
        expectedControlRevision: owner.store.archive['control_revision'] as int,
      );
      if (saved != null) {
        owner.changed();
        _lastScreenApp = screen.app;
        _lastScreenScene = scene;
        _lastScreenAtMs = screen.observedAtMs;
        _lastScreenText = screen.text;
        companionTestLog.record(
          CompanionTestLogKind.memory,
          '屏幕记忆已存：${screen.app}（$scene）',
          detail: screen.text,
        );
      } else {
        companionTestLog.record(
          CompanionTestLogKind.memory,
          '屏幕记忆跳过（重复或过期）：${screen.app}（$scene）',
        );
      }
    } on Object {
      _fail('screen_memory');
      companionTestLog.record(
        CompanionTestLogKind.error,
        '屏幕记忆写入失败：${screen.app}（$scene）',
      );
    }
  }
}

