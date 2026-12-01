// Her main conversation shows in the conversation list (sessionsProvider)
// under the name 主对话; her other conversations stay hidden from the list.
// Modelled on session_titles_test.dart's SSH-host harness, trimmed to the
// plain list path (every row already carries a title, so no title reads).
// The bundled whale-girl's binding sits on the host key; a self-installed
// character's sits on its character key. Her main conversation follows the
// character the house shows (companionHouseCharacterProvider), so both key
// shapes are covered.

import 'dart:async';

import 'package:dsh_app/companion/companion_state.dart';
import 'package:dsh_app/state/bots_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/read_list_identity.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_app/state/workspaces_state.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../plugins/support/fake_plugin_host.dart';

class _Host extends ActiveHostController {
  _Host(this.id);
  final String id;
  @override
  HostRef build() => HostRef.ssh(id);
}

class _Workspaces extends WorkspacesController {
  @override
  WorkspacesState build() => const WorkspacesState(status: WorkspacesStatus.ready);
}

class _WorkspacePrefs extends WorkspacePrefsController {
  @override
  WorkspacePrefs build() => const WorkspacePrefs(loaded: true);
}

/// Companion bindings on the bundled whale-girl's host key: one main
/// conversation and one other-character conversation.
class _Bindings extends CompanionSessions {
  @override
  Map<String, CompanionBinding> build() => {
    'ssh:studio': const CompanionBinding('main-chat'),
    'character:"ssh:studio":"other"': const CompanionBinding('other-chat'),
  };
}

/// The same two conversations on a self-installed character's keys.
class _CustomBindings extends CompanionSessions {
  @override
  Map<String, CompanionBinding> build() => {
    'character:"ssh:studio":"local:custom"': const CompanionBinding('main-chat'),
    'character:"ssh:studio":"other"': const CompanionBinding('other-chat'),
  };
}

/// The house shows the self-installed character.
class _CustomHouseCharacter extends CompanionHouseCharacter {
  @override
  String? build() => 'local:custom';
}

Map<String, Object?> _row(String id, {String? title, int updatedAt = 1793000000000}) => {
  'sessionId': id,
  'updatedAt': updatedAt,
  'running': false,
  'blank': false,
  'agentAvailable': true,
  'projections': {
    'kind': 'sequenced',
    'asOfSeq': 7,
    'values': {'title': title},
  },
};

/// A mux link that serves `workspace/follow` baselines with an archive set:
/// the engine marks every replaced companion session archived, so her bound
/// main conversation may well sit in it (see the comments in
/// sessions_state.dart).
class _ArchivedLink implements DshMuxLink {
  _ArchivedLink(this.archivedIds);

  final List<String> archivedIds;
  DshMuxFrameHandler? _onFrame;

  @override
  void start({required DshMuxFrameHandler onFrame, required DshMuxLossHandler onLost}) => _onFrame = onFrame;

  @override
  void open(String streamId, String endpoint, Map<String, Object?> payload) {
    if (endpoint == r'$events') {
      scheduleMicrotask(
        () => _onFrame?.call({
          'type': 'item',
          'streamId': streamId,
          'value': {'type': 'ready', 'clientId': 'client-1', 'host': {'home': '/home/u'}},
        }),
      );
    } else if (endpoint == 'workspace/follow') {
      scheduleMicrotask(
        () => _onFrame?.call({
          'type': 'item',
          'streamId': streamId,
          'value': {
            'type': 'baseline',
            'value': {'items': <Object?>[], 'archivedSessionIds': archivedIds, 'pinnedSessionIds': <Object?>[]},
          },
        }),
      );
    }
  }

  @override
  void sendItem(String streamId, Object? value) {}

  @override
  void endUplink(String streamId) {}

  @override
  void cancel(String streamId) {}

  @override
  Future<void> close(int code, String reason) async {}
}

class _ArchivedCarrier extends FakePluginCarrier {
  _ArchivedCarrier(this.archivedIds);

  final List<String> archivedIds;

  @override
  Future<DshMuxLink> openLink(MuxOptions options) async => _ArchivedLink(archivedIds);
}

class _SshHost {
  _SshHost([this.id = 'studio', FakePluginCarrier? carrierWithLink]) {
    carrier = carrierWithLink ?? FakePluginCarrier();
    carrier.handlers['session/list'] = (_) => {'items': rows};
    client = DshClient.withCarrier(carrier);
  }

  final String id;
  late final FakePluginCarrier carrier;
  late final DshClient client;
  List<Map<String, Object?>> rows = [];
}

/// "Now" for the title reads' retries.
var _clock = DateTime(2026, 10, 30, 9);

ProviderContainer _container(
  _SshHost host, {
  CompanionSessions Function()? bindings,
  CompanionHouseCharacter Function()? houseCharacter,
}) => ProviderContainer(
  overrides: [
    sessionTitleClockProvider.overrideWithValue(() => _clock),
    activeHostProvider.overrideWith(() => _Host(host.id)),
    activeConnectionProvider.overrideWithValue(
      AsyncData(HostConnection(client: host.client, isLocal: false, kind: HostKind.ssh, hostId: host.id)),
    ),
    readListIdentityProvider.overrideWithValue(ReadListIdentity.of(['ssh-a'])),
    workspacesProvider.overrideWith(_Workspaces.new),
    workspacePrefsProvider.overrideWith(_WorkspacePrefs.new),
    dsBotOwnedSessionsProvider.overrideWithValue(const {}),
    companionSessionsProvider.overrideWith(bindings ?? _Bindings.new),
    if (houseCharacter != null) companionHouseCharacterProvider.overrideWith(houseCharacter),
  ],
);

/// Lets the list land, and its re-emit run.
Future<void> _settle() async {
  for (var i = 0; i < 5; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  void expectMainChat(ProviderContainer c) {
    final listed = c.read(sessionsProvider).value!;
    expect(listed.map((s) => s.sessionId).toSet(), {'own', 'main-chat'});
    expect(listed.firstWhere((s) => s.sessionId == 'main-chat').title, '主对话');
    expect(listed.firstWhere((s) => s.sessionId == 'own').title, 'Release notes');
  }

  test('her main conversation lists as 主对话; her other one stays hidden', () async {
    final host = _SshHost();
    host.rows = [
      _row('own', title: 'Release notes'),
      _row('main-chat', title: 'first words to her'),
      _row('other-chat', title: 'other character'),
    ];
    final c = _container(host);
    addTearDown(() async {
      c.dispose();
      await host.client.close();
    });
    await c.read(sessionsProvider.future);
    await _settle();
    expectMainChat(c);
  });

  test("a self-installed character's conversation lists as 主对话 when the house shows her", () async {
    final host = _SshHost();
    host.rows = [
      _row('own', title: 'Release notes'),
      _row('main-chat', title: 'first words to her'),
      _row('other-chat', title: 'other character'),
    ];
    final c = _container(
      host,
      bindings: _CustomBindings.new,
      houseCharacter: _CustomHouseCharacter.new,
    );
    addTearDown(() async {
      c.dispose();
      await host.client.close();
    });
    await c.read(sessionsProvider.future);
    await _settle();
    expectMainChat(c);
  });

  test("her main conversation still lists when the engine marked it archived", () async {
    final host = _SshHost('studio', _ArchivedCarrier(const ['main-chat']));
    host.rows = [
      _row('own', title: 'Release notes'),
      _row('main-chat', title: 'first words to her'),
      _row('other-chat', title: 'other character'),
    ];
    final c = _container(host);
    addTearDown(() async {
      c.dispose();
      await host.client.close();
    });
    await c.read(sessionsProvider.future);
    for (var i = 0; i < 10; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    // The session list and the drawer scope both filter archived ids; hers
    // shows through the gate (sessions_state) and stays in the scope's
    // input, where drawer_view_state lets it through as well.
    expectMainChat(c);
  });
}
