import 'package:dsh_app/companion/companion_notice_route.dart';
import 'package:dsh_app/companion/companion_test_log.dart';
import 'package:dsh_app/companion/companion_state.dart';
import 'package:dsh_app/state/models_state.dart';
import 'package:dsh_app/state/provider_keys.dart';
import 'package:dsh_app/state/providers_state.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeVault implements ProviderKeyVault {
  _FakeVault(this.keys);
  final Map<String, String> keys;
  @override
  Future<Map<String, String>> readAll() async => keys;
  @override
  Future<void> write(String id, String key) async {}
  @override
  Future<void> delete(String id) async {}
}

class _FixedPendingModel extends PendingModelController {
  _FixedPendingModel(this.selection);
  final ModelSelection? selection;
  @override
  ModelSelection? build() => selection;
}

class _FixedSessions extends CompanionSessions {
  _FixedSessions(this.bindings);
  final Map<String, CompanionBinding> bindings;
  @override
  Map<String, CompanionBinding> build() => bindings;
}

final _testRouteProvider = FutureProvider<CompanionNoticeRoute?>(
  (ref) => resolveCompanionNoticeRoute(ref),
);

CustomProvider _provider({
  required String id,
  ProviderApi api = ProviderApi.openaiCompletions,
  String baseUrl = 'https://api.example.com/v1',
  List<String> models = const ['model-a', 'model-b'],
  Map<String, String> headers = const {},
  String? apiKeyEnv,
}) => CustomProvider(
  id: id,
  displayName: id,
  api: api,
  baseUrl: baseUrl,
  models: [for (final m in models) ProviderModelSpec(id: m)],
  headers: headers,
  apiKeyEnv: apiKeyEnv,
);

Future<CompanionNoticeRoute?> _resolve({
  required List<CustomProvider> providers,
  required Map<String, String> keys,
  Map<String, CredentialStatus> credentials = const {},
  ModelSelection? pending,
  String? chatId,
  Map<String, CompanionBinding> bindings = const {},
}) async {
  final container = ProviderContainer(
    overrides: [
      customProvidersProvider.overrideWith(
        (ref) async => ProvidersSnapshot(supported: true, providers: providers, credentials: credentials),
      ),
      providerKeyVaultProvider.overrideWithValue(_FakeVault(keys)),
      pendingModelProvider.overrideWith(() => _FixedPendingModel(pending)),
      companionChatIdProvider.overrideWithValue(chatId),
      companionSessionsProvider.overrideWith(() => _FixedSessions(bindings)),
    ],
  );
  try {
    return await container.read(_testRouteProvider.future);
  } finally {
    container.dispose();
  }
}

void main() {
  test('follows the pending model selection instead of the first provider', () async {
    final route = await _resolve(
      providers: [
        _provider(id: 'custom-a'),
        _provider(id: 'custom-b', baseUrl: 'https://b.example.com/v1'),
      ],
      keys: {'custom-a': 'key-a', 'custom-b': 'key-b'},
      pending: const ModelSelection(provider: 'custom-b', model: 'model-b'),
    );
    expect(route, isNotNull);
    expect(route!.provider, 'custom-b');
    expect(route.model, 'model-b');
    expect(route.endpoint, 'https://b.example.com/v1/chat/completions');
    expect(route.key, 'key-b');
  });

  test('follows the companion main conversation stored model when no pending pick', () async {
    final route = await _resolve(
      providers: [
        _provider(id: 'custom-a'),
        _provider(id: 'custom-b', baseUrl: 'https://b.example.com/v1'),
      ],
      keys: {'custom-a': 'key-a', 'custom-b': 'key-b'},
      chatId: 'session-1',
      bindings: {
        'host': const CompanionBinding(
          'session-1',
          model: ModelSelection(provider: 'custom-b', model: 'model-a'),
        ),
      },
    );
    expect(route, isNotNull);
    expect(route!.provider, 'custom-b');
    expect(route.model, 'model-a');
  });

  test('falls back to the first qualifying OpenAI provider when no selection matches', () async {
    final route = await _resolve(
      providers: [
        _provider(id: 'custom-a'),
        _provider(id: 'custom-b'),
      ],
      keys: {'custom-a': 'key-a', 'custom-b': 'key-b'},
      pending: const ModelSelection(provider: 'custom-missing', model: 'model-a'),
    );
    expect(route, isNotNull);
    expect(route!.provider, 'custom-a');
    expect(route.model, 'model-a');
  });

  test('never selects an OpenAI Responses provider', () async {
    final route = await _resolve(
      providers: [_provider(id: 'custom-r', api: ProviderApi.openaiResponses)],
      keys: {'custom-r': 'key-r'},
    );
    expect(route, isNull);
  });

  test('skips a provider whose engine credential says not configured', () async {
    final route = await _resolve(
      providers: [_provider(id: 'custom-a', apiKeyEnv: 'CUSTOM_A_API_KEY')],
      keys: {'custom-a': 'stale-key'},
      credentials: {
        'CUSTOM_A_API_KEY': const CredentialStatus(configured: false, writable: true),
      },
    );
    expect(route, isNull);
  });

  test('does not append the endpoint twice when the baseUrl already has it', () async {
    final route = await _resolve(
      providers: [_provider(id: 'custom-a', baseUrl: 'https://api.example.com/v1/chat/completions')],
      keys: {'custom-a': 'key-a'},
    );
    expect(route, isNotNull);
    expect(route!.endpoint, 'https://api.example.com/v1/chat/completions');
  });

  test('carries the provider extra headers into the route', () async {
    final route = await _resolve(
      providers: [
        _provider(id: 'custom-a', headers: {'X-Tenant-Id': 'tenant-1'}),
      ],
      keys: {'custom-a': 'key-a'},
    );
    expect(route, isNotNull);
    expect(route!.headers, {'X-Tenant-Id': 'tenant-1'});
  });

  test('returns null when no provider has a vault key', () async {
    final route = await _resolve(
      providers: [_provider(id: 'custom-a')],
      keys: {},
    );
    expect(route, isNull);
  });

  test('logs an identical route outcome only once', () async {
    resetRouteLogDedupForTest();
    companionTestLog.resetForTest();
    final providers = [_provider(id: 'custom-a')];
    const keys = {'custom-a': 'key-a'};
    await _resolve(providers: providers, keys: keys);
    await _resolve(providers: providers, keys: keys);
    final routeEntries =
        companionTestLog.entries.where((e) => e.kind == CompanionTestLogKind.route).toList();
    expect(routeEntries, hasLength(1));
    expect(routeEntries.single.message, contains('route 已选：custom-a/model-a'));
    // A changed outcome logs again.
    await _resolve(providers: [_provider(id: 'custom-b')], keys: {'custom-b': 'key-b'});
    expect(
      companionTestLog.entries.where((e) => e.kind == CompanionTestLogKind.route).length,
      2,
    );
  });
}
