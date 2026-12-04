import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'companion_agent.dart';
import 'companion_screen_pace.dart';
import 'companion_shared_context.dart';
import 'companion_test_log.dart';

/// The resident owner holds one instance beside its existing CompanionAgent.
/// Native state is the settings/pause authority. This object owns no Agent,
/// engine, user transcript, long-term memory, or phone-action tool bindings.
class CompanionScreenObserver {
  CompanionScreenObserver({required this.agent}) {
    _userCallback = _userSaid;
    agent.onScreenUserText = _userCallback;
    _costCallback = _recordCost;
    agent.onScreenCost = _costCallback;
    _routeCallback = _routeChanged;
    agent.onScreenRouteChanged = _routeCallback;
    _cancelCallback = _retireSample;
    agent.onScreenCancelled = _cancelCallback;
    state.addListener(_schedule);
  }
  final CompanionAgent agent;
  static const _channel = MethodChannel('dsh/phone');
  static const _events = EventChannel('dsh/companion_screen/state');
  final state = ValueNotifier<Map<String, Object?>>(const {'enabled': false});
  final _pace = CompanionScreenPace();
  late final void Function(String) _userCallback;
  late final void Function(String, int, double?) _costCallback;
  late final void Function() _routeCallback;
  late final void Function() _cancelCallback;
  StreamSubscription<dynamic>? _subscription;
  Timer? _timer;

  /// Publishes the state again when a 先别吵 runs out, for what shows "quiet until".
  Timer? _muteEnd;
  bool _active = false;
  bool _disposed = false;
  bool _sampling = false;
  bool _validating = false;
  bool _reducedPower = false;
  bool _inactive = false;
  int _generation = 0;
  String? _inFlightSample;
  // Sample-log throttle: a sample lands every ~5s, and the log would be
  // nothing but samples. Log the first sample per package, then at most
  // one sample summary per minute while the package stays the same.
  int _lastScreenSampleLogAtMs = 0;
  String? _lastScreenSamplePkg;

  void start() {
    if (_disposed || _active) return;
    _inactive = false;
    _active = true;
    // Diagnostic (fork) canary: proves the observer reached native even when
    // nothing else is logged yet.
    companionTestLog.record(CompanionTestLogKind.screen, '屏幕观察者启动');
    _subscription ??= _events.receiveBroadcastStream().listen(
      _acceptState,
      onError: (Object error) {
        _cancel();
      },
    );
    unawaited(
      _channel
          .invokeMethod<Object?>('companionScreenState', const {'op': 'resident', 'active': true})
          .then(_acceptState)
          .catchError((Object error) {
            _cancel();
          }),
    );
    _schedule();
  }

  /// The resident owner forwards actual system low-battery/power-save state.
  /// This only changes the sampling cadence; it does not cancel a receipt or
  /// change the user's chosen frequency and never delays Agent.say.
  void setReducedPower(bool value) {
    if (_disposed || _reducedPower == value) return;
    _reducedPower = value;
    _timer?.cancel();
    _timer = null;
    _schedule();
  }

  /// Ticks only while watching is switched on: with it off (the default) the
  /// resident owner would otherwise wake every 2 s for nothing. A mute has no
  /// native event when it ends, so ticks go on through it. Native inactivity
  /// also has no universal wake event; a slow text probe discovers recovery.
  void _schedule() {
    if (_active && state.value['enabled'] == true && state.value['resident_active'] == true) {
      final seconds = _inactive ? 30 : _reducedPower ? 4 : 2;
      _timer ??= Timer.periodic(Duration(seconds: seconds), (_) => unawaited(_tick()));
    } else {
      _timer?.cancel();
      _timer = null;
    }
  }

  void stop() {
    _active = false;
    _inactive = false;
    _timer?.cancel();
    _timer = null;
    _cancel();
    unawaited(
      _channel
          .invokeMethod<Object?>('companionScreenState', const {'op': 'resident', 'active': false})
          .then(_acceptState)
          .catchError((Object error) {}),
    );
  }

  void dispose() {
    if (_disposed) return;
    stop();
    _disposed = true;
    _muteEnd?.cancel();
    unawaited(_subscription?.cancel());
    _subscription = null;
    if (agent.onScreenUserText == _userCallback) agent.onScreenUserText = null;
    if (agent.onScreenCost == _costCallback) agent.onScreenCost = null;
    if (agent.onScreenRouteChanged == _routeCallback) agent.onScreenRouteChanged = null;
    if (agent.onScreenCancelled == _cancelCallback) agent.onScreenCancelled = null;
    state.dispose();
  }

  Future<void> refresh() async {
    if (_disposed) return;
    try {
      _acceptState(await _channel.invokeMethod<Object?>('companionScreenState'));
      await _refreshVision();
    } on Object {
      if (!_disposed) _cancel();
    }
  }

  /// Used by the owner's settings UI; the native side persists the same state
  /// read by the notification action and both capture backends.
  Future<void> configure({
    bool? enabled,
    String? frequency,
    List<String>? excludedPackages,
    int? seriousPerHour,
    bool? visionEnabled,
    Map<String, Object?>? visionSelection,
    String? visionHost,
  }) async {
    if (_disposed) return;
    if (enabled == false || visionEnabled != null || visionSelection != null || visionHost != null) _cancel();
    _acceptState(
      await _channel.invokeMethod<Object?>('companionScreenState', {
        'op': 'configure',
        'enabled': ?enabled,
        'frequency': ?frequency,
        'excluded_packages': ?excludedPackages,
        'serious_per_hour': ?seriousPerHour,
        'vision_enabled': ?visionEnabled,
        'vision_selection': ?visionSelection,
        'vision_host': ?visionHost,
      }),
    );
    await _refreshVision();
  }

  Future<void> requestProjection() async {
    if (!_disposed) {
      _acceptState(await _channel.invokeMethod<Object?>('companionScreenState', const {'op': 'request_projection'}));
    }
  }

  /// Ends a 先别吵 early; on the recording route the system asks again.
  Future<void> unmute() async {
    if (!_disposed) {
      _acceptState(await _channel.invokeMethod<Object?>('companionScreenState', const {'op': 'unmute'}));
    }
  }

  Future<void> requestUsageAccess() async {
    if (!_disposed) {
      _acceptState(await _channel.invokeMethod<Object?>('companionScreenState', const {'op': 'request_usage_access'}));
    }
  }

  void _acceptState(Object? raw) {
    if (_disposed || raw is! Map) return;
    final next = Map<String, Object?>.from(raw);
    if (next['generation'] is num &&
        state.value['generation'] is num &&
        (next['generation']! as num) < (state.value['generation']! as num)) {
      return;
    }
    // Switching watching or the resident back on gets a fresh first probe.
    // Other settings/cost events are not evidence that a locked phone woke.
    if ((next['enabled'] == true && state.value['enabled'] != true) ||
        (next['resident_active'] == true && state.value['resident_active'] != true)) {
      _inactive = false;
    }
    if (next['generation'] != state.value['generation'] ||
        next['enabled'] != true ||
        (next['muted_until_ms'] as num? ?? 0) > DateTime.now().millisecondsSinceEpoch) {
      _cancel();
    }
    next['vision_status'] = next['vision_enabled'] != true
        ? 'off'
        : next['generation'] == state.value['generation']
        ? state.value['vision_status'] ?? 'unchecked'
        : 'unchecked';
    _pace.frequency = next['frequency'] as String? ?? 'normal';
    state.value = Map<String, Object?>.unmodifiable(next);
    _scheduleMuteEnd();
  }

  void _scheduleMuteEnd() {
    _muteEnd?.cancel();
    final quietMs = (state.value['muted_until_ms'] as num? ?? 0) - DateTime.now().millisecondsSinceEpoch;
    if (quietMs > 0) {
      _muteEnd = Timer(Duration(milliseconds: quietMs.ceil()), () {
        if (_disposed) return;
        state.value = Map<String, Object?>.unmodifiable({...state.value});
        // Early after the wall clock went back: wait for the deadline again.
        _scheduleMuteEnd();
      });
    }
  }

  void _routeChanged() {
    if (_disposed) return;
    _cancel();
    _visionStatus('unchecked');
    unawaited(_refreshVision());
  }

  void _visionStatus(String status) {
    if (_disposed) return;
    state.value = Map<String, Object?>.unmodifiable({...state.value, 'vision_status': status});
  }

  Future<CompanionScreenVisionRoute?> _refreshVision() async {
    if (_disposed || _inactive) return null;
    final settings = state.value;
    final generation = _generation;
    if (settings['vision_enabled'] != true) {
      _visionStatus('off');
      return null;
    }
    if (settings['image_capture_supported'] != true || !agent.mayCaptureScreenImage(settings)) {
      _visionStatus('unavailable');
      return null;
    }
    _visionStatus('checking');
    final route = await agent.prepareScreenVision(settings);
    if (_disposed || generation != _generation || settings['generation'] != state.value['generation']) return null;
    _visionStatus(route?.available == true ? 'available' : 'unavailable');
    return route;
  }

  // Agent stop/restart also retires a decoded quip waiting on a native reply.
  // This callback only drops the sample; it never cancels the Agent again.
  void _retireSample() {
    _generation++;
    _inFlightSample = null;
  }

  void _cancel() {
    agent.cancelScreenObservation();
  }

  void _recordCost(String id, int at, double? estimated) {
    if (_disposed) return;
    unawaited(
      _channel
          .invokeMethod<Object?>('companionScreenState', {
            'op': 'cost',
            'request_id': id,
            'at_ms': at,
            'estimated_cny': estimated,
          })
          .then(_acceptState)
          .catchError((Object error) {}),
    );
  }

  void _userSaid(String words) {
    _cancel();
    _pace.userSpoke(agent.lastUserInteractionElapsedMs);
    final command = words.trim().replaceAll(RegExp(r'[。！!？?]+$'), '');
    final op = command == '别看了'
        ? 'pause'
        : command == '先别吵'
        ? 'mute'
        : null;
    if (op != null) {
      // Stop locally before waiting for the native persistence/notification.
      state.value = Map<String, Object?>.unmodifiable({
        ...state.value,
        if (op == 'pause') 'enabled': false,
        if (op == 'mute') 'muted_until_ms': DateTime.now().millisecondsSinceEpoch + 3600000,
      });
      // The local quiet also ends on time when the native call never answers.
      _scheduleMuteEnd();
      unawaited(
        _channel
            .invokeMethod<Object?>('companionScreenState', {'op': op})
            .then(_acceptState)
            .catchError((Object error) {}),
      );
    }
  }

  bool get _enabled =>
      _active &&
      !_disposed &&
      state.value['enabled'] == true &&
      state.value['resident_active'] == true &&
      (state.value['muted_until_ms'] as num? ?? 0) <= DateTime.now().millisecondsSinceEpoch;

  Future<bool> _valid(String sample, int generation, {bool requireIdle = false}) async {
    if (!_enabled || generation != _generation) return false;
    final value = await _channel.invokeMapMethod<String, Object?>('companionScreenSample', {
      'validate': sample,
      if (requireIdle) 'require_idle': true,
    });
    return _enabled && generation == _generation && value?['status'] == 'valid';
  }

  Future<void> _checkInFlight() async {
    final sample = _inFlightSample;
    if (sample == null || _validating) return;
    _validating = true;
    final generation = _generation;
    try {
      if (!await _valid(sample, generation) && generation == _generation) _cancel();
    } on Object {
      if (generation == _generation) _cancel();
    } finally {
      _validating = false;
    }
  }

  Future<bool> _permit(String tier, String sample) async {
    final raw = await _channel.invokeMapMethod<String, Object?>('companionScreenState', {
      'op': 'permit',
      'tier': tier,
      'sample_id': sample,
    });
    return raw?['allowed'] == true;
  }

  void _setInactive(bool value) {
    if (_inactive == value) return;
    _inactive = value;
    _timer?.cancel();
    _timer = null;
    _schedule();
  }

  Future<void> _tick() async {
    _pace.userSpoke(agent.lastUserInteractionElapsedMs);
    if (!_enabled) return;
    if (_sampling) {
      await _checkInFlight();
      return;
    }
    if (agent.running) return;
    if (!_pace.cheapDue(agent.screenElapsedMs)) return;
    _sampling = true;
    final generation = _generation;
    try {
      // Capability discovery sends no model request or screen data. Capture
      // pixels only after that explicit route is supported; other routes keep
      // the original text path before any model handoff occurs.
      final vision = _pace.cheapDue(agent.screenElapsedMs) ? await _refreshVision() : null;
      if (!_enabled || generation != _generation || (vision != null && !vision.isCurrent())) return;
      final sample = await _channel.invokeMapMethod<String, Object?>(
        'companionScreenSample',
        vision?.available == true ? {'image': true, 'generation': state.value['generation']} : null,
      );
      if (!_enabled || generation != _generation) return;
      final status = sample?['status'];
      // A known-inactive probe asks for text only. Native checks its live gate
      // before and after capture; a non-inactive reply restores normal ticks.
      // A missing reply is not evidence of recovery.
      if (status is String) _setInactive(status == 'inactive');
      if (status != 'observed') return;
      final token = sample!['sample_id'];
      final now = agent.screenElapsedMs;
      if (token is! String ||
          sample['text'] is! String ||
          sample['package_name'] is! String ||
          sample['observed_at_ms'] is! int ||
          !const {'tree', 'ocr'}.contains(sample['capture_method']) ||
          !_pace.cheapDue(now)) {
        return;
      }
      _inFlightSample = token;
      final image = vision?.available == true ? CompanionScreenImage.fromNative(sample['image']) : null;
      final context = <String, Object?>{
        'type': 'screen_observation',
        'observed_at_ms': sample['observed_at_ms'],
        'package_name': sample['package_name'],
        'window_title': sample['window_title'],
        'capture_method': sample['capture_method'],
        'text': sample['text'],
      };
      if (!await _permit('cheap', token) || !_enabled || generation != _generation) return;
      _pace.cheapStarted(now);
      if (!await _valid(token, generation)) return;
      // Shared context (spec §4.1): the sampled text enters the feed before
      // classification. No model call, no token cost — just the text that was
      // already sampled. The toggle gate lives inside recordScreen; the
      // classification below only adds the scene/mood/salience reading.
      SharedContextFeed.instance.recordScreen(
        text: sample['text'] as String,
        app: sample['package_name'] as String,
        windowTitle: sample['window_title'] as String?,
        captureMethod: sample['capture_method'] as String,
        observedAtMs: sample['observed_at_ms'] as int,
      );
      // Summary only: the full accessibility text used to be dumped here
      // (44 full dumps in six minutes). Package + size + line count says
      // sampling is alive; the text itself stays in the feed/snapshot.
      final sampleText = sample['text'] as String;
      final samplePkg = sample['package_name'] as String;
      if (samplePkg != _lastScreenSamplePkg || now - _lastScreenSampleLogAtMs >= 60000) {
        _lastScreenSamplePkg = samplePkg;
        _lastScreenSampleLogAtMs = now;
        companionTestLog.record(
          CompanionTestLogKind.screen,
          '屏幕采样：$samplePkg',
          detail:
              '${sampleText.runes.length} 字 · ${sampleText.split('\n').where((l) => l.trim().isNotEmpty).length} 行',
        );
      }
      final classification = await agent.classifyScreen(
        context: context,
        vision: image == null ? null : vision,
        image: image,
        isCurrentObservation: () => _valid(token, generation),
      );
      if (classification == null) return;
      final reading = CompanionScreenReading.parse(classification.reading);
      if (reading == null || !await _valid(token, generation)) return;
      // The classification reading completes the feed entry recorded above;
      // without a live visit there is no classification and the entry keeps
      // nulls. The host's memory write (§4.2) also needs this scene.
      SharedContextFeed.instance.updateScreenReading(scene: reading.scene, mood: reading.mood, salience: reading.salience);
      companionTestLog.record(
        CompanionTestLogKind.screen,
        '屏幕分类：${reading.scene} / ${reading.mood} / 显著度 ${reading.salience}',
        // Diagnostic (fork): the quip the model gave (or none) and whether
        // the person was busy — the two facts a silent screen turns on.
        detail: 'quip：${reading.quip.trim().isEmpty ? '(空)' : reading.quip.trim()} · 用户忙：${sample['busy'] == false ? '否' : '是'}',
      );
      // This is only a local same-day activity label; no screenshot or source text.
      await _channel.invokeMethod<Object?>('companionScreenState', {'op': 'note', 'scene': reading.scene});
      if (!_enabled || generation != _generation) return;
      // Upstream (caf0cfb82 / ede326a50): the quip speaks first; the aside it
      // cannot say still keeps its text (quip/saw) in the conversation's
      // context. Fork diagnostics ride along: a quiet screen names the gate
      // that held it, in this flow's order.
      var linePermitted = false;
      var quipCandidate = false;
      var quipPermitOk = false;
      if (_pace.quipIsNew(reading.quip) &&
          // Kept phone history includes asides and survives a restart.
          !agent.screenLineRepeats(reading.quip)) {
        quipCandidate = true;
        quipPermitOk = await _permit('serious', token);
        if (!quipPermitOk || !await _valid(token, generation)) {
          final quipTrimmed = reading.quip.trim();
          final short = quipTrimmed.isEmpty
              ? '(空)'
              : quipTrimmed.runes.length > 80
              ? '${String.fromCharCodes(quipTrimmed.runes.take(80))}…'
              : quipTrimmed;
          companionTestLog.record(
            CompanionTestLogKind.screen,
            '屏幕未开口：${quipPermitOk ? '随口话到嘴边时屏幕已翻页' : '随口话的许可被拒（每小时限额或静音）'}',
            detail: 'quip：$short',
          );
          return;
        }
        linePermitted = true;
        final quipShown = await agent.presentScreenQuip(
          text: reading.quip,
          emotion: reading.emotion,
          observedAtMs: sample['observed_at_ms']! as int,
          source: classification.source,
          app: sample['package_name']! as String,
          scene: reading.scene,
        );
        if (quipShown) {
          _pace.shown(agent.screenElapsedMs, reading, quip: true);
          companionTestLog.record(
            CompanionTestLogKind.screen,
            '屏幕开口：${reading.scene}',
            detail: reading.quip,
          );
          return;
        }
      }
      final spokeAt = agent.screenElapsedMs;
      final userBusy = sample['busy'] != false;
      final asideDueNow = _pace.seriousDue(spokeAt, reading, userBusy: userBusy);
      var asidePermit = false;
      if (asideDueNow) {
        // A rejected quip presentation can reuse this observation's line slot.
        asidePermit = linePermitted || await _permit('serious', token);
      }
      var asideTried = false;
      var shown = false;
      if (asideDueNow && asidePermit && _enabled && generation == _generation) {
        asideTried = true;
        _pace.seriousStarted(spokeAt);
        shown = await agent.observeScreen(
          context: {
            ...context,
            'scene': reading.scene,
            'mood': reading.mood,
            'salience': reading.salience,
            'emotion': reading.emotion,
            'quip': reading.quip,
            if (classification.reading['saw'] case final String saw) 'saw': saw,
          },
          isCurrentObservation: () => _valid(token, generation, requireIdle: _pace.waitsForIdle(reading)),
        );
        if (shown) _pace.shown(spokeAt, reading, quip: false);
      }
      if (shown) {
        companionTestLog.record(
          CompanionTestLogKind.screen,
          '屏幕开口：${reading.scene}',
          detail: reading.quip,
        );
      } else {
        // Diagnostic (fork): a classification that stayed silent names the
        // gate that held it, so a quiet screen needs no guessing.
        final quip = reading.quip.trim();
        final short = quip.isEmpty
            ? '(空)'
            : quip.runes.length > 80
            ? '${String.fromCharCodes(quip.runes.take(80))}…'
            : quip;
        final reasons = <String>[
          if (!quipCandidate)
            quip.isEmpty
                ? '模型什么都没给（quip 为空，可能因刚说过相近内容）'
                : _pace.quipIsNew(reading.quip)
                ? '随口话与最近看屏说的重复（持久记忆，重启不清）'
                : '随口话与本次会话近期重复'
          else
            '随口话尝试展示但没成功',
          if (!asideDueNow)
            (userBusy && reading.salience < CompanionScreenPace.busySalience)
                ? '你在用手机，正题让路（显著度 ${reading.salience} < ${CompanionScreenPace.busySalience}）'
                : '正题没到节奏或显著度不够（${reading.salience}）'
          else if (!asidePermit)
            '正题的许可被拒（每小时限额或静音）'
          else if (!asideTried)
            '开口前开关状态变了'
          else
            '正题开了但没显示成',
        ];
        companionTestLog.record(
          CompanionTestLogKind.screen,
          '屏幕未开口：${reasons.join('；')}',
          detail: 'quip：$short',
        );
      }
    } on Object {
      // Physical receipts stay with the Agent. A failed/absent result is not a
      // displayed line and therefore never increments unanswered backoff.
    } finally {
      if (generation == _generation) _inFlightSample = null;
      _sampling = false;
    }
  }
}
