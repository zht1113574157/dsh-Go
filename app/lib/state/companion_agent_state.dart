// Every companion window shares the phone model/tool loop. Full mode resolves
// each model round through its Host; Light retains the direct phone route.

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../companion/companion_agent.dart';
import '../companion/companion_notice_channel.dart';
import '../companion/companion_notice_host.dart';
import '../companion/companion_notice_route.dart';
import '../companion/companion_screen_observer.dart';
import '../companion/companion_light.dart' show companionLightModel;
import '../companion/companion_memory_worker.dart';
import '../companion/companion_state.dart';
import '../companion/companion_test_log.dart';
import '../usage/usage_stats.dart';
import 'connection_state.dart';
import 'hosts_state.dart';
import 'settings_state.dart';

/// A mode or connection change does not create a second chat runtime. Windows
/// attach to this owner; disposing a window does not dispose the provider.
final companionAgentProvider = Provider<CompanionAgent>((ref) {
  ref.listen(
    settingsProvider.select((settings) => settings.companionLightModel),
    (_, model) => companionLightModel = model,
    fireImmediately: true,
  );
  final agent = CompanionAgent(
    ref: ref,
    memoryTransport: () => ref.read(companionAgentMemoryTransportProvider),
    host: () => ref.read(companionAgentHostProvider),
    client: () {
      if (!ref.mounted) {
        throw const DshClosedException('Companion agent closed');
      }
      return ref.read(companionLightClientProvider)();
    },
    apiKey: () => ref.read(settingsProvider).apiKey,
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
  // App-level notification host (spec §3.1.3): triage lives here, not in a
  // visit, so it runs as long as the app process does. The host is retained
  // by this onDispose closure and starts once, guarded internally. NOTE: this
  // only runs when this provider is first read (companion room page,
  // always-on service). If neither ever runs, the host never starts — see
  // the startup-coverage note on CompanionNoticeHost.
  // Diagnostic (fork) canary: logged the moment this provider is first read —
  // the earliest point of the host chain. A fully empty test log with this
  // line present means the chain broke between here and host 启动.
  companionTestLog.record(CompanionTestLogKind.host, 'App agent 创建（host 链起点）');
  final host = CompanionNoticeHost(ref: ref, channel: ref.read(companionNoticesProvider), agent: agent);
  unawaited(host.start());
  ref.onDispose(() {
    agent.dispose();
    unawaited(host.close());
  });
  return agent;
});

/// The single screen observer, owned App-level. The notice host starts/stops
/// it by the screen toggles (not the resident owner), and the companion
/// page's screen sheet reads the same instance for its state. Created here
/// so both sides share one object; the host controls its lifecycle, this
/// provider only owns the instance (disposed with the agent provider).
final companionScreenObserverProvider = Provider<CompanionScreenObserver>((ref) {
  final observer = CompanionScreenObserver(agent: ref.watch(companionAgentProvider));
  ref.onDispose(observer.dispose);
  return observer;
});

/// Light mode keeps its existing phone transport, including the unset offline default.
/// Full-mode chat and maintenance resolve their captured Host asynchronously.
final companionAgentMemoryTransportProvider = Provider<CompanionMemoryTransport>((ref) {
  return CompanionLightMemoryTransport(
    apiKey: () => ref.read(settingsProvider).apiKey,
    client: () => ref.read(companionLightClientProvider)(),
    route: () => ref.read(companionNoticeRouteProvider),
  );
});

typedef CompanionAgentHost = ({HostRef host, DshClient? client});

/// The existing unset preference means full with a connection, light without
/// one. A disconnected selected Host only identifies saved originals for the
/// three offline queue tools; it is not a live capability or a Host session.
/// Explicit light mode continues to offer only phone tools.
final companionAgentHostProvider = Provider<CompanionAgentHost?>((ref) {
  final mode = ref.watch(companionModeProvider);
  final connection = ref.watch(activeConnectionProvider).value;
  final host = ref.watch(activeHostProvider);
  if (mode == CompanionMode.light) return null;
  return (host: host, client: connection?.client);
});
